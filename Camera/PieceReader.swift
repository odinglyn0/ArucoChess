import ARKit
import CoreML
import Foundation
import os

struct BoardView {
  let transform: [NSNumber]
  let lattice: [[[NSNumber]]]
  let elevation: Int
  let corners: [SIMD2<Float>]
  let span: Float
  let quality: Float

  init?(_ metadata: [String: Any], camera: ARCamera) {
    guard metadata["gridHeld"] as? Bool != true,
      let grid = metadata["grid"] as? [[[NSNumber]]], grid.count == 9,
      grid.allSatisfy({ $0.count == 9 && $0.allSatisfy { $0.count == 2 } }),
      let fit = metadata["fit"] as? [String: Any],
      let source = fit["source"] as? String, source != "inertial",
      let segments = fit["segments"] as? Int, segments >= 16
    else { return nil }
    lattice = grid
    let points = [grid[0][0], grid[0][8], grid[8][8], grid[8][0]].map {
      SIMD2<Float>($0[0].floatValue, $0[1].floatValue)
    }
    let size = camera.imageResolution
    guard
      points.allSatisfy({
        $0.x >= -5 && $0.y >= -5 && $0.x <= Float(size.width) + 5 && $0.y <= Float(size.height) + 5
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
    let margin = max(width, height) * (0.035 + 0.095 * cos(angle))
    let dx = right * ((width + 2 * margin) / 644)
    let dy = down * ((height + 2 * margin) / 644)
    let origin = right * (left - margin) + down * (top - margin) + (dx + dy) * 0.5
    transform = [dx.x, dy.x, origin.x, dx.y, dy.y, origin.y].map { NSNumber(value: $0) }
    elevation = Int((angle * 180 / Float.pi).rounded())
    corners = points
    span = max(width, height)
    let support = min(Float(segments) / 85, 1)
    let motion: Float = fit["moving"] as? Bool == true ? 0.88 : 1
    let tracking: Float = source == "two anchors" ? 0.74 : (source == "optical flow" ? 0.84 : 1)
    quality = max(0.55, (0.52 + 0.48 * support) * motion * tracking)
  }

  func matches(_ other: BoardView) -> Bool {
    zip(corners, other.corners).allSatisfy {
      simd_distance($0.0, $0.1) < max(span, other.span) * 0.18
    }
  }
}

struct PieceConsensus {
  static let labels = [".", "wP", "wN", "wB", "wR", "wQ", "wK", "bP", "bN", "bB", "bR", "bQ", "bK"]
  private struct Sample {
    let time: Double
    let rows: [[Float]]
    let weight: Float
  }
  private var samples = [Sample]()
  private var locked = Array(repeating: -1, count: 64)
  private var scores = Array(repeating: 0, count: 64)
  private var pending = Array(repeating: -1, count: 64)
  private var since = Array(repeating: 0.0, count: 64)
  private var lastSupported = Array(repeating: 0.0, count: 64)
  private var uncertainSince: Double?
  private var warned = false
  private(set) var ready = false

  mutating func interrupt() {
    samples.removeAll(keepingCapacity: true)
    pending = Array(repeating: -1, count: 64)
    uncertainSince = nil
    warned = false
  }

  private func aligned(_ rows: [[Float]], evidence: [Float], elevation: Int) -> ([[Float]], Int) {
    let measured = evidence.count == 192
    guard ready || measured else { return (rows, 0) }
    var best = rows
    var bestScore = -Float.infinity
    var rotation = 0
    var candidate = rows
    for turn in 0..<4 {
      var score: Float = turn == 0 ? 1.5 : 0
      for i in 0..<64 {
        if measured {
          let light = min(1, evidence[i * 3] / 56)
          let dark = min(1, evidence[i * 3 + 1] / 45)
          let texture = min(1, evidence[i * 3 + 2] / 20)
          let white = candidate[i][1...6].reduce(0, +)
          let black = candidate[i][7...12].reduce(0, +)
          score += 3 * (light * white + dark * black) + texture * (white + black)
          score -= max(light, dark) * candidate[i][0]
        }
        if locked[i] > 0 {
          let start = locked[i] <= 6 ? 1 : 7
          let colour = candidate[i][start..<(start + 6)].reduce(0, +)
          score += (candidate[i][locked[i]] + colour) * (measured ? 0.28 : 1)
        }
      }
      if score > bestScore {
        bestScore = score
        best = candidate
        rotation = turn
      }
      var rotated = candidate
      for i in 0..<64 {
        let row = 7 - i % 8
        let col = i / 8
        rotated[i] = candidate[row * 8 + col]
      }
      candidate = rotated
    }
    guard measured else { return (best, rotation) }
    for i in 0..<64 {
      let light = evidence[i * 3]
      let dark = evidence[i * 3 + 1]
      let texture = evidence[i * 3 + 2]
      if texture < 6 && max(light, dark) < 14 {
        best[i] = [1] + Array(repeating: 0, count: 12)
        continue
      }
      let distinct = max(light, dark) > 60 && abs(light - dark) > 32
      let upright = elevation >= 56
      if distinct && upright {
        let start = light > dark ? 1 : 7
        let support = best[i][start..<(start + 6)].reduce(0, +)
        if support > 0.15 {
          let penalty = max(0.03, min(0.28, support * 0.3))
          for c in 0..<13 where !(start..<(start + 6)).contains(c) { best[i][c] *= penalty }
          let sum = best[i].reduce(0, +)
          best[i] = best[i].map { $0 / sum }
        } else {
          best[i] = Array(repeating: 1.0 / 13.0, count: 13)
        }
      } else if upright && texture < 10 && max(light, dark) < 22 && best[i][0] < 0.5 {
        best[i] = Array(repeating: 1.0 / 13.0, count: 13)
      }
    }
    return (best, rotation)
  }

  private func plausible(_ from: Int, _ to: Int, _ target: Int) -> Bool {
    let piece = locked[from]
    let white = piece <= 6
    let captured = locked[to]
    guard piece > 0, target > 0, white == (target <= 6),
      captured <= 0 || (captured <= 6) != white
    else { return false }
    let dx = to % 8 - from % 8
    let dy = to / 8 - from / 8
    let x = abs(dx)
    let y = abs(dy)
    let kind = (piece - 1) % 6
    if kind == 0 {
      let advance = white ? -dy : dy
      if to / 8 == (white ? 0 : 7) {
        guard (1...4).contains((target - 1) % 6) else { return false }
      } else if piece != target {
        return false
      }
      if x == 1 { return advance == 1 && captured != 0 }
      return x == 0 && captured <= 0
        && (advance == 1
          || (advance == 2 && from / 8 == (white ? 6 : 1) && locked[(from + to) / 2] <= 0))
    }
    guard piece == target else { return false }
    switch kind {
    case 1: return x * y == 2
    case 2: guard x == y else { return false }
    case 3: guard x * y == 0 else { return false }
    case 4: guard x == y || x * y == 0 else { return false }
    default: return max(x, y) == 1
    }
    let step = dy.signum() * 8 + dx.signum()
    for n in 1..<max(x, y) where locked[from + step * n] > 0 { return false }
    return true
  }

  mutating func combine(
    _ probabilities: [[Float]], at now: Double, quality: Float = 1, evidence: [Float] = [],
    elevation: Int = 90
  ) -> (
    codes: [String], scores: [Int], cue: Cue?, held: Int, frames: Int, rotation: Int
  ) {
    if let last = samples.last, now - last.time > 1.5 || now <= last.time { interrupt() }
    let (rows, rotation) = aligned(probabilities, evidence: evidence, elevation: elevation)
    samples.append(Sample(time: now, rows: rows, weight: quality))
    samples.removeAll { now - $0.time > 4.5 }
    if samples.count > 6 { samples.removeFirst() }
    let recent = samples.suffix(6)
    let weight = recent.reduce(Float(0)) { $0 + $1.weight }
    let duration = now - (recent.first?.time ?? now)
    let enough = recent.count >= 4 && duration >= 0.85 && weight >= 3.2
    var agreed = Array(repeating: -1, count: 64)
    var confidence = Array(repeating: 0, count: 64)
    for i in 0..<64 {
      var totals = Array(repeating: Float(0), count: 13)
      for sample in recent {
        for c in 0..<13 { totals[c] += sample.rows[i][c] * sample.weight }
      }
      let winner = totals.indices.max { totals[$0] < totals[$1] }!
      let support = recent.filter { $0.rows[i][winner] >= 0.58 }.count
      let mean = totals[winner] / weight
      let threshold: Float = winner == 0 ? 0.88 : 0.82
      if mean >= threshold && support * 4 >= recent.count * 3 && rows[i][winner] >= 0.5 {
        agreed[i] = winner
        confidence[i] = Int((mean * 100).rounded())
      }
    }
    for king in [6, 12] {
      let locations = agreed.indices.filter { agreed[$0] == king }
      if locations.count > 1 {
        for i in locations where locked[i] != king { agreed[i] = -1 }
      }
    }
    for i in 0..<64 where pending[i] != agreed[i] {
      pending[i] = agreed[i]
      since[i] = now
    }

    var next = locked
    if enough && !ready && duration >= 1.15 && agreed.filter({ $0 >= 0 }).count >= 40 {
      next = agreed
      ready = true
    } else if enough && ready {
      let changed = locked.indices.filter { agreed[$0] >= 0 && locked[$0] != agreed[$0] }
      let sources = changed.filter { locked[$0] > 0 && agreed[$0] == 0 }
      let targets = changed.filter { agreed[$0] > 0 }
      let disputed = locked.indices.filter { locked[$0] >= 0 && agreed[$0] != locked[$0] }.count
      if disputed <= 10, sources.count == 1, targets.count == 1,
        let a = sources.first, let b = targets.first,
        plausible(a, b, agreed[b]), now - max(since[a], since[b]) >= 0.3
      {
        next[a] = 0
        next[b] = agreed[b]
      }
      let major = changed.filter { locked[$0] >= 0 }
      let rebuild = major.count > 2
      let delay = rebuild ? 4.0 : 2.5
      let safe =
        disputed - major.count <= 5
        && major.allSatisfy {
          now - since[$0] >= delay && confidence[$0] >= 84
        }
      for i in changed {
        if locked[i] < 0 {
          if now - since[i] >= 0.55 { next[i] = agreed[i] }
        } else if safe {
          next[i] = agreed[i]
        }
      }
    }
    for king in [6, 12] where next.filter({ $0 == king }).count > 1 {
      for i in 0..<64 where next[i] == king && locked[i] != king { next[i] = locked[i] }
    }
    for i in 0..<64 {
      if next[i] != locked[i] || next[i] == agreed[i] || !enough {
        lastSupported[i] = now
      } else if next[i] >= 0 && now - lastSupported[i] >= 2.4
        && (next[i] > 0 || agreed[i] > 0 || rows[i][0] < 0.3)
      {
        next[i] = -1
        scores[i] = 0
      }
    }
    let added = next.indices.contains { next[$0] > 0 && next[$0] != locked[$0] }
    locked = next
    var held = 0
    for i in 0..<64 where locked[i] >= 0 {
      if enough && locked[i] == agreed[i] { scores[i] = confidence[i] } else { held += 1 }
    }
    var cue: Cue? = added ? .beep : nil
    if ready && (locked.contains(-1) || held > 0) {
      if uncertainSince == nil { uncertainSince = now }
      if !warned, let start = uncertainSince, now - start > 2, !added {
        warned = true
        cue = .buzz
      }
    } else {
      uncertainSince = nil
      warned = false
    }
    return (
      locked.map { $0 < 0 ? "?" : Self.labels[$0] }, scores, cue, held, recent.count, rotation
    )
  }
}

private final class ChessModel {
  private var model: MLModel?
  private var useCPU = false
  enum Failure: Error {
    case missing
    case invalidInput(OSType)
    case invalidOutput, nonfinite
  }

  func unload() {
    model = nil
  }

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

  private let pressure: DispatchSourceMemoryPressure
  private var lastPressure = -Double.infinity

  init() {
    pressure = DispatchSource.makeMemoryPressureSource(
      eventMask: [.warning, .critical], queue: worker)
    pressure.setEventHandler { [weak self] in
      self?.lastPressure = ProcessInfo.processInfo.systemUptime
      self?.model.unload()
    }
    pressure.resume()
  }

  deinit { pressure.cancel() }

  func reset() {
    epoch += 1
    state.removeAll()
    lastView = nil
    readingView = nil
    lastTime = -.infinity
    lastVisible = -.infinity
    consensus = PieceConsensus()
    worker.async { [model] in model.unload() }
    next = 0
  }

  private func holding(_ reason: String, at now: Double) -> [String: Any] {
    var report = state
    report["status"] = consensus.ready ? "held" : reason
    report["reason"] = reason
    if lastTime.isFinite { report["ageMs"] = max(0, Int((now - lastTime) * 1000)) }
    return report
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
      if now - lastVisible > 0.6 && readingView != nil {
        consensus.interrupt()
        readingView = nil
        epoch += 1
      }
      return holding("searching", at: now)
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
        let available = os_proc_available_memory()
        guard start - lastPressure > 10, available >= 600_000_000 else {
          model.unload()
          queue.async { [self] in
            pending = false
            guard id == epoch else { return }
            readingView = nil
            next = now + 3
            trace("ChessQ · paused for memory pressure · \(available / 1_000_000) MB available")
          }
          return
        }
        let evidence = Detector.evidence(image, grid: view.lattice).map { $0.floatValue }
        let result = Result { try autoreleasepool { try model.classify(image, view: view) } }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        var diagnostics = ""
        if case .failure(let error) = result {
          if let failure = error as? ChessModel.Failure {
            diagnostics = String(describing: failure)
            if case .nonfinite = failure, model.retryOnCPU() {
              diagnostics += " · switching to CPU"
            }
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
            let board = consensus.combine(
              rows, at: now, quality: view.quality, evidence: evidence, elevation: view.elevation)
            if let cue = board.cue { sound(cue) }
            let unknown = board.codes.filter { $0 == "?" }.count
            let count = board.codes.filter { $0 != "?" && $0 != "." }.count
            let ms = Int(elapsed * 1000)
            trace(
              "ChessQ → \(count) pieces · \(unknown) uncertain · \(board.held) held · \(board.frames) votes · \(board.rotation * 90)° rotation · \(view.elevation)° · \(ms) ms · \(available / 1_000_000) MB available"
            )
            if consensus.ready {
              if board.held + unknown == 64 && state["squares"] != nil {
                readingView = nil
                return
              }
              state = [
                "status": "observed", "squares": board.codes, "scores": board.scores, "ms": ms,
                "count": count, "unknown": unknown, "held": board.held, "frames": board.frames,
              ]
            } else {
              state = ["status": "reading", "frames": board.frames, "ms": ms]
            }
          case .failure:
            trace("ChessQ · \(failureMessage) · \(Int(elapsed * 1000)) ms · inference unavailable")
            readingView = nil
            if !consensus.ready { state = ["status": "uncertain"] }
            return
          }
          lastTime = now
          readingView = view
        }
      }
    }
    guard let readingView, readingView.matches(view), now - lastTime < 1.8 else {
      return holding(heat == .critical ? "cooling" : "reading", at: now)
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
