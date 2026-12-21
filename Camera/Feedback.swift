import AVFoundation

enum Cue {
  case beep, buzz, chirp, ready
}

struct DropChirp {
  private var lastMinute: Int64?

  mutating func allow(at date: Date) -> Bool {
    let minute = Int64(floor(date.timeIntervalSince1970 / 60))
    guard lastMinute != minute else { return false }
    lastMinute = minute
    return true
  }
}

struct ReadFeedback {
  private var previous = Set<Int>()
  private var failedSince: Double?
  private var warned = false
  private var captured = false

  mutating func update(
    mode: String, snapshot: Bool, recognition: [String: Any]?, library: Library, now: Double
  ) -> Cue? {
    guard library.settings.sound != false else { return nil }
    if mode == "register" {
      if snapshot {
        guard !captured else { return nil }
        captured = true
        return .beep
      }
      return miss(now, after: 2)
    }
    guard mode == "track" else { return nil }
    guard let recognition, let ids = recognition["ids"] as? [Int] else { return nil }
    let placed = Set(ids.filter { $0 >= 0 })
    let added = !placed.isSubset(of: previous)
    previous = placed
    if added {
      failedSince = nil
      warned = false
      return .beep
    }
    if (recognition["unknown"] as? Int ?? 0) > 0 || (recognition["learning"] as? Int ?? 0) > 0 {
      return miss(now, after: 2)
    }
    failedSince = nil
    warned = false
    return nil
  }

  private mutating func miss(_ now: Double, after delay: Double) -> Cue? {
    if failedSince == nil { failedSince = now }
    guard !warned, let start = failedSince, now - start >= delay else { return nil }
    warned = true
    return .buzz
  }
}

final class MediaFeedback {
  private var drops = DropChirp()
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let status = AVAudioPlayerNode()
  private lazy var chirp = tone(.chirp)
  private lazy var ready = tone(.ready)
  private var quietUntil = 0.0
  private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
  private lazy var beep = tone(.beep)
  private lazy var buzz = tone(.buzz)
  private var active = false

  init() {
    engine.attach(status)
    engine.connect(status, to: engine.mainMixerNode, format: format)
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
  }

  private func tone(_ cue: Cue) -> AVAudioPCMBuffer {
    let duration: Double
    switch cue {
    case .beep: duration = 0.17
    case .buzz: duration = 0.32
    case .chirp: duration = 0.105
    case .ready: duration = 1.16
    }
    let notes = [(0.0, 369.99), (0.135, 554.37), (0.27, 739.99), (0.45, 932.33), (0.67, 1108.73)]
    let size = AVAudioFrameCount(duration * format.sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size)!
    buffer.frameLength = size
    let samples = buffer.floatChannelData![0]
    for i in 0..<Int(size) {
      let t = Double(i) / format.sampleRate
      let phase = 2 * Double.pi * t
      let envelope = max(0, min(1, t / 0.005, (duration - t) / 0.012))
      let signal: Double
      switch cue {
      case .beep: signal = 0.98 * sin(phase * 1760)
      case .buzz: signal = 0.72 * tanh(3 * sin(phase * 195)) * (0.75 + 0.25 * sin(phase * 32))
      case .chirp: signal = 0.96 * sin(phase * (3250 - 8800 * t))
      case .ready:
        var mix = 0.0
        for (start, frequency) in notes where t >= start {
          let u = t - start
          let angle = 2 * Double.pi * frequency * (u - 0.002 * (1 - exp(-u * 44)))
          let attack = min(1, u * 280)
          let release = exp(-u * (start < 0.6 ? 14 : 6))
          let motor = sin(angle) + 0.4 * sin(2 * angle) + 0.16 * sin(3.015 * angle)
          mix += motor * attack * release * (0.92 + 0.08 * sin(u * 390))
        }
        signal = 0.9 * tanh(mix * 1.6)
      }
      samples[i] = Float(signal * envelope)
    }
    return buffer
  }

  func play(_ cue: Cue) throws {
    let now = ProcessInfo.processInfo.systemUptime
    if cue == .chirp && (now < quietUntil || !drops.allow(at: Date())) { return }
    if cue == .ready { quietUntil = now + 1.2 }
    if !engine.isRunning {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      active = true
      try engine.start()
    }
    let voice = cue == .ready || cue == .chirp ? status : player
    let buffer: AVAudioPCMBuffer
    switch cue {
    case .beep: buffer = beep
    case .buzz: buffer = buzz
    case .ready: buffer = ready
    case .chirp: buffer = chirp
    }
    voice.volume = 1
    voice.scheduleBuffer(buffer, at: nil, options: .interrupts)
    voice.play()
  }

  func stop() {
    guard active else { return }
    status.stop()
    player.stop()
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    active = false
  }
}
