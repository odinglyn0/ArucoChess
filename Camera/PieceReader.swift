import ARKit
import CoreML
import Foundation

struct BoardView {
  let transform: [NSNumber]
  let elevation: Int
  let corners: [SIMD2<Float>]
  let span: Float

  init?(_ metadata: [String: Any], camera: ARCamera) {
    guard metadata["gridHeld"] as? Bool != true,
      let grid = metadata["grid"] as? [[[NSNumber]]], grid.count == 9,
      grid.allSatisfy({ $0.count == 9 && $0.allSatisfy { $0.count == 2 } }),
      let fit = metadata["fit"] as? [String: Any],
      let source = fit["source"] as? String, source != "inertial",
      (fit["segments"] as? Int ?? 0) >= 24
    else { return nil }
    let points = [grid[0][0], grid[0][8], grid[8][8], grid[8][0]].map {
      SIMD2<Float>($0[0].floatValue, $0[1].floatValue)
    }
    let size = camera.imageResolution
    guard
      points.allSatisfy({
        $0.x >= -2 && $0.y >= -2 && $0.x <= Float(size.width) + 2 && $0.y <= Float(size.height) + 2
      })
    else { return nil }
    let inverse = camera.intrinsics.inverse
    let rays = points.map { inverse * SIMD3<Float>($0.x, $0.y, 1) }
    let east = simd_cross(simd_cross(rays[0], rays[1]), simd_cross(rays[3], rays[2]))
    let south = simd_cross(simd_cross(rays[0], rays[3]), simd_cross(rays[1], rays[2]))
    let normal = simd_normalize(simd_cross(east, south))
    let centre = simd_normalize(rays.reduce(.zero, +))
    let cosine = abs(simd_dot(normal, centre))
    guard cosine.isFinite else { return nil }
    let down = simd_normalize(points[3] + points[2] - points[0] - points[1])
    var right = SIMD2<Float>(down.y, -down.x)
    if simd_dot(points[1] - points[0], right) < 0 { right = -right }
    let xs = points.map { simd_dot($0, right) }
    let ys = points.map { simd_dot($0, down) }
    let left = xs.min()!
    let top = ys.min()!
    let width = xs.max()! - left
    let height = ys.max()! - top
    guard width > 125, height > 85 else { return nil }
    let angle = asin(min(1, cosine))
    let margin = max(width, height) * (0.045 + 0.155 * cos(angle))
    let dx = right * ((width + 2 * margin) / 644)
    let dy = down * ((height + 2 * margin) / 644)
    let origin = right * (left - margin) + down * (top - margin) + (dx + dy) * 0.5
    transform = [dx.x, dy.x, origin.x, dx.y, dy.y, origin.y].map { NSNumber(value: $0) }
    elevation = Int((angle * 180 / Float.pi).rounded())
    corners = points
    span = max(width, height)
  }

  func matches(_ other: BoardView) -> Bool {
    zip(corners, other.corners).allSatisfy {
      simd_distance($0.0, $0.1) < max(span, other.span) * 0.18
    }
  }
}

struct PieceConsensus {
  static let labels = [".", "wP", "wN", "wB", "wR", "wQ", "wK", "bP", "bN", "bB", "bR", "bQ", "bK"]
  private var previous: [[Float]] = []
  private var priorCodes = [String]()
  private var uncertainSince: Double?
  private var warned = false
  private var lastTime = -Double.infinity

  mutating func combine(_ probabilities: [[Float]], at now: Double) -> (
    codes: [String], scores: [Int], cue: Cue?
  ) {
    if now - lastTime > 1.8 { previous.removeAll() }
    lastTime = now
    var codes = Array(repeating: "?", count: 64)
    var scores = Array(repeating: 0, count: 64)
    for i in 0..<64 {
      let row = probabilities[i]
      guard let winner = row.indices.max(by: { row[$0] < row[$1] }) else { continue }
      let confidence = row[winner]
      let prior = previous.isEmpty ? 0 : previous[i][winner]
      scores[i] = Int((100 * confidence).rounded())
      if confidence >= 0.985 || (confidence >= 0.70 && prior >= 0.60) {
        codes[i] = Self.labels[winner]
      }
    }
    previous = probabilities
    for king in ["wK", "bK"] {
      let indices = codes.indices.filter { codes[$0] == king }
      if indices.count > 1 { for i in indices { codes[i] = "?" } }
    }
    let added = codes.indices.contains { i in
      codes[i] != "?" && codes[i] != "." && (priorCodes.isEmpty || priorCodes[i] != codes[i])
    }
    if priorCodes.isEmpty { priorCodes = Array(repeating: ".", count: 64) }
    for i in codes.indices where codes[i] != "?" { priorCodes[i] = codes[i] }
    if codes.contains("?") {
      if uncertainSince == nil { uncertainSince = now }
      if !warned, let start = uncertainSince, now - start > 2 {
        warned = true
        return (codes, scores, .buzz)
      }
    } else {
      uncertainSince = nil
      warned = false
    }
    return (codes, scores, added ? .beep : nil)
  }
}

private final class ChessModel {
  private var model: MLModel?
  private var useCPU = false
  enum Failure: Error { case missing, invalidInput(OSType), invalidOutput, nonfinite }

  func retryOnCPU() -> Bool {
    guard !useCPU else { return false }
    useCPU = true
    model = nil
    return true
  }

  func load() throws -> MLModel {
    if let model { return model }
    guard let url = Bundle.main.url(forResource: "ChessQ", withExtension: "mlmodelc") else {
      throw Failure.missing
    }
    let config = MLModelConfiguration()
    config.computeUnits = useCPU ? .cpuOnly : .cpuAndGPU
    let loaded = try MLModel(contentsOf: url, configuration: config)
    model = loaded
    return loaded
  }

  func classify(_ image: CVPixelBuffer, view: BoardView) throws -> [[Float]] {
    let net = try load()
    let input = try MLMultiArray(shape: [1, 3, 644, 644], dataType: .float32)
    guard Detector.prepare(image, transform: view.transform, tensor: input) else {
      throw Failure.invalidInput(CVPixelBufferGetPixelFormatType(image))
    }
    let features = try MLDictionaryFeatureProvider(dictionary: [
      "image": MLFeatureValue(multiArray: input)
    ])
    let output = try net.prediction(from: features)
    guard let logits = output.featureValue(for: "logits")?.multiArrayValue,
      logits.shape.map({ $0.intValue }) == [1, 64, 13], logits.dataType == .float32,
      let direction = output.featureValue(for: "viewing_direction")?.multiArrayValue,
      direction.count == 2
    else { throw Failure.invalidOutput }
    let north = direction[0].floatValue
    guard north.isFinite else { throw Failure.nonfinite }
    let values = logits.dataPointer.assumingMemoryBound(to: Float.self)
    let stride = logits.strides[1].intValue
    let channel = logits.strides[2].intValue
    var rows = [[Float]]()
    for i in 0..<64 {
      let start = (north < -0.7071 ? 63 - i : i) * stride
      let raw = (0..<13).map { values[start + $0 * channel] }
      guard raw.allSatisfy({ $0.isFinite }), let highest = raw.max() else {
        throw Failure.nonfinite
      }
      let weights = raw.map { expf($0 - highest) }
      let sum = weights.reduce(0, +)
      rows.append(weights.map { $0 / sum })
    }
    return rows
  }
}

final class PieceReader {
  private let worker = DispatchQueue(label: "chess.pieces", qos: .userInitiated)
  private let model = ChessModel()
  private var pending = false
  private var epoch = 0
  private var layout = [Int]()
  private var lastView: BoardView?
  private var readingView: BoardView?
  private var lastTime = -Double.infinity
  private var next = 0.0
  private var state = [String: Any]()
  private var consensus = PieceConsensus()
  private var lastVisible = -Double.infinity

  init() {
    worker.async { [model] in _ = try? model.load() }
  }

  func reset() {
    epoch += 1
    state.removeAll()
    lastView = nil
    readingView = nil
    lastTime = -.infinity
    consensus = PieceConsensus()
    next = 0
  }

  func observe(
    _ frame: ARFrame, metadata: [String: Any], layout: [Int], queue: DispatchQueue,
    trace: @escaping (String) -> Void, sound: @escaping (Cue) -> Void
  ) -> [String: Any] {
    let now = frame.timestamp
    if self.layout != layout {
      reset()
      self.layout = layout
    }
    guard let view = BoardView(metadata, camera: frame.camera) else {
      lastView = nil
      if now - lastVisible > 0.6 && readingView != nil { reset() }
      return ["status": "searching"]
    }
    lastView = view
    lastVisible = now
    let heat = ProcessInfo.processInfo.thermalState
    if !pending && now >= next && heat != .critical {
      pending = true
      let id = epoch
      let image = frame.capturedImage
      next = now + (heat == .serious ? 0.9 : 0.28)
      worker.async { [self] in
        let start = ProcessInfo.processInfo.systemUptime
        let result = Result { try autoreleasepool { try model.classify(image, view: view) } }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        var diagnostics = ""
        if case .failure(let error) = result {
          if let failure = error as? ChessModel.Failure {
            diagnostics = String(describing: failure)
            if case .nonfinite = failure, model.retryOnCPU() { diagnostics += " · switching to CPU" }
          } else {
            let cause = error as NSError
            diagnostics = "\(cause.domain) #\(cause.code)"
          }
        }
        let failureMessage = diagnostics
        queue.async { [self] in
          pending = false
          guard id == epoch, let latest = lastView, latest.matches(view),
            latestAngleOK(view, latest),
            ProcessInfo.processInfo.systemUptime - now < 1.6
          else { return }
          switch result {
          case .success(let rows):
            let board = consensus.combine(rows, at: now)
            if let cue = board.cue { sound(cue) }
            let unknown = board.codes.filter { $0 == "?" }.count
            let count = board.codes.filter { $0 != "?" && $0 != "." }.count
            let ms = Int(elapsed * 1000)
            trace("ChessQ → \(count) pieces · \(unknown) uncertain · \(view.elevation)° · \(ms) ms")
            state = [
              "status": "observed", "squares": board.codes, "scores": board.scores, "ms": ms,
              "count": count, "unknown": unknown,
            ]
          case .failure:
            trace("ChessQ · \(failureMessage) · \(Int(elapsed * 1000)) ms · inference unavailable")
            state = ["status": "uncertain"]
          }
          lastTime = now
          readingView = view
        }
      }
    }
    guard let readingView, readingView.matches(view), now - lastTime < 1.8 else {
      return ["status": heat == .critical ? "cooling" : "reading", "angle": view.elevation]
    }
    var report = state
    report["angle"] = view.elevation
    report["ageMs"] = Int((now - lastTime) * 1000)
    return report
  }

  private func latestAngleOK(_ a: BoardView, _ b: BoardView) -> Bool {
    abs(a.elevation - b.elevation) < 18
  }
}
