import ARKit
import AVFoundation
import CoreMotion
import SwiftUI
import Vision

@main
struct ArucoChessApp: App {
  @StateObject private var camera = Camera()
  @Environment(\.scenePhase) private var phase

  var body: some Scene {
    WindowGroup {
      VStack(alignment: .leading, spacing: 0) {
        Text("initialised")
          .font(.system(.title2, design: .monospaced, weight: .medium))
          .accessibilityAddTraits(.isHeader)
          .padding(.vertical, 18)
        Divider()
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(Array(camera.lines.enumerated()), id: \.offset) { _, line in
              LogEntry(line: line)
            }
          }
          .font(.system(.footnote, design: .monospaced))
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 16)
          .textSelection(.enabled)
        }
        Divider()
        if camera.running, let scan = camera.corner {
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Menu {
                ForEach(CornerScan.order, id: \.self) { i in
                  Button(CornerScan.labels[i]) { camera.selectCorner(i) }
                }
              } label: {
                Label(
                  scan.index.map { CornerScan.labels[$0] } ?? "Calibrate",
                  systemImage: "chevron.up.chevron.down"
                )
                .font(.subheadline.weight(.medium)).foregroundStyle(.white)
              }
              Text(scan.message).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let index = scan.index {
              Button("Done") { camera.finishCorner(scan) }
                .disabled(scan.candidate == nil)
                .accessibilityLabel("Accept " + CornerScan.labels[index])
            } else if scan.complete {
              Image(systemName: "checkmark").foregroundStyle(.secondary)
            }
          }
          .padding(.vertical, 12)
          Divider()
        }
        if camera.running { StreamFooter(readout: camera.readout) }
        Group {
          if camera.running {
            Button("End Session", role: .destructive, action: camera.end)
              .foregroundStyle(.red)
          } else {
            Button("Scan Pair Code", action: camera.resume)
          }
        }
        .buttonStyle(ConsoleButton())
        .padding(.vertical, 16)
      }
      .padding(.horizontal, 20)
      .background(Color.black.ignoresSafeArea())
      .preferredColorScheme(.dark)
      .onChange(of: phase, initial: true) { _, next in
        UIApplication.shared.isIdleTimerDisabled = next == .active
        if next == .active { camera.resume() } else { camera.stop(revoke: false) }
      }
    }
  }
}

final class StreamReadout: ObservableObject {
  @Published var samples = [StreamSample]()

  func append(_ sample: StreamSample) {
    samples = Array(samples.suffix(84)) + [sample]
  }
}

private struct StreamFooter: View {
  @ObservedObject var readout: StreamReadout

  private func metric(_ label: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label).foregroundStyle(.secondary).font(.caption)
      Text(value).font(.system(.footnote, design: .monospaced))
    }
    .lineLimit(1).minimumScaleFactor(0.7)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  var body: some View {
    let samples = readout.samples
    if let last = samples.last {
      VStack(spacing: 10) {
        HStack(spacing: 6) {
          metric("RTT · ms", last.rtt.map { String(format: "%.0f", $0) } ?? "–")
          metric("Video fps", String(last.fps))
          metric("Mbps", String(format: "%.2f", last.mbps))
          metric("Dropped", String(last.drops))
        }
        let ceiling = max(100, ceil((samples.compactMap(\.rtt).max() ?? 0) / 50) * 50)
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
          Canvas { context, size in
            let now = ProcessInfo.processInfo.systemUptime
            var guides = Path()
            for fraction in [0.0, 0.5, 1.0] {
              let y = 2 + fraction * (size.height - 4)
              guides.move(to: CGPoint(x: 0, y: y))
              guides.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(guides, with: .color(.white.opacity(0.14)), lineWidth: 0.5)
            var trace = Path()
            var prior = -Double.infinity
            for point in samples {
              guard let ms = point.rtt else {
                prior = -.infinity
                continue
              }
              let x = size.width * (1 - (now - point.time) / 20)
              let y = 2 + (size.height - 4) * (1 - ms / ceiling)
              let target = CGPoint(x: x, y: y)
              if point.time - prior > 0.75 {
                trace.move(to: target)
              } else {
                trace.addLine(to: target)
              }
              prior = point.time
            }
            context.stroke(trace, with: .color(.white.opacity(0.85)), lineWidth: 1.4)
          }
          .clipped()
        }
        .frame(height: 40)
        .accessibilityLabel("Supabase round-trip latency over 20 seconds")
      }
      .padding(.top, 14)
    }
  }
}

private struct ConsoleButton: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.body.weight(.medium))
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity, minHeight: 52)
      .background(Color(white: configuration.isPressed ? 0.18 : 0.09), in: .rect(cornerRadius: 10))
      .contentShape(.rect)
  }
}

private struct LogEntry: View {
  let line: String
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let parts = line.components(separatedBy: "  ")
    let layout =
      typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    layout {
      if parts.count > 1 {
        Text(parts[0]).foregroundStyle(.secondary).fixedSize()
      }
      Text(parts.dropFirst(parts.count > 1 ? 1 : 0).joined(separator: "  "))
        .foregroundStyle(Color(white: 0.88))
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }
}

enum FeedMode: String {
  case redacted, mono, colour

  func render(_ input: CIImage, tags: [[String: Any]]) -> CIImage {
    switch self {
    case .colour:
      return input
    case .mono:
      return input.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
    case .redacted:
      let bounds = input.extent
      let black = CIImage(color: .black).cropped(to: bounds)
      guard !tags.isEmpty,
        let mask = CGContext(
          data: nil, width: Int(bounds.width), height: Int(bounds.height),
          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return black }
      mask.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
      mask.fill(bounds)
      mask.setLineJoin(.round)
      mask.setLineWidth(max(3, bounds.width / 400))
      for tag in tags where tag["held"] as? Bool != true {
        guard let corners = tag["corners"] as? [[NSNumber]], corners.count == 4,
          corners.allSatisfy({ $0.count == 2 })
        else { continue }
        let points = corners.map {
          CGPoint(x: $0[0].doubleValue, y: bounds.height - $0[1].doubleValue)
        }
        guard points.allSatisfy({ bounds.contains($0) }) else { continue }
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        mask.setBlendMode(.clear)
        mask.addPath(path)
        mask.fillPath()
        mask.setBlendMode(.normal)
        mask.setStrokeColor(red: 0.1, green: 1, blue: 0.45, alpha: 1)
        mask.addPath(path)
        mask.strokePath()
      }
      guard let overlay = mask.makeImage() else { return black }
      return CIImage(cgImage: overlay).composited(over: input)
    }
  }
}

private final class CameraLighting {
  private var camera: AVCaptureDevice? {
    ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera
  }

  private var lamp: AVCaptureDevice? {
    if let camera, camera.hasTorch { return camera }
    return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
  }

  private var initialBias: Float?
  private var torchSet = false

  var status: [String: Any] {
    let source = camera
    let led = lamp
    return [
      "hasTorch": led?.hasTorch == true && led?.isTorchAvailable == true,
      "torch": Int(((led?.torchLevel ?? 0) * 100).rounded()),
      "bias": source?.exposureTargetBias ?? 0,
      "minEV": max(-3, source?.minExposureTargetBias ?? 0),
      "maxEV": min(3, source?.maxExposureTargetBias ?? 0),
    ]
  }

  func apply(_ command: [String: Any]) throws {
    if let percent = command["torch"] as? Int {
      guard (0...100).contains(percent), let device = lamp, device.hasTorch,
        percent == 0 || device.isTorchAvailable
      else { throw BoardError.lighting }
      do {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if percent == 0 {
          device.torchMode = .off
        } else {
          try device.setTorchModeOn(level: Float(percent) / 100)
        }
        torchSet = percent != 0
      } catch { throw BoardError.lighting }
    } else if let value = command["bias"] as? NSNumber, let device = camera {
      let bias = value.floatValue
      guard bias.isFinite, bias >= device.minExposureTargetBias,
        bias <= device.maxExposureTargetBias
      else { throw BoardError.invalid }
      do {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if initialBias == nil { initialBias = device.exposureTargetBias }
        device.setExposureTargetBias(bias, completionHandler: nil)
      } catch { throw BoardError.lighting }
    } else {
      throw BoardError.lighting
    }
  }

  func reset() {
    if torchSet { try? apply(["torch": 0]) }
    if let initialBias { try? apply(["bias": NSNumber(value: initialBias)]) }
    initialBias = nil
  }
}

final class Camera: NSObject, ObservableObject, ARSessionDelegate {
  @Published private(set) var corner: CornerScan?
  private var previousCorner: CornerScan?
  let readout = StreamReadout()

  private func publishCorner() {
    let next = board?.mode == "calibrate" && link != nil ? board?.scan : nil
    guard next?.step != previousCorner?.step || next?.message != previousCorner?.message else {
      return
    }
    previousCorner = next
    DispatchQueue.main.async { self.corner = next }
  }

  func selectCorner(_ index: Int) {
    queue.async {
      try? self.board?.command(["type": "corner", "index": index])
      self.publishCorner()
    }
  }

  func finishCorner(_ scan: CornerScan) {
    guard let id = scan.candidate else { return }
    queue.async {
      do {
        try self.board?.command(["type": "done", "step": scan.step, "id": id])
      } catch {
        self.log("hold the tag in view")
      }
      self.publishCorner()
    }
  }

  @Published var lines = [String]()
  @Published var running = false
  private let session = ARSession()
  private let motion = CMMotionManager()
  private let lighting = CameraLighting()
  private let focus = FocusDriver()
  private var previousPose: simd_float4x4?
  private var previousK: simd_float3x3?
  private var feed = FeedMode.redacted
  private let queue = DispatchQueue(label: "chess.frames", qos: .userInitiated)
  private let slot = DispatchSemaphore(value: 1)
  private let context = CIContext(options: [.cacheIntermediates: false])
  private let rgb = CGColorSpaceCreateDeviceRGB()
  private var board: Board?
  private var link: Link?
  private var scanning = false
  private var events = [String]()
  private let clock: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm:ss"
    return formatter
  }()
  private var lastFrame = 0.0
  private var count = 0
  private var feedback = ReadFeedback()
  private let audio = MediaFeedback()
  private var quality = 0.65
  private var summary = [String: Any]()

  func resume() {
    guard !running, ARWorldTrackingConfiguration.isSupported else { return }
    guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
      if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
        AVCaptureDevice.requestAccess(for: .video) { granted in
          DispatchQueue.main.async {
            if granted && UIApplication.shared.applicationState == .active { self.resume() }
          }
        }
      } else {
        lines = ["enable camera access in settings"]
      }
      return
    }
    running = true
    session.delegate = self
    session.delegateQueue = DispatchQueue(label: "chess.capture")
    queue.async {
      do {
        if self.board == nil {
          let dir = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
            create: true)
          self.board = try Board(Database(path: dir.appendingPathComponent("chess.sqlite").path))
        }
        self.scanning = true
        self.events = []

        let config = ARWorldTrackingConfiguration()
        config.isAutoFocusEnabled = true
        if let format = ARWorldTrackingConfiguration.supportedVideoFormats.first(where: {
          $0.imageResolution.width == 1920 && $0.framesPerSecond == 30
        }) {
          config.videoFormat = format
        }
        self.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        if let ticket = ResumeTicket.load() {
          self.scanning = false
          self.connect(ticket.pair, ticket: ticket)
        } else {
          self.log("scan the dashboard pair code")
        }
      } catch {
        self.log("database unavailable")
        DispatchQueue.main.async { self.end() }
      }
    }
  }

  func end() { stop(revoke: true) }

  func stop(revoke: Bool) {
    guard running else { return }
    running = false
    queue.async {
      self.scanning = false
      self.focus.reset()
      self.lighting.reset()
      self.feed = .redacted
      self.session.pause()
      self.motion.stopDeviceMotionUpdates()
      self.audio.stop()
      self.feedback = ReadFeedback()
      self.link?.end(revoke: revoke)
      if revoke { ResumeTicket.clear() }
      self.link = nil
      self.publishCorner()
      DispatchQueue.main.async { self.readout.samples = [] }
      self.summary = [:]
      self.board?.resetTracking()
      self.previousPose = nil
      self.previousK = nil
      self.log("session ended")
    }
  }

  private func connect(_ pair: Pair, ticket: ResumeTicket? = nil) {
    let link = Link(pair, queue: self.queue, ticket: ticket)
    self.link = link
    self.motion.deviceMotionUpdateInterval = 1.0 / 60
    self.motion.startDeviceMotionUpdates()
    board?.onCorner = { [weak self] slot, id in
      guard let self, let board = self.board else { return }
      let next = board.scan.index.map { "next · " + CornerScan.labels[$0] } ?? "board saved"
      self.log("\(CornerScan.labels[slot]) #\(id) · " + next)
      if board.library.settings.sound != false {
        do { try self.audio.play(.beep) } catch { self.log("media audio unavailable") }
      }
    }
    link.onSample = { [weak self] sample in
      DispatchQueue.main.async { self?.readout.append(sample) }
    }
    link.log = { [weak self] in self?.log($0) }
    link.expired = { [weak self, weak link] in
      guard let self, self.link === link else { return }
      self.log("session unavailable · scan the dashboard pair code")
      self.focus.reset()
      self.lighting.reset()
      self.audio.stop()
      self.feedback = ReadFeedback()
      self.feed = .redacted
      self.motion.stopDeviceMotionUpdates()
      self.link?.end()
      self.link = nil
      self.publishCorner()
      DispatchQueue.main.async { self.readout.samples = [] }
      self.summary = [:]
      self.board?.resetTracking()
      self.previousPose = nil
      self.previousK = nil
      self.scanning = true
    }
    link.received = { [weak self] command in
      if command["type"] as? String == "feed" {
        guard let name = command["feed"] as? String else { throw BoardError.invalid }
        if name == "blank" {
          try self?.board?.setVideo(false)
          self?.feed = .redacted
        } else {
          guard let mode = FeedMode(rawValue: name) else { throw BoardError.invalid }
          try self?.board?.setVideo(true)
          self?.feed = mode
        }
        self?.log("feed · " + name)
        return
      }
      if command["type"] as? String == "lighting" {
        try self?.lighting.apply(command)
        self?.log("updated lighting")
        return
      }
      try self?.board?.command(command)
      self?.publishCorner()
      self?.focus.reset()
      self?.feedback = ReadFeedback()
      if self?.board?.library.settings.sound == false { self?.audio.stop() }
      self?.log("applied \(command["type"] as? String ?? "command")")
    }
    link.report = { [weak self] in self?.report() ?? [:] }
    try? self.board?.command(["type": "mode", "mode": ticket?.mode ?? "track"])
    link.begin()
  }

  private func report() -> [String: Any] {
    guard let board, let bytes = try? JSONEncoder().encode(board.library),
      var state = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
    else { return [:] }
    state["mode"] = board.mode
    if board.mode == "calibrate" { state["calibration"] = board.scan.state }
    state["feed"] = board.library.settings.video ? feed.rawValue : "blank"
    state["lighting"] = lighting.status
    if board.library.settings.video { state["snapshot"] = board.snapshot }
    state["logs"] = events
    state["latest"] = summary
    return state
  }

  private func log(_ text: String) {
    let stamp = clock.string(from: Date())
    events.insert("\(stamp)  \(text)", at: 0)
    events = Array(events.prefix(24))
    let items = events
    DispatchQueue.main.async { self.lines = items }
  }

  func session(_ session: ARSession, didFailWithError error: Error) {
    queue.async {
      self.log(error.localizedDescription)
      DispatchQueue.main.async { self.end() }
    }
  }

  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    guard slot.wait(timeout: .now()) == .success else { return }
    queue.async {
      defer { self.slot.signal() }
      autoreleasepool { self.process(frame) }
    }
  }

  private func process(_ frame: ARFrame) {
    let buffer = frame.capturedImage
    if scanning {
      guard frame.timestamp - lastFrame >= 0.2 else { return }
      lastFrame = frame.timestamp
      let request = VNDetectBarcodesRequest()
      request.symbologies = [.qr]
      try? VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])
      if let text = request.results?.first?.payloadStringValue,
        let pair = try? JSONDecoder().decode(Pair.self, from: Data(text.utf8)), pair.valid
      {
        scanning = false
        connect(pair)
      }
      return
    }
    guard let board, let link, link.authenticated else { return }
    let config = board.library.settings
    guard frame.timestamp - lastFrame >= 1.0 / Double(config.fps) - 0.002 else { return }
    lastFrame = frame.timestamp
    count += 1
    let start = ProcessInfo.processInfo.systemUptime
    let hadSnapshot = board.snapshot != nil
    let reading = motion.deviceMotion
    let omega =
      reading.map { hypot(hypot($0.rotationRate.x, $0.rotationRate.y), $0.rotationRate.z) } ?? 0
    let acceleration =
      reading.map {
        hypot(hypot($0.userAcceleration.x, $0.userAcceleration.y), $0.userAcceleration.z)
      } ?? 0
    let pose = frame.camera.transform
    let intrinsics = frame.camera.intrinsics
    var prediction = [String: Any]()
    var moving = omega > 0.15 || acceleration > 0.07
    if case .normal = frame.camera.trackingState, board.mode != "preview" {
      if let previousPose, let previousK {
        let relative = pose.inverse * previousPose
        let r = simd_float3x3(
          columns: (relative.columns.0.xyz, relative.columns.1.xyz, relative.columns.2.xyz))
        let axes = simd_float3x3(diagonal: SIMD3<Float>(1, -1, -1))
        let warp = intrinsics * axes * r * axes * previousK.inverse
        prediction["rotation"] = (0..<3).flatMap { row in (0..<3).map { col in warp[col][row] } }
        moving = moving || simd_length(relative.columns.3.xyz) > 0.008
      }
      previousPose = pose
      previousK = intrinsics
    } else {
      previousPose = nil
      previousK = nil
    }
    prediction["moving"] = moving
    var meta = board.observe(buffer, at: frame.timestamp, motion: prediction)
    if board.mode == "calibrate" {
      meta["calibration"] = board.scan.state
      publishCorner()
      if let error = meta["calibrationError"] as? String { log(error) }
    }
    let tags = meta["tags"] as? [[String: Any]] ?? []
    meta["optics"] = focus.update(
      tags: tags, hints: meta.removeValue(forKey: "hints") as? [[NSNumber]] ?? [],
      now: frame.timestamp, hold: Double(config.holdMs ?? 450) / 1000, omega: omega,
      focal: Double(frame.camera.intrinsics.columns.0.x), enabled: board.mode != "preview")
    if !hadSnapshot && board.snapshot != nil { log("tag captured") }
    let detectionMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
    if let cue = feedback.update(
      mode: board.mode, snapshot: board.snapshot != nil,
      tags: meta["tags"] as? [[String: Any]] ?? [], library: board.library, now: frame.timestamp)
    {
      do { try audio.play(cue) } catch { log("media audio unavailable") }
    }
    let camera = frame.camera
    meta["pose"] = [pose.columns.0, pose.columns.1, pose.columns.2, pose.columns.3].flatMap {
      [$0.x, $0.y, $0.z, $0.w]
    }
    meta["intrinsics"] = [
      intrinsics.columns.0.x, intrinsics.columns.1.y, intrinsics.columns.2.x,
      intrinsics.columns.2.y,
    ]
    meta["tracking"] = String(describing: camera.trackingState)
    meta["resolution"] = [CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)]
    meta["exposureMs"] = camera.exposureDuration * 1000
    meta["exposureEV"] = camera.exposureOffset
    meta["light"] = frame.lightEstimate?.ambientIntensity
    meta["uptime"] = frame.timestamp
    meta["unixMs"] =
      (Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime + frame.timestamp) * 1000
    meta["seq"] = Int(frame.timestamp * 1000)
    meta["frameCount"] = count
    meta["feed"] = config.video ? feed.rawValue : "blank"
    if let m = reading {
      meta["motionTime"] = m.timestamp
      meta["gyro"] = [m.rotationRate.x, m.rotationRate.y, m.rotationRate.z]
      meta["acceleration"] = [m.userAcceleration.x, m.userAcceleration.y, m.userAcceleration.z]
      meta["gravity"] = [m.gravity.x, m.gravity.y, m.gravity.z]
      let q = m.attitude.quaternion
      meta["quaternion"] = [q.x, q.y, q.z, q.w]
    }
    meta["detectionMs"] = detectionMs
    summary = meta
    if count % (config.fps * 5) == 0 {
      log("frame \(count) · \(board.mode) · \(meta["seen"] ?? 0)/4 corners")
    }
    guard link.canSend, var packet = try? JSONSerialization.data(withJSONObject: meta) else {
      if config.video { link.dropVideo() }
      return
    }
    var hasVideo = false
    packet.append(10)
    if config.video {
      let input = CIImage(cvPixelBuffer: buffer)
      let scale = min(1.0, CGFloat(config.width) / input.extent.width)
      let image = feed.render(input, tags: tags).transformed(
        by: CGAffineTransform(scaleX: scale, y: scale))
      let maximum = Double(config.quality) / 100
      if let data = context.jpegRepresentation(
        of: image, colorSpace: rgb,
        options: [
          kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: min(
            maximum, quality)
        ])
      {
        let target = config.mbps * 125000 / Double(config.fps)
        quality = min(maximum, max(0.10, quality * pow(target / Double(max(1, data.count)), 0.25)))
        if data.count + packet.count < 175000 {
          packet.append(data)
          hasVideo = true
        } else {
          quality = max(0.10, quality * 0.6)
        }
      }
    }
    if config.video && !hasVideo { link.dropVideo() }
    link.frame(packet, video: hasVideo)
  }
}

struct FocusPlanner {
  private var previous = Set<Int>()
  private var targetID: Int?
  private var point: CGPoint?
  private var seen = -Double.infinity
  private var applied = -Double.infinity
  private var lastHint: CGPoint?
  private var retries = 0

  mutating func next(tags: [[String: Any]], hints: [[NSNumber]], now: Double, hold: Double) -> (
    CGPoint, String
  )? {
    func location(_ coords: [NSNumber]?) -> CGPoint? {
      guard let coords, coords.count == 2 else { return nil }
      let p = CGPoint(x: coords[0].doubleValue, y: coords[1].doubleValue)
      return (0...1).contains(p.x) && (0...1).contains(p.y) ? p : nil
    }
    let fresh = tags.filter { $0["held"] as? Bool != true && $0["duplicate"] as? Bool != true }
    let pieces = fresh.filter { $0["anchor"] as? Bool != true }
    let choices = pieces.isEmpty ? fresh : pieces
    let ids = Set(choices.compactMap { $0["id"] as? Int })
    let recent = ids.subtracting(previous)
    let id = recent.min() ?? targetID.flatMap { ids.contains($0) ? $0 : nil } ?? ids.min()
    let hint = hints.compactMap(location).min { a, b in
      let ref = point ?? CGPoint(x: 0.5, y: 0.5)
      return hypot(a.x - ref.x, a.y - ref.y) < hypot(b.x - ref.x, b.y - ref.y)
    }
    let stableHint = hint.flatMap { p in
      lastHint.map { hypot($0.x - p.x, $0.y - p.y) < 0.05 } == true ? p : nil
    }
    lastHint = hint
    if let id, let tag = choices.first(where: { $0["id"] as? Int == id }),
      let p = location(tag["focus"] as? [NSNumber]), !pieces.isEmpty || stableHint == nil
    {
      if let targetID, !ids.contains(targetID) && recent.isEmpty && now - seen < hold {
        return nil
      }
      let moved = point.map { hypot($0.x - p.x, $0.y - p.y) > 0.055 } ?? true
      let changed = id != targetID || moved || retries > 0
      seen = now
      if changed && now - applied < 0.45 { return nil }
      previous = ids
      guard changed else { return nil }
      point = p
      targetID = id
      retries = 0
      applied = now
      return (p, "tag #\(id)")
    }
    guard now - seen >= max(hold, 0.35), now - applied >= (retries < 3 ? 0.95 : 2.0) else {
      return nil
    }
    guard point != nil || stableHint != nil || retries > 0 else { return nil }
    previous.removeAll()
    applied = now
    retries += 1
    if retries % 3 == 0 { return (CGPoint(x: 0.5, y: 0.5), "continuous") }
    if let stableHint, retries % 3 == 2 || point == nil { return (stableHint, "candidate") }
    return (point ?? CGPoint(x: 0.5, y: 0.5), "refocus")
  }
}

extension SIMD4 where Scalar == Float {
  fileprivate var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}

private final class FocusDriver {
  private var planner = FocusPlanner()
  private var label = "continuous"
  private var lastMeter = -Double.infinity
  private var priorCap: CMTime?
  private var lastSpeed = 30.0
  private var device: AVCaptureDevice? {
    ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera
  }

  func update(
    tags: [[String: Any]], hints: [[NSNumber]], now: Double, hold: Double,
    omega: Double, focal: Double, enabled: Bool
  ) -> [String: Any] {
    guard let camera = device else { return ["target": "system"] }
    let canAim = camera.isFocusPointOfInterestSupported && camera.isFocusModeSupported(.autoFocus)
    let action =
      enabled && canAim && !camera.isAdjustingFocus
      ? planner.next(tags: tags, hints: hints, now: now, hold: hold) : nil
    let speed = enabled ? min(240.0, max(30.0, omega * focal / 1.5)) : 30.0
    let meter = now - lastMeter > 0.4 && abs(log(speed / lastSpeed)) > 0.18
    if action != nil || meter {
      do {
        try camera.lockForConfiguration()
        defer { camera.unlockForConfiguration() }
        if let (point, reason) = action {
          camera.focusPointOfInterest = point
          camera.focusMode =
            reason == "continuous" && camera.isFocusModeSupported(.continuousAutoFocus)
            ? .continuousAutoFocus : .autoFocus
          if camera.isExposurePointOfInterestSupported
            && camera.isExposureModeSupported(.continuousAutoExposure)
          {
            camera.exposurePointOfInterest = point
            camera.exposureMode = .continuousAutoExposure
          }
          label = reason
        }
        if meter {
          let format = camera.activeFormat
          if priorCap == nil { priorCap = camera.activeMaxExposureDuration }
          var duration = CMTime(seconds: 1.0 / speed, preferredTimescale: 1_000_000)
          if let priorCap, priorCap.isNumeric { duration = min(duration, priorCap) }
          if format.minExposureDuration.isNumeric && format.maxExposureDuration.isNumeric {
            camera.activeMaxExposureDuration = max(
              format.minExposureDuration, min(duration, format.maxExposureDuration))
          }
          lastSpeed = speed
          lastMeter = now
        }
      } catch {
        label = "system"
        planner = FocusPlanner()
      }
    }
    return [
      "target": canAim ? label : "system", "adjusting": camera.isAdjustingFocus,
      "aperture": camera.lensAperture, "iso": camera.iso, "lensPosition": camera.lensPosition,
    ]
  }

  func reset() {
    defer {
      planner = FocusPlanner()
      priorCap = nil
      lastSpeed = 30
      lastMeter = -Double.infinity
      label = "continuous"
    }
    guard let camera = device, (try? camera.lockForConfiguration()) != nil else { return }
    defer { camera.unlockForConfiguration() }
    let center = CGPoint(x: 0.5, y: 0.5)
    if camera.isFocusPointOfInterestSupported { camera.focusPointOfInterest = center }
    if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
    if camera.isExposurePointOfInterestSupported { camera.exposurePointOfInterest = center }
    if camera.isExposureModeSupported(.continuousAutoExposure) {
      camera.exposureMode = .continuousAutoExposure
    }
    if let priorCap {
      let format = camera.activeFormat
      camera.activeMaxExposureDuration =
        priorCap.isNumeric && priorCap >= format.minExposureDuration
          && priorCap <= format.maxExposureDuration ? priorCap : .invalid
    }
  }
}
