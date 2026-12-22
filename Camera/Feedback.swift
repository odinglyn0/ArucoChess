import AVFoundation

enum Cue {
  case beep, buzz, chirp, ready, whoop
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

struct BitrateAlert {
  private var history = [StreamSample]()
  private var slowingSince: Double?
  private var lastWarning = -Double.infinity
  private var latched = false
  private var healthySince: Double?

  mutating func update(_ sample: StreamSample, blocked: Bool) -> Bool {
    let now = sample.time
    if let last = history.last, now - last.time > 1 {
      history.removeAll()
      slowingSince = nil
    }
    history.removeAll { now - $0.time > 6 }
    history.append(sample)
    let baseline = history.filter { now - $0.time >= 1.5 && $0.fps > 0 }
    guard let first = baseline.first, now - first.time >= 2.5 else {
      slowingSince = nil
      return false
    }
    let rate = baseline.reduce(0.0) { $0 + $1.mbps } / Double(baseline.count)
    let delays = baseline.compactMap(\.rtt)
    let typical = delays.reduce(0, +) / Double(max(1, delays.count))
    let slow = blocked || (sample.rtt ?? 0) > max(95, typical * 1.7)
    let dropping = rate > 0 && sample.mbps < rate * 0.60
    if slow && dropping {
      healthySince = nil
      if slowingSince == nil { slowingSince = now }
      if !latched && now - (slowingSince ?? now) >= 1 && now - lastWarning >= 30 {
        lastWarning = now
        latched = true
        return true
      }
    } else {
      slowingSince = nil
      if !slow && sample.fps > 0 {
        if healthySince == nil { healthySince = now }
        if now - (healthySince ?? now) >= 2 { latched = false }
      } else {
        healthySince = nil
      }
    }
    return false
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
    if (recognition["unknown"] as? Int ?? 0) > 0 {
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

struct Localiser {
  private var missing: Double?
  private var next = 0.0

  mutating func update(lost: Bool, now: Double) -> Bool {
    guard lost else {
      missing = nil
      next = 0
      return false
    }
    if missing == nil { missing = now; next = now + 1.25 }
    guard now >= next else { return false }
    next = now + 2.1
    return true
  }
}

@MainActor
private final class Callout {
  static let shared = Callout()
  private let speech = AVSpeechSynthesizer()
  private let voice = AVSpeechSynthesisVoice(language: "en-GB")

  func play() {
    guard !speech.isSpeaking else { return }
    speech.usesApplicationAudioSession = false
    let words = AVSpeechUtterance(string: "Localise, localise")
    words.voice = voice
    words.pitchMultiplier = 0.68
    words.rate = 0.56
    words.volume = 1
    speech.speak(words)
  }

  func stop() { speech.stopSpeaking(at: .immediate) }
}

final class MediaFeedback {
  private var drops = DropChirp()
  private var localiser = Localiser()
  private var calling = false

  func localisation(lost: Bool, now: Double) {
    if localiser.update(lost: lost, now: now) {
      calling = true
      DispatchQueue.main.async { Callout.shared.play() }
    } else if calling && !lost {
      calling = false
      DispatchQueue.main.async { Callout.shared.stop() }
    }
  }

  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let status = AVAudioPlayerNode()
  private lazy var chirp = tone(.chirp)
  private lazy var ready = tone(.ready)
  private lazy var whoop = tone(.whoop)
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
    case .whoop: duration = 0.59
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
      case .whoop:
        let u = t < 0.33 ? t : t - 0.33
        let gain = max(0, min(1, u / 0.02, (0.26 - u) / 0.055))
        let angle = 2 * Double.pi * (390 * u + 1250 * u * u)
        signal = gain * (0.74 * sin(angle) + 0.12 * sin(2 * angle))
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
    if cue == .whoop { quietUntil = max(now, quietUntil) + 0.6 }
    if !engine.isRunning {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      active = true
      try engine.start()
    }
    let voice = cue == .ready || cue == .chirp || cue == .whoop ? status : player
    let buffer: AVAudioPCMBuffer
    switch cue {
    case .beep: buffer = beep
    case .buzz: buffer = buzz
    case .ready: buffer = ready
    case .chirp: buffer = chirp
    case .whoop: buffer = whoop
    }
    voice.volume = 1
    voice.scheduleBuffer(buffer, at: nil, options: cue == .whoop ? [] : .interrupts)
    voice.play()
  }

  func stop() {
    localisation(lost: false, now: 0)
    guard active else { return }
    status.stop()
    player.stop()
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    active = false
  }
}
