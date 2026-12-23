import ARKit
import AVFoundation
import CoreMotion
import MediaAccessibility
import SwiftUI
import Vision

@main
struct ArucoChessApp: App {
  @StateObject private var camera = Camera()
  @Environment(\.scenePhase) private var phase

  var body: some Scene {
    WindowGroup {
      Group {
        if camera.paired {
          VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
              Text("initialised")
                .font(.system(.title2, design: .monospaced, weight: .medium))
                .accessibilityAddTraits(.isHeader)
              Spacer(minLength: 0)
              ThermalStatus()
            }
            .lineLimit(1).minimumScaleFactor(0.7)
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
            if let scan = camera.corner {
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
            StreamFooter(readout: camera.readout)
            Button("End Session", role: .destructive, action: camera.end)
              .foregroundStyle(.red)
              .buttonStyle(ConsoleButton())
              .padding(.vertical, 16)
          }
        } else {
          Text(camera.prompt)
            .font(.system(.title2, design: .monospaced, weight: .medium))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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

private struct ThermalStatus: View {
  @State private var thermal = ProcessInfo.processInfo.thermalState
  @Environment(\.scenePhase) private var phase

  private var display: (String, Color) {
    switch thermal {
    case .nominal: return ("nominal", .secondary)
    case .fair: return ("fair", .yellow)
    case .serious: return ("serious", .orange)
    case .critical: return ("critical", .red)
    @unknown default: return ("unknown", .secondary)
    }
  }

  var body: some View {
    Label(display.0, systemImage: "thermometer.medium")
      .font(.system(.caption, design: .monospaced, weight: .medium))
      .foregroundStyle(display.1)
      .accessibilityLabel("Thermal state, " + display.0)
      .onReceive(
        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
          .receive(on: DispatchQueue.main)
      ) { _ in
        thermal = ProcessInfo.processInfo.thermalState
      }
      .onChange(of: phase, initial: true) { _, state in
        if state == .active { thermal = ProcessInfo.processInfo.thermalState }
      }
  }
}

private struct ResourceSampler {
  private var lastTime = mach_absolute_time()
  private var ticks: UInt64?
  private var cpu: Double?
  private let cores = Double(ProcessInfo.processInfo.activeProcessorCount)

  private func info<T>(_ flavor: Int32, _ target: inout T) -> Bool {
    var count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
    let capacity = Int(count)
    return withUnsafeMutablePointer(to: &target) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
        task_info(mach_task_self_, task_flavor_t(flavor), $0, &count) == KERN_SUCCESS
      }
    }
  }

  mutating func next() -> (Double?, Double?) {
    var workload = task_absolutetime_info_data_t()
    var memory = task_vm_info_data_t()
    let now = mach_absolute_time()
    if info(TASK_ABSOLUTETIME_INFO, &workload) {
      let total = workload.total_user + workload.total_system
      if let ticks, total >= ticks, now > lastTime {
        let instant = min(100, 100 * Double(total - ticks) / Double(now - lastTime) / cores)
        cpu = (cpu ?? instant) * 0.88 + instant * 0.12
      }
      ticks = total
      lastTime = now
    } else {
      cpu = nil
    }
    let mb = info(TASK_VM_INFO, &memory) ? Double(memory.phys_footprint) / 1_000_000 : nil
    return (cpu, mb)
  }
}

final class StreamReadout: ObservableObject {
  struct Point {
    let time: Double
    let rtt: Double?
    let cpu: Double?
    let mb: Double?
  }

  @Published var last: StreamSample?
  @Published private(set) var current: Point?
  private(set) var points = [Point]()
  private(set) var limits = [100.0, 25.0, 100.0]
  private let worker = DispatchQueue(label: "chess.resources", qos: .userInitiated)
  private var timer: DispatchSourceTimer?
  private var generation = 0
  private var latency: Double?
  private var nextScale = 0.0

  func reset() {
    generation += 1
    timer?.cancel()
    timer = nil
    current = nil
    last = nil
    latency = nil
    points.removeAll()
    nextScale = 0
    limits = [100, 25, 100]
  }

  func append(_ sample: StreamSample) {
    last = sample
    guard timer == nil else { return }
    let epoch = generation
    var sampler = ResourceSampler()
    let source = DispatchSource.makeTimerSource(queue: worker)
    source.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(1))
    source.setEventHandler { [weak self] in
      let now = ProcessInfo.processInfo.systemUptime
      let (cpu, mb) = sampler.next()
      DispatchQueue.main.async { [weak self] in
        guard let self, epoch == self.generation else { return }
        self.add(now: now, cpu: cpu, mb: mb)
      }
    }
    timer = source
    source.resume()
  }

  private func add(now: Double, cpu: Double?, mb: Double?) {
    if let last, now - last.time < 1, let rtt = last.rtt {
      latency = (latency ?? rtt) * 0.84 + rtt * 0.16
    } else {
      latency = nil
    }
    let point = Point(time: now, rtt: latency, cpu: cpu, mb: mb)
    if now - (points.last?.time ?? -1) >= 0.045 {
      points.append(point)
      while let first = points.first, now - first.time > 20.2 { points.removeFirst() }
    }
    if now >= nextScale {
      nextScale = now + 0.2
      let peaks: [Double] = [
        points.compactMap(\.rtt).max() ?? 0, points.compactMap(\.cpu).max() ?? 0,
        points.compactMap(\.mb).max() ?? 0,
      ]
      for i in 0..<3 {
        let unit: Double = [10.0, 5.0, 25.0][i]
        let rounded = ceil(peaks[i] * 1.12 / unit) * unit
        let top = min(i == 1 ? 100.0 : Double.infinity, max(unit, rounded))
        limits[i] =
          points.count < 3 ? top : limits[i] + (top - limits[i]) * (top > limits[i] ? 0.7 : 0.15)
      }
    }
    current = point
  }
}

private struct StreamFooter: View {
  @ObservedObject var readout: StreamReadout
  private let colours = [Color.white, Color.mint, Color.orange]

  private func metric(_ label: String, _ value: String, _ colour: Color = .white) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label).foregroundStyle(.secondary).font(.caption2)
      Text(value).font(.system(.caption, design: .monospaced)).foregroundStyle(colour)
    }
    .lineLimit(1).minimumScaleFactor(0.65)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func number(_ value: Double?) -> String {
    value.map { String(format: "%.0f", $0) } ?? "–"
  }

  var body: some View {
    if let last = readout.last {
      VStack(spacing: 10) {
        HStack(spacing: 4) {
          metric("RTT", number(last.rtt) + "ms")
          metric("CPU", number(readout.current?.cpu) + "%", colours[1])
          metric("RAM", number(readout.current?.mb) + "MB", colours[2])
          metric("FPS", String(last.fps))
          metric("Mbps", String(format: "%.2f", last.mbps))
          metric("Drops", String(last.drops))
        }
        let limits = readout.limits
        HStack(spacing: 8) {
          VStack(alignment: .trailing, spacing: 1) {
            ForEach(0..<3, id: \.self) { i in
              Text(number(limits[i]) + ["ms", "%", "MB"][i]).foregroundStyle(colours[i])
            }
            Spacer(minLength: 0)
            Text("0").foregroundStyle(.secondary)
          }
          .font(.system(size: 10, design: .monospaced)).frame(width: 50, alignment: .trailing)
          TimelineView(.animation) { timeline in
            let time = ProcessInfo.processInfo.systemUptime + timeline.date.timeIntervalSinceNow
            let points = readout.points
            let head = readout.current
            Canvas { context, size in
              var guides = Path()
              for fraction in [0.0, 0.5, 1.0] {
                let y = 2 + fraction * (size.height - 4)
                guides.move(to: CGPoint(x: 0, y: y))
                guides.addLine(to: CGPoint(x: size.width, y: y))
              }
              context.stroke(guides, with: .color(.white.opacity(0.14)), lineWidth: 0.5)
              let keys: [KeyPath<StreamReadout.Point, Double?>] = [\.rtt, \.cpu, \.mb]
              for i in [2, 1, 0] {
                var trace = Path()
                var prior = -Double.infinity
                func draw(_ point: StreamReadout.Point) {
                  guard let value = point[keyPath: keys[i]] else {
                    prior = -.infinity
                    return
                  }
                  let target = CGPoint(
                    x: size.width * (1 - (time - point.time) / 20),
                    y: 2 + (size.height - 4) * (1 - min(1, value / limits[i])))
                  if point.time - prior > 0.25 {
                    trace.move(to: target)
                  } else {
                    trace.addLine(to: target)
                  }
                  prior = point.time
                }
                for point in points { draw(point) }
                if let head { draw(head) }
                context.stroke(
                  trace, with: .color(colours[i].opacity(0.9)),
                  style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
              }
            }.clipped()
          }
        }
        .frame(height: 74)
        .accessibilityLabel("Supabase latency, app CPU and memory over 20 seconds")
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

struct ContrastDrop {
  private var since: Double?
  private var last = -Double.infinity
  private var next = 0.0
  private var ready = true

  mutating func trigger(contrast: Double, now: Double, available: Bool) -> Bool {
    if now - last > 0.45 || now < last { since = nil }
    last = now
    if contrast >= 35 { ready = true }
    guard contrast < 26, contrast > 3, available, ready, now >= next else {
      since = nil
      return false
    }
    if since == nil { since = now }
    guard now - (since ?? now) >= 0.35 else { return false }
    since = nil
    next = now + 30
    ready = false
    return true
  }
}

struct HighlightMeter {
  private var bright = 0
  private var fused = 0
  private var next = 0.0
  private var started = 0.0
  private(set) var active = false
  private(set) var settlingUntil = 0.0
  private(set) var target: Float = -4.5
  private var lastRevision = ""
  private var lastClipped = false

  mutating func update(
    at now: Double, clipped: Double, level: Double, reliable: Bool, paired: Bool,
    revision: String, changed: Bool
  ) {
    if active {
      fused = paired ? fused + 1 : 0
      if fused >= 3 || !reliable || now - started >= 1.25 {
        if !reliable { target = min(-2.5, target + 0.5) }
        else if fused < 3 { target = max(-5, target - 0.5) }
        active = false
        settlingUntil = now + 0.55
        next = now + (fused >= 3 ? 30 : 8)
        bright = 0
      }
      return
    }
    if now < settlingUntil { return }
    if revision != lastRevision || changed || (clipped >= 0.12 && !lastClipped) {
      next = min(next, max(started + 4, now + 0.5))
      lastRevision = revision
    }
    lastClipped = clipped >= 0.12
    bright = reliable && clipped >= 0.12 && level >= 78 ? min(5, bright + 1) : 0
    if bright >= 4 && now >= next {
      active = true
      started = now
      fused = 0
    }
  }
}

private final class TorchModulation {
  private let worker = DispatchQueue(label: "chess.light", qos: .userInitiated)
  private var source: DispatchSourceTimer?
  private var restore: (() -> Void)?

  var active: Bool { worker.sync { source != nil } }

  func cancel() { worker.sync { finish() } }

  private func finish() {
    source?.cancel()
    source = nil
    restore?()
    restore = nil
  }

  private func permitted(_ device: AVCaptureDevice) -> Bool {
    let thermal = ProcessInfo.processInfo.thermalState
    return device.isTorchAvailable && device.isTorchActive && device.torchMode == .on
      && thermal != .serious && thermal != .critical && !MADimFlashingLightsEnabled()
  }

  private func set(_ level: Float, on device: AVCaptureDevice) throws {
    try device.lockForConfiguration()
    defer { device.unlockForConfiguration() }
    guard device.torchMode == .on && device.isTorchActive else { throw BoardError.lighting }
    try device.setTorchModeOn(level: level)
  }

  func begin(_ device: AVCaptureDevice, completion: @escaping (String) -> Void) {
    worker.sync {
      let base = device.torchLevel
      guard source == nil, permitted(device), (0.08...0.5).contains(base) else { return }
      let high = base * 1.005
      let timer = DispatchSource.makeTimerSource(queue: worker)
      source = timer
      restore = { [weak self] in
        if device.torchLevel != base { try? self?.set(base, on: device) }
      }
      let start = ProcessInfo.processInfo.systemUptime
      var previous = start
      var count = 0
      var measured: Float = 0
      timer.setEventHandler { [weak self] in
        guard let self, self.source != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let actual = device.torchLevel
        let error = abs(now - start - Double(count) * 0.025)
        guard count < 40, now - start < 1, error < 0.010, count == 0 || now - previous >= 0.016,
          self.permitted(device), abs(actual - base) <= base * 0.008
        else {
          self.finish()
          completion("torch · 20 Hz target · \(count) level requests in \(Int((now-start)*1000)) ms")
          return
        }
        if count == 1 { measured = actual }
        if count == 2 && measured <= actual {
          self.finish()
          completion("torch · level step unresolved · steady illumination")
          return
        }
        do {
          try self.set(count.isMultiple(of: 2) ? high : base, on: device)
          previous = now
          count += 1
        } catch {
          self.finish()
          completion("torch · modulation unavailable")
        }
      }
      timer.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(1))
      timer.resume()
    }
  }
}

private final class CameraLighting {
  private let modulation = TorchModulation()
  private var drop = ContrastDrop()

  func sample(_ meta: [String: Any], at now: Double, tracking: Bool, report: @escaping (String) -> Void) {
    let contrast = meta["contrast"] as? Double ?? 0
    let glare = meta["glare"] as? Double ?? 1
    let available = tracking && !compensating(at: now) && power >= 8 && glare < 0.025 && !MADimFlashingLightsEnabled()
    if modulation.active {
      if !available || contrast >= 35 { modulation.cancel() }
      return
    }
    if drop.trigger(contrast: contrast, now: now, available: available), let lamp {
      modulation.begin(lamp, completion: report)
    }
  }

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

  private var localHighlights = HighlightMeter()
  var bracketing: Bool { localHighlights.active }
  func compensating(at now: Double) -> Bool { bracketing || now < localHighlights.settlingUntil }
  private var sceneEV: Float = 0
  private var metered = -Double.infinity
  private var power = 0
  private var weak = 0
  private var ev: Float = 0

  func adjust(_ observation: [String: Any], now: Double, acquired: Bool, moving: Bool, photo: Bool) -> String? {
    guard !modulation.active, let level = observation["brightness"] as? Double else { return nil }
    let fit = observation["fit"] as? [String: Any]
    let edges = fit?["segments"] as? Int ?? 0
    let contrast = observation["contrast"] as? Double ?? 0
    let glare = observation["glare"] as? Double ?? 0
    let optics = observation["optics"] as? [String: Any]
    let focusing = optics?["adjusting"] as? Bool == true
    let poor = !acquired || focusing || contrast < 23 || (fit?["source"] != nil && edges < 60)
    weak = poor ? min(5, weak + 1) : 0
    let thermal = ProcessInfo.processInfo.thermalState
    let hot = thermal == .serious || thermal == .critical
    let clipped = observation["boardGlare"] as? Double ?? 0
    let report = observation["recognition"] as? [String: Any]
    let locked = acquired && !moving && edges >= 55 && (observation["seen"] as? Int ?? 0) >= 3
    let reliable = locked && !photo && report != nil && observation["fusionRejected"] == nil
      && (bracketing || (report?["proposal"] == nil && observation["bracketReady"] as? Bool == true
        && observation["sampleAgeMs"] != nil && report?["illegal"] == nil))
    let previous = bracketing
    localHighlights.update(
      at: now, clipped: clipped, level: observation["boardLuma"] as? Double ?? 0,
      reliable: reliable, paired: observation["fused"] != nil,
      revision: report?["revision"] as? String ?? "", changed: observation["paused"] != nil)
    if bracketing || previous || ev != sceneEV {
      if let device = camera {
        let target = bracketing ? max(device.minExposureTargetBias, localHighlights.target) : sceneEV
        if target != ev {
          do {
            try apply(["bias": NSNumber(value: target)])
            ev = target
            return "glare · EV " + String(target)
          } catch { return "glare · exposure unavailable" }
        }
      }
      return nil
    }
    guard !compensating(at: now), now - metered > 0.85 else { return nil }
    metered = now
    var next = power
    if hot {
      next = 0
    } else if glare > 0.10 || level > 160 || clipped >= 0.12 {
      next = max(0, power - 8)
    } else if contrast < 28 && weak >= 2 && glare < 0.025 && level < 126 && power < 30 {
      next = min(30, power + 10)
    } else if moving && level < 125 && glare < 0.04 && power < 24 {
      next = power + 6
    } else if level < 48 || (weak >= 2 && (level < 88 || (contrast < 23 && level < 112))) {
      next = min(50, power + 8)
    } else if !poor && level > 125 && contrast > 36 {
      next = max(0, power - 4)
    }
    let highlights = glare > 0.10 || level > 180 || (ev < 0 && (glare > 0.03 || level > 152))
    let bias: Float = highlights ? -0.65 : level < 75 && !moving ? 0.5 : 0
    var changed = false
    if next != power, next == 0 || lamp?.isTorchAvailable == true {
      do {
        try apply(["torch": next])
        power = next
        changed = true
      } catch { return "auto · torch unavailable" }
    }
    if ev != bias, let device = camera {
      let target = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, bias))
      do {
        try apply(["bias": NSNumber(value: target)])
        ev = target
        sceneEV = target
        changed = true
      } catch { return "auto · exposure unavailable" }
    }
    return changed ? "auto · torch \(power)% · EV \(ev) · luma \(Int(level)) · edges \(edges)" : nil
  }

  private func apply(_ command: [String: Any]) throws {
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
    modulation.cancel()
    if torchSet { try? apply(["torch": 0]) }
    if let initialBias { try? apply(["bias": NSNumber(value: initialBias)]) }
    initialBias = nil
    power = 0
    weak = 0
    ev = 0
    metered = -.infinity
    localHighlights = HighlightMeter()
    sceneEV = 0
  }
}

private struct BoardMeasure {
  typealias V = SIMD3<Float>
  struct Viewpoint {
    let origin: V
    let rays: [V]
    let time: Double
  }
  private var previous: Viewpoint?
  private var last: [String: Any]?
  private var lastTime = -Double.infinity
  private var next = 0.0
  private var layout = [Int]()

  private func lengths(_ nodes: [V], method: String) -> [String: Any]? {
    func distance(_ a: Int, _ b: Int) -> Float { simd_distance(nodes[a], nodes[b]) * 1000 }
    var width = [Float]()
    var height = [Float]()
    for row in 0..<8 {
      for file in 0..<8 {
        let i = row * 9 + file
        width.append((distance(i, i + 1) + distance(i + 9, i + 10)) / 2)
        height.append((distance(i, i + 9) + distance(i + 1, i + 10)) / 2)
      }
    }
    let sides = (width + height).sorted()
    let pitch = sides[64]
    guard pitch.isFinite, pitch > 0, sides[6] > pitch * 0.66, sides[121] < pitch * 1.45 else {
      return nil
    }
    var spansX = [Float]()
    var spansY = [Float]()
    for i in 0...8 {
      spansX.append(distance(i * 9, i * 9 + 8))
      spansY.append(distance(i, i + 72))
    }
    let x = spansX.sorted()[4]
    let y = spansY.sorted()[4]
    guard x.isFinite, y.isFinite, abs(x - y) < 0.12 * max(x, y),
      spansX.allSatisfy({ abs($0 - x) < 0.14 * x }), spansY.allSatisfy({ abs($0 - y) < 0.14 * y })
    else { return nil }
    let cells = (0..<64).map { [Int(width[$0].rounded()), Int(height[$0].rounded())] }
    return [
      "width": Int(x.rounded()), "height": Int(y.rounded()), "pitch": Int(pitch.rounded()),
      "cells": cells, "source": method,
    ]
  }

  private func triangulate(_ a: Viewpoint, _ b: Viewpoint) -> [V]? {
    let offset = b.origin - a.origin
    guard simd_length(offset) > 0.035 else { return nil }
    var nodes = [V]()
    for i in 0..<81 {
      let u = a.rays[i]
      let v = b.rays[i]
      let dot = simd_dot(u, v)
      let determinant = 1 - dot * dot
      guard determinant > 0.004 else { return nil }
      let t = (simd_dot(offset, u) - dot * simd_dot(offset, v)) / determinant
      let s = dot * t - simd_dot(offset, v)
      guard t > 0, s > 0, t < 10, s < 10 else { return nil }
      let p = a.origin + t * u
      let q = b.origin + s * v
      guard simd_distance(p, q) < max(0.003, 0.008 * s) else { return nil }
      nodes.append((p + q) * 0.5)
    }
    return nodes
  }

  private func plane(_ frame: ARFrame, _ view: Viewpoint) -> [V]? {
    guard let points = frame.rawFeaturePoints, points.points.count >= 12 else { return nil }
    let r = view.rays
    let a = simd_cross(simd_cross(r[0], r[8]), simd_cross(r[72], r[80]))
    let b = simd_cross(simd_cross(r[0], r[72]), simd_cross(r[8], r[80]))
    let normal = simd_normalize(simd_cross(a, b))
    let directions = [0, 8, 80, 72, 0]
    let edges = (0..<4).map { simd_cross(r[directions[$0]], r[directions[$0 + 1]]) }
    guard abs(simd_dot(normal, r[40])) > 0.32 else { return nil }
    var depths = [Float]()
    for point in points.points {
      let relative = point - view.origin
      guard simd_dot(relative, r[40]) > 0,
        edges.allSatisfy({ simd_dot($0, relative) * simd_dot($0, r[40]) >= 0 })
      else { continue }
      depths.append(simd_dot(relative, normal))
    }
    guard depths.count >= 12 else { return nil }
    depths.sort()
    let median = depths[depths.count / 2]
    let tolerance = max(0.004, abs(median) * 0.025)
    guard depths.filter({ abs($0 - median) < tolerance }).count * 4 >= depths.count * 3 else {
      return nil
    }
    var nodes = [V]()
    for ray in r {
      let depth = median / simd_dot(normal, ray)
      guard depth > 0, depth < 10 else { return nil }
      nodes.append(view.origin + ray * depth)
    }
    return nodes
  }

  mutating func update(_ frame: ARFrame, meta: [String: Any], anchors: [Int]) -> [String: Any]? {
    let now = frame.timestamp
    if anchors != layout {
      self = BoardMeasure()
      layout = anchors
    }
    guard case .normal = frame.camera.trackingState,
      meta["gridHeld"] as? Bool != true,
      let fit = meta["fit"] as? [String: Any], fit["corrected"] as? Bool == true,
      let grid = meta["grid"] as? [[[NSNumber]]], grid.count == 9
    else {
      if now - lastTime > 1 { last = nil }
      return nil
    }
    if now < next { return last }
    next = now + 0.32
    let pose = frame.camera.transform
    let k = frame.camera.intrinsics.inverse
    var rays = [V]()
    for row in grid {
      for p in row where p.count == 2 {
        let v = k * V(p[0].floatValue, p[1].floatValue, 1)
        let direction = pose * SIMD4<Float>(v.x, -v.y, -v.z, 0)
        rays.append(simd_normalize(direction.xyz))
      }
    }
    guard rays.count == 81 else { return nil }
    let view = Viewpoint(origin: pose.columns.3.xyz, rays: rays, time: now)
    var estimate: [String: Any]?
    if let previous, now - previous.time < 8, let points = triangulate(previous, view) {
      estimate = lengths(points, method: "ARKit parallax")
    }
    if previous == nil || now - (previous?.time ?? 0) > 8 || estimate != nil { previous = view }
    if estimate == nil, let points = plane(frame, view) {
      estimate = lengths(points, method: "ARKit feature plane")
    }
    if let estimate {
      last = estimate
      lastTime = now
    } else if now - lastTime > 2 {
      last = nil
    }
    return last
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
  @Published private(set) var paired = false
  @Published private(set) var prompt = "Point at QR code."
  private var running = false
  private let session = ARSession()
  private let motion = CMMotionManager()
  private let lighting = CameraLighting()
  private let focus = FocusDriver()
  private var previousPose: simd_float4x4?
  private var previousK: simd_float3x3?
  private var feed = FeedMode.colour
  private let queue = DispatchQueue(label: "chess.frames", qos: .userInitiated)
  private let slot = DispatchSemaphore(value: 1)
  private let context = CIContext(options: [.cacheIntermediates: false])
  private let rgb = CGColorSpaceCreateDeviceRGB()
  private var board: Board?
  private var link: Link?
  private var scanning = false
  private var events = [String]()
  private var outbound = [String]()
  private var announced = false
  private var priorSource = ""
  private var lastOptics = ""
  private var nextLog = 0.0
  private var lastSampleTime = 0.0
  private let clock: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter
  }()
  private var lastFrame = 0.0
  private var count = 0
  private let audio = MediaFeedback()
  private var quality = 0.65
  private var measurement = BoardMeasure()
  private var network: StreamSample?
  private var bitrateAlert = BitrateAlert()
  private var cost = 25.0
  private var summary = [String: Any]()

  private var still: Snapshot?

  private func telemetry(_ frame: ARFrame, _ reading: CMDeviceMotion?) -> [String: Any] {
    var meta = [String: Any]()
    let pose = frame.camera.transform
    let intrinsics = frame.camera.intrinsics
    let buffer = frame.capturedImage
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
    if let m = reading {
      meta["motionTime"] = m.timestamp
      meta["gyro"] = [m.rotationRate.x, m.rotationRate.y, m.rotationRate.z]
      meta["acceleration"] = [m.userAcceleration.x, m.userAcceleration.y, m.userAcceleration.z]
      meta["gravity"] = [m.gravity.x, m.gravity.y, m.gravity.z]
      let q = m.attitude.quaternion
      meta["quaternion"] = [q.x, q.y, q.z, q.w]
    }
    return meta
  }

  private func capture(_ command: [String: Any]) throws {
    guard let id = command["id"] as? String, UUID(uuidString: id) != nil,
      let link, link.joined, let board,
      command["fullFrame"] as? Bool == true, still == nil
    else { throw BoardError.invalid }
    let shot = Snapshot(id)
    still = shot
    log("High-resolution photo · sharing full frame")
    if lighting.compensating(at: ProcessInfo.processInfo.systemUptime) {
      queue.asyncAfter(deadline: .now() + 0.9) { [weak self, weak shot] in
        guard let self, let shot, self.still === shot else { return }
        self.requestFrame(shot, board: board, pair: link.pair)
      }
    } else {
      requestFrame(shot, board: board, pair: link.pair)
    }
    queue.asyncAfter(deadline: .now() + 60) { [weak self, weak shot] in
      guard let shot, self?.still === shot else { return }
      self?.stopSnapshot()
    }
  }

  private func requestFrame(_ shot: Snapshot, board: Board, pair: Pair) {
    session.captureHighResolutionFrame { [weak self, weak shot] frame, _ in
      guard let self, let shot else { return }
      let reading = self.motion.deviceMotion
      self.queue.async { [weak self, weak shot] in
        guard let self, let shot, self.still === shot else { return }
        guard let frame else {
          self.log("High-resolution capture failed")
          self.stopSnapshot()
          return
        }
        if board.library.settings.sound != false { try? self.audio.play(.ching) }
        var meta = self.telemetry(frame, reading)
        meta["observation"] = self.summary
        meta["moves"] = board.library.moves
        meta["settings"] = board.library.settings.detector
        shot.send(frame, metadata: meta, settings: board.library.settings, pair: pair) {
          [weak self, weak shot] ok in
          guard let self, let shot else { return }
          self.queue.asyncAfter(deadline: .now() + 1) {
            guard self.still === shot else { return }
            self.log(ok ? "Photo sent" : "Photo upload failed")
            self.stopSnapshot()
          }
        }
      }
    }
  }

  private func stopSnapshot() {
    still?.cancel()
    still = nil
  }

  func resume() {
    guard !running else { return }
    guard ARWorldTrackingConfiguration.isSupported else {
      prompt = "Camera tracking unavailable"
      return
    }
    prompt = "Point at QR code."
    guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
      if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
        AVCaptureDevice.requestAccess(for: .video) { _ in
          DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .active { self.resume() }
          }
        }
      } else {
        prompt = "Enable camera access in Settings"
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
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        if let format = formats.first(where: {
          $0.imageResolution.width == 1920 && $0.framesPerSecond == 30
            && $0.isRecommendedForHighResolutionFrameCapturing
        }) ?? ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing
          ?? formats.first(where: {
          $0.imageResolution.width == 1920 && $0.framesPerSecond == 30
        }) {
          config.videoFormat = format
        }
        self.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        if let ticket = ResumeTicket.load() {
          self.connect(ticket.pair, ticket: ticket)
        } else {
          self.log("scan the dashboard pair code")
        }
      } catch {
        DispatchQueue.main.async {
          self.stop(revoke: false)
          self.prompt = "Database unavailable"
        }
      }
    }
  }

  func end() {
    paired = false
    prompt = "Point at QR code."
    queue.async { self.disconnect(revoke: true, scan: true) }
  }

  func stop(revoke: Bool) {
    guard running else { return }
    running = false
    paired = false
    queue.async {
      self.session.pause()
      self.disconnect(revoke: revoke, scan: false)
    }
  }

  private func disconnect(revoke: Bool, scan: Bool) {
    stopSnapshot()
    self.scanning = scan
    self.focus.reset()
    self.lighting.reset()
    self.feed = .colour
    self.motion.stopDeviceMotionUpdates()
    self.audio.stop()
    self.link?.end(revoke: revoke)
    if revoke { ResumeTicket.clear() }
    self.link = nil
    self.publishCorner()
    DispatchQueue.main.async {
      self.readout.reset()
    }
    self.summary = [:]
    self.board?.resetTracking()
    self.previousPose = nil
    self.previousK = nil
    self.log("session ended")
  }

  private func connect(_ pair: Pair, ticket: ResumeTicket? = nil) {
    let link = Link(pair, queue: self.queue, ticket: ticket)
    self.link = link
    audio.speechEvent = { [weak self] message in
      self?.queue.async { [weak self] in self?.trace(message) }
    }
    self.motion.deviceMotionUpdateInterval = 1.0 / 60
    self.motion.startDeviceMotionUpdates()
    board?.onCorner = { [weak self] slot, id in
      guard let self, let board = self.board else { return }
      self.announced = false
      let next = board.scan.index.map { "next · " + CornerScan.labels[$0] } ?? "board saved"
      self.log("\(CornerScan.labels[slot]) #\(id) · " + next)
      if board.library.settings.sound != false {
        do { try self.audio.play(.beep) } catch { self.log("media audio unavailable") }
      }
    }
    measurement = BoardMeasure()
    announced = false
    priorSource = ""
    lastOptics = ""
    lastSampleTime = 0
    outbound.removeAll()
    network = nil
    bitrateAlert = BitrateAlert()
    events.removeAll()
    link.onDrop = { [weak self] in
      guard let self, self.board?.library.settings.video == true else { return }
      try? self.audio.play(.chirp)
    }
    link.trace = { [weak self] in self?.trace($0) }
    link.onSample = { [weak self, weak link] sample in
      guard let self, let link, self.link === link else { return }
      self.network = sample
      if self.board?.library.settings.video == true
        && self.bitrateAlert.update(sample, blocked: link.videoBlocked)
      {
        self.log(String(format: "Realtime slowdown · %.2f Mbps delivered", sample.mbps))
        try? self.audio.play(.whoop)
      }
      DispatchQueue.main.async { self.readout.append(sample) }
    }
    link.log = { [weak self] in self?.log($0) }
    link.authorised = { [weak self, weak link] in
      guard let self, self.link === link else { return }
      self.scanning = false
      DispatchQueue.main.async { self.paired = true }
    }
    link.expired = { [weak self, weak link] in
      guard let self, self.link === link else { return }
      self.disconnect(revoke: true, scan: true)
      DispatchQueue.main.async {
        self.paired = false
        self.prompt = "Point at QR code."
      }
    }
    link.received = { [weak self] command in
      if command["type"] as? String == "snapshot" {
        try self?.capture(command)
        return
      }
      if command["type"] as? String == "feed" {
        guard let name = command["feed"] as? String else { throw BoardError.invalid }
        if name == "blank" {
          try self?.board?.setVideo(false)
        } else {
          guard let mode = FeedMode(rawValue: name) else { throw BoardError.invalid }
          try self?.board?.setVideo(true)
          self?.feed = mode
        }
        self?.bitrateAlert = BitrateAlert()
        self?.log("feed · " + name)
        return
      }
      if ["reviewBoard", "reviewResult", "reviewPosition", "reviewWarning"].contains(command["type"] as? String ?? "") {
        let active = self?.board?.reviewEnabled
        try self?.board?.command(command)
        if active != self?.board?.reviewEnabled {
          self?.log(self?.board?.reviewEnabled == true ? "Vision server · sharing board crops" : "Vision server off")
        }
        return
      }
      try self?.board?.command(command)
      self?.publishCorner()
      self?.focus.reset()
      if self?.board?.library.settings.sound == false { self?.audio.stop() }
      self?.log("applied \(command["type"] as? String ?? "command")")
    }
    link.report = { [weak self] in self?.report() ?? [:] }
    link.expectingReview = { [weak self] in self?.board?.expectingReview == true }
    log("ARKit → detector · camera pose, luma and IMU active")
    try? self.board?.command([
      "type": "mode", "mode": ticket?.mode ?? "track",
    ])
    link.begin()
  }

  private func report() -> [String: Any] {
    guard let board, let bytes = try? JSONEncoder().encode(Library(settings: board.library.settings)),
      var state = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
    else { return [:] }
    state["mode"] = board.mode
    if board.mode == "calibrate" { state["calibration"] = board.scan.state }
    state["feed"] = board.library.settings.video ? feed.rawValue : "blank"
    state["lighting"] = lighting.status
    state["logs"] = Array(events.prefix(12))
    state["latest"] = summary
    return state
  }

  private func trace(_ text: String) {
    if outbound.count >= 256 { outbound.removeFirst(32) }
    outbound.append(clock.string(from: Date()) + "  " + text)
  }

  private func log(_ text: String) {
    trace(text)
    let stamp = clock.string(from: Date())
    events.insert("\(stamp)  \(text)", at: 0)
    events = Array(events.prefix(128))
    let items = events
    DispatchQueue.main.async { self.lines = items }
  }

  func session(_ session: ARSession, didFailWithError error: Error) {
    queue.async {
      self.log(error.localizedDescription)
      DispatchQueue.main.async {
        self.stop(revoke: false)
        self.prompt = "Camera unavailable"
      }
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
        link?.end(revoke: false)
        ResumeTicket.clear()
        connect(pair)
      }
      return
    }
    guard let board, let link, link.authenticated else { return }
    let config = board.library.settings
    guard frame.timestamp - lastFrame >= 1.0 / Double(config.fps) - 0.002 else { return }
    if config.video && lastSampleTime > 0 {
      let interval = frame.timestamp - lastSampleTime
      let missed = min(30, Int(interval * Double(config.fps) + 0.08) - 1)
      if missed > 0 && interval < 2 {
        for _ in 0..<missed { link.dropVideo("capture processing behind schedule") }
      }
    }
    lastSampleTime = frame.timestamp
    lastFrame = frame.timestamp
    count += 1
    let start = ProcessInfo.processInfo.systemUptime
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
    if case .normal = frame.camera.trackingState {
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
    prediction["intrinsics"] = [
      intrinsics.columns.0.x, intrinsics.columns.1.y, intrinsics.columns.2.x,
      intrinsics.columns.2.y,
    ]
    prediction["moving"] = moving
    prediction["bracket"] = lighting.bracketing
    prediction["settling"] = !lighting.bracketing && lighting.compensating(at: frame.timestamp)
    var meta = board.observe(buffer, at: frame.timestamp, motion: prediction)
    if board.mode == "calibrate" {
      meta["calibration"] = board.scan.state
      publishCorner()
    }
    if let error = meta["calibrationError"] as? String { log(error) }
    meta["millimetres"] = measurement.update(frame, meta: meta, anchors: config.anchors)
    let tags = meta["tags"] as? [[String: Any]] ?? []
    let shutter: Double = moving ? 160 : 0
    let hints = meta.removeValue(forKey: "hints") as? [[NSNumber]] ?? []
    meta["optics"] = focus.update(
      tags: tags, hints: hints,
      now: frame.timestamp, hold: Double(config.holdMs ?? 450) / 1000, omega: omega,
      focal: Double(frame.camera.intrinsics.columns.0.x), enabled: true, shutter: shutter)
    let detectionMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
    cost = cost * 0.88 + detectionMs * 0.12
    lighting.sample(meta, at: frame.timestamp, tracking: link.joined) {
      [weak self] message in
      self?.queue.async { [weak self] in self?.log(message) }
    }
    if let adjustment = lighting.adjust(
      meta, now: frame.timestamp,
      acquired: tags.contains { $0["held"] as? Bool != true },
      moving: moving || shutter > 0, photo: still != nil)
    {
      log(adjustment)
    }
    if let change = board.adapt(
      at: frame.timestamp, tags: tags, ms: cost, moving: moving, network: network,
      lowLight: (meta["brightness"] as? Double ?? 128) < 80)
    {
      log(change)
    }
    if let report = meta["recognition"] as? [String: Any] {
      if report["placements"] != nil || report["proposal"] != nil && report["review"] == nil {
        link.expediteReview()
      }
      let played = meta["played"] as? String
      audio.announce(report, played: played, enabled: config.sound != false, at: frame.timestamp)
      if let move = played {
        log((meta["verified"] as? Bool == true ? "vision verified " : "confirmed ") + move)
      }
      if let age = meta["sampleAgeMs"] as? Int {
        trace("occupancy · \(age) ms old · ply \(report["ply"] ?? 0) · \(report["status"] ?? "?")")
      } else if let reason = meta["paused"] as? String {
        trace("occupancy · " + reason)
      }
    }
    meta.merge(telemetry(frame, reading)) { _, new in new }
    meta["frameCount"] = count
    meta["feed"] = config.video ? feed.rawValue : "blank"
    meta["detectionMs"] = detectionMs
    meta["heat"] = ProcessInfo.processInfo.thermalState.rawValue
    let fit = meta["fit"] as? [String: Any] ?? [:]
    let source = fit["source"] as? String ?? "searching"
    let edges = fit["segments"] as? Int ?? 0
    let cells = fit["cells"] as? Int ?? 0
    let optics = meta["optics"] as? [String: Any] ?? [:]
    let target = optics["target"] as? String ?? "system"
    if target != lastOptics {
      log("focus → " + target)
      lastOptics = target
    }
    let detected = tags.filter { $0["held"] as? Bool != true }.map { tag in
      "#\(tag["id"] ?? "?")"
    }.joined(separator: " ")
    let gain = meta["gain"] as? Double ?? 1
    trace(String(format: "optics · contrast %.1f · gain %.2f×", meta["contrast"] as? Double ?? 0, gain))
    let engine = fit["model"] as? String ?? "idle"
    let inference = fit["inferenceMs"] as? Double ?? 0
    let frameID = meta["seq"] as? Int ?? 0
    trace(
      "ARKit → iPhone · seq \(frameID) · \(meta["tracking"] ?? "?") · "
        + String(
          format: "gyro %.2f rad/s · accel %.2f g · exposure %.1f ms", omega, acceleration,
          frame.camera.exposureDuration * 1000))
    trace(
      "ArUco \(config.family)×\(config.family) · \(detected.isEmpty ? "no markers" : detected) · \(source) · \(engine) \(String(format:"%.1f",inference)) ms · \(edges) edges · \(cells) cells"
    )
    if let dimensions = meta["millimetres"] as? [String: Any] {
      trace(
        "scale · \(dimensions["source"] ?? "ARKit") · ≈ \(dimensions["width"] ?? "?") × \(dimensions["height"] ?? "?") mm"
      )
    }
    if source != priorSource || frame.timestamp >= nextLog {
      let visible = Set(tags.filter { $0["held"] as? Bool != true }.compactMap { $0["id"] as? Int })
      let missing = config.anchors.filter { !visible.contains($0) }.map(String.init).joined(
        separator: ", ")
      let message =
        source == "searching"
        ? "seeking anchors · missing " + missing
        : "\(source) → \(engine) · \(edges)/144 edges · \(cells) full cells"
      if priorSource != source || !events.contains(where: { $0.hasSuffix(message) }) {
        log(message)
      }
      priorSource = source
      nextLog = frame.timestamp + 5
    }
    if !announced && fit["corrected"] as? Bool == true && meta["gridHeld"] as? Bool != true {
      announced = true
      log("board ready · four anchors and stable square corrections")
      do { try audio.play(.ready) } catch { log("media audio unavailable") }
    }
    let crop = meta.removeValue(forKey: "reviewCrop")
    summary = meta
    meta["still"] = still?.header
    guard link.canSend else {
      if config.video {
        link.dropVideo(link.joined ? "two broadcasts waiting for ack" : "connecting to Realtime")
      }
      return
    }
    let lines = Array(outbound.prefix(32))
    meta["trace"] = lines
    guard var packet = try? JSONSerialization.data(withJSONObject: meta) else {
      if config.video { link.dropVideo("invalid frame metadata") }
      return
    }
    outbound.removeFirst(lines.count)
    var hasVideo = false
    packet.append(10)
    if config.video {
      var input = CIImage(cvPixelBuffer: buffer)
      if lighting.compensating(at: frame.timestamp), let level = meta["brightness"] as? Double {
        let stops = min(6.5, 2.15 * log2(max(1, 134 / max(1, level))))
        input = input.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
      } else if let gain = meta["gain"] as? Double, gain > 1.025 {
        input = input.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: min(1.25, gain)])
      }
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
    if config.video && !hasVideo { link.dropVideo("JPEG failed or exceeded packet budget") }
    if board.reviewEnabled, let crop = crop as? String,
      packet.count + crop.utf8.count < 175000, let split = packet.firstIndex(of: 10)
    {
      meta["reviewCrop"] = crop
      if let header = try? JSONSerialization.data(withJSONObject: meta, options: [.withoutEscapingSlashes]),
        packet.count - split + header.count < 175000
      {
        packet.replaceSubrange(0..<split, with: header)
      }
    }
    link.frame(packet, video: hasVideo)
  }
}

struct FocusPlanner {
  private var previous = Set<Int>()
  private var targetID: Int?
  private var point: CGPoint?
  private var seen = -Double.infinity
  private var applied = -Double.infinity
  private var retried = [Int: Double]()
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
    let anchors = fresh.filter { $0["anchor"] as? Bool == true }
    let candidates = anchors.count >= 3 ? anchors : fresh.filter { $0["anchor"] as? Bool != true }
    let choices = candidates.isEmpty ? fresh : candidates
    let ids = Set(choices.compactMap { $0["id"] as? Int })
    let missing = hints.filter { $0.count == 3 && !ids.contains($0[2].intValue) }
    if now - applied >= 0.95,
      let target = missing.min(by: {
        (retried[$0[2].intValue] ?? -.infinity) < (retried[$1[2].intValue] ?? -.infinity)
      }), let p = location(Array(target.prefix(2)))
    {
      let missingID = target[2].intValue
      if now - (retried[missingID] ?? -.infinity) >= 1.6 {
        point = p
        targetID = missingID
        previous = ids
        applied = now
        seen = now
        retried[missingID] = now
        return (p, "retry #\(missingID)")
      }
    }
    let recent = ids.subtracting(previous)
    let id = targetID.flatMap { ids.contains($0) ? $0 : nil } ?? recent.min() ?? ids.min()
    let hint = hints.compactMap(location).min { a, b in
      let ref = point ?? CGPoint(x: 0.5, y: 0.5)
      return hypot(a.x - ref.x, a.y - ref.y) < hypot(b.x - ref.x, b.y - ref.y)
    }
    let stableHint = hint.flatMap { p in
      lastHint.map { hypot($0.x - p.x, $0.y - p.y) < 0.05 } == true ? p : nil
    }
    lastHint = hint
    if let id, let tag = choices.first(where: { $0["id"] as? Int == id }),
      let p = location(tag["focus"] as? [NSNumber]), !candidates.isEmpty || stableHint == nil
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
    omega: Double, focal: Double, enabled: Bool, shutter: Double
  ) -> [String: Any] {
    guard let camera = device else { return ["target": "system"] }
    let canAim = camera.isFocusPointOfInterestSupported && camera.isFocusModeSupported(.autoFocus)
    let action =
      enabled && canAim && !camera.isAdjustingFocus
      ? planner.next(tags: tags, hints: hints, now: now, hold: hold) : nil
    let speed = enabled ? max(shutter, min(240.0, max(30.0, omega * focal / 1.5))) : 30.0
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
