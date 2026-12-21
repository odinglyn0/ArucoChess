import ARKit
import CoreMotion
import SwiftUI
import Vision

@main
struct ArucoChessApp: App {
  @StateObject private var camera = Camera()
  @Environment(\.scenePhase) private var phase

  var body: some Scene {
    WindowGroup {
      ZStack {
        LensBackground().ignoresSafeArea()
        if #available(iOS 26.0, *) {
          GlassEffectContainer(spacing: 4) { console }
        } else {
          console
        }
      }
      .preferredColorScheme(.dark)
      .onChange(of: phase, initial: true) { _, next in
        if next == .active { camera.resume() } else { camera.end() }
      }
    }
  }

  private var console: some View {
    VStack(spacing: 20) {
      HStack(spacing: 14) {
        Image(systemName: "viewfinder")
          .font(.system(size: 28, weight: .medium))
          .foregroundStyle(.mint)
        Text("initialised")
          .font(.system(.largeTitle, design: .rounded, weight: .semibold))
          .tracking(-0.9)
          .minimumScaleFactor(0.6)
          .lineLimit(1)
      }
      .padding(.horizontal, 28)
      .padding(.vertical, 16)
      .surface(.capsule)
      .padding(.top, 12)

      ScrollView {
        LazyVStack(spacing: 10) {
          ForEach(Array(camera.lines.enumerated()), id: \.offset) { _, line in
            LogEntry(line: line)
          }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
      }
      .scrollIndicators(.hidden)
      .defaultScrollAnchor(.top)

      if let project = camera.prompt {
        VStack(spacing: 8) {
          Image(systemName: "lock.shield.fill").font(.title2).foregroundStyle(.mint)
          Text("Share camera and motion with")
            .font(.subheadline)
          Text(project + ".supabase.co")
            .font(.system(.footnote, design: .monospaced, weight: .semibold))
            .textSelection(.enabled)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(18)
        .surface(.rect(cornerRadius: 28))
        .padding(.horizontal, 20)

        SessionControl(title: "Start Session", symbol: "play.fill", action: camera.accept)
      }

      if camera.running {
        SessionControl(
          title: "End Session", symbol: "stop.fill", destructive: true, action: camera.end)
      } else if camera.prompt == nil {
        SessionControl(title: "Scan Pair Code", symbol: "qrcode.viewfinder", action: camera.resume)
      }
    }
    .padding(.bottom, 18)
    .frame(maxWidth: 560)
  }
}

extension View {
  @ViewBuilder
  fileprivate func surface<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false)
    -> some View
  {
    if #available(iOS 26.0, *) {
      glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
    } else {
      background(.ultraThinMaterial, in: shape)
        .background(tint ?? .clear, in: shape)
        .overlay(shape.stroke(.white.opacity(0.24), lineWidth: 1))
    }
  }
}

private struct SessionControl: View {
  let title: String
  let symbol: String
  var destructive = false
  let action: () -> Void

  var body: some View {
    Button(role: destructive ? .destructive : nil, action: action) {
      Label(title, systemImage: symbol)
        .font(.system(.title3, design: .rounded, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.vertical, 18)
        .frame(maxWidth: 290, minHeight: 66)
        .contentShape(.capsule)
    }
    .buttonStyle(.plain)
    .surface(
      .capsule, tint: destructive ? .red.opacity(0.55) : .teal.opacity(0.54), interactive: true
    )
    .padding(.horizontal, 24)
  }
}

private struct LogEntry: View {
  let line: String

  private var symbol: String {
    if line.contains("scan") { return "qrcode.viewfinder" }
    if line.contains("captured") { return "checkmark.viewfinder" }
    if line.contains("frame") { return "waveform.path.ecg" }
    if line.contains("authorised") { return "lock.open.fill" }
    if line.contains("realtime") { return "antenna.radiowaves.left.and.right" }
    if line.contains("ended") { return "stop.circle" }
    if line.contains("unavailable") || line.contains("expired") {
      return "exclamationmark.triangle"
    }
    return "terminal"
  }

  var body: some View {
    let parts = line.components(separatedBy: "  ")
    HStack(spacing: 14) {
      Image(systemName: symbol)
        .font(.system(size: 19, weight: .medium))
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(.mint)
        .frame(width: 26)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 5) {
        if parts.count > 1 {
          Text(parts[0]).font(.system(.caption2, design: .monospaced, weight: .medium))
            .foregroundStyle(.white.opacity(0.72))
        }
        Text(parts.dropFirst(parts.count > 1 ? 1 : 0).joined(separator: "  "))
          .font(.system(.subheadline, design: .monospaced, weight: .medium))
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 15)
    .surface(.rect(cornerRadius: 24))
    .accessibilityElement(children: .combine)
  }
}

private struct LensBackground: View {
  var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      ZStack {
        LinearGradient(
          colors: [
            Color(red: 0.02, green: 0.12, blue: 0.22), Color(red: 0.01, green: 0.045, blue: 0.115),
          ],
          startPoint: .top, endPoint: .bottom)
        RadialGradient(
          colors: [Color(red: 0.02, green: 0.76, blue: 0.68), .clear],
          center: UnitPoint(x: 0.96, y: 0.19), startRadius: 0, endRadius: width * 0.92)
        RadialGradient(
          colors: [Color(red: 0.07, green: 0.37, blue: 0.82), .clear],
          center: UnitPoint(x: 0.04, y: 0.83), startRadius: 0, endRadius: width)
        ForEach(0..<3, id: \.self) { i in
          let radius = width * (0.78 + CGFloat(i) * 0.20)
          Circle()
            .fill(
              LinearGradient(
                colors: [
                  .mint.opacity(0.30), .cyan.opacity(0.04), .indigo.opacity(0.25),
                  .black.opacity(0.08),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .overlay(
              Circle().strokeBorder(
                AngularGradient(
                  colors: [.clear, .white.opacity(0.38), .clear, .mint.opacity(0.52), .clear],
                  center: .center),
                lineWidth: 1.25)
            )
            .frame(width: radius * 2, height: radius * 2)
            .shadow(color: .black.opacity(0.32), radius: 32, x: -18, y: -16)
            .position(x: width * 1.08, y: height * 0.73)
        }
      }
      .frame(width: width, height: height)
      .clipped()
    }
    .accessibilityHidden(true)
  }
}

final class Camera: NSObject, ObservableObject, ARSessionDelegate {
  @Published var lines = [String]()
  @Published var running = false
  @Published var prompt: String?
  private let session = ARSession()
  private let motion = CMMotionManager()
  private let queue = DispatchQueue(label: "chess.frames", qos: .userInitiated)
  private let slot = DispatchSemaphore(value: 1)
  private let context = CIContext(options: [.cacheIntermediates: false])
  private let rgb = CGColorSpaceCreateDeviceRGB()
  private var board: Board?
  private var link: Link?
  private var candidate: Pair?
  private var scanning = false
  private var events = [String]()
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
    UIApplication.shared.isIdleTimerDisabled = true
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
        self.log("scan the dashboard pair code")
        let config = ARWorldTrackingConfiguration()
        config.isAutoFocusEnabled = true
        if let format = ARWorldTrackingConfiguration.supportedVideoFormats.first(where: {
          $0.imageResolution.width == 1920 && $0.framesPerSecond == 30
        }) {
          config.videoFormat = format
        }
        self.session.run(config, options: [.resetTracking, .removeExistingAnchors])
      } catch {
        self.log("database unavailable")
        DispatchQueue.main.async { self.end() }
      }
    }
  }

  func end() {
    guard running else { return }
    running = false
    prompt = nil
    UIApplication.shared.isIdleTimerDisabled = false
    queue.async {
      self.scanning = false
      self.session.pause()
      self.motion.stopDeviceMotionUpdates()
      self.audio.stop()
      self.feedback = ReadFeedback()
      self.link?.end()
      self.link = nil
      self.candidate = nil
      self.summary = [:]
      self.board?.resetCapture()
      self.log("session ended")
    }
  }

  func accept() {
    prompt = nil
    queue.async { [self] in
      guard let pair = self.candidate else { return }
      self.candidate = nil
      let link = Link(pair, queue: self.queue)
      self.link = link
      self.motion.deviceMotionUpdateInterval = 1.0 / 60
      self.motion.startDeviceMotionUpdates()
      link.log = { [weak self] in self?.log($0) }
      link.expired = { [weak self, weak link] in
        guard let self, self.link === link else { return }
        self.log("pairing expired or cloud unavailable")
        DispatchQueue.main.async { self.end() }
      }
      link.received = { [weak self] command in
        try self?.board?.command(command)
        self?.feedback = ReadFeedback()
        if self?.board?.library.settings.sound == false { self?.audio.stop() }
        self?.log("applied \(command["type"] as? String ?? "command")")
      }
      link.report = { [weak self] in self?.report() ?? [:] }
      try? self.board?.command(["type": "mode", "mode": "track"])
      link.begin()
    }
  }

  private func report() -> [String: Any] {
    guard let board, let bytes = try? JSONEncoder().encode(board.library),
      var state = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
    else { return [:] }
    state["mode"] = board.mode
    state["snapshot"] = board.snapshot
    state["logs"] = events
    state["latest"] = summary
    return state
  }

  private func log(_ text: String) {
    let stamp = Date().formatted(date: .omitted, time: .standard)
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
        candidate = pair
        DispatchQueue.main.async { if self.running { self.prompt = pair.project } }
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
    var meta = board.observe(buffer)
    if !hadSnapshot && board.snapshot != nil { log("tag captured") }
    let detectionMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
    if let cue = feedback.update(
      mode: board.mode, snapshot: board.snapshot != nil,
      tags: meta["tags"] as? [[String: Any]] ?? [], library: board.library, now: frame.timestamp)
    {
      do { try audio.play(cue) } catch { log("media audio unavailable") }
    }
    let camera = frame.camera
    let pose = camera.transform
    let intrinsics = camera.intrinsics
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
    meta["seq"] = count
    if let m = motion.deviceMotion {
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
      return
    }
    packet.append(10)
    if config.video {
      let input = CIImage(cvPixelBuffer: buffer)
      let scale = min(1.0, CGFloat(config.width) / input.extent.width)
      let image = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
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
        } else {
          quality = max(0.10, quality * 0.6)
        }
      }
    }
    link.frame(packet)
  }
}
