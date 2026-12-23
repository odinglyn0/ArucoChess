import AVFoundation

enum Cue {
  case beep, buzz, chirp, ready, whoop, ching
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

struct BoardSpeech {
  private var last: String?
  private var lastSeen = -Double.infinity
  private static let pieces: [Character: String] = [
    "P": "pawn", "N": "knight", "B": "bishop", "R": "rook", "Q": "queen", "K": "king",
  ]

  private static func square(_ name: Substring) -> String? {
    let files = ["ay", "bee", "see", "dee", "ee", "eff", "gee", "aitch"]
    let ranks = ["one", "two", "three", "four", "five", "six", "seven", "eight"]
    guard name.count == 2, let file = name.first?.asciiValue, (97...104).contains(file),
      let rank = name.last?.wholeNumberValue, (1...8).contains(rank) else { return nil }
    return files[Int(file) - 97] + " " + ranks[rank - 1]
  }

  private static func move(_ name: Substring) -> String? {
    guard (4...5).contains(name.count), let from = square(name.prefix(2)),
      let to = square(name.dropFirst(2).prefix(2)) else { return nil }
    let path = from + " to " + to
    if name.count == 5, let promotion = name.uppercased().last, let piece = pieces[promotion] {
      return path + ", promoting to " + piece + "."
    }
    return path + "."
  }

  mutating func update(_ report: [String: Any], played: String? = nil, enabled: Bool, at now: Double) -> String? {
    guard let warning = report["illegal"] as? String else {
      if now - lastSeen > 1.2 || played != nil { last = nil }
      guard enabled, let played else { return nil }
      let moves = played.split(separator: " ").compactMap(Self.move)
      return moves.isEmpty ? nil : moves.joined(separator: " ")
    }
    lastSeen = now
    let key = (report["revision"] as? String ?? "") + warning
    guard key != last, let name = report["returnTo"] as? String, let origin = Self.square(name[...]),
      let code = report["returnPiece"] as? String, let kind = code.last, let piece = Self.pieces[kind],
      let side = report["turn"] as? String else { return nil }
    last = key
    guard enabled else { return nil }
    let reason = code.hasPrefix(side) ? "Illegal move." : "Wrong turn."
    let turn = side == "w" ? "White to move." : "Black to move."
    var instruction = reason + " Return the " + piece + " to " + origin + ". "
    if let victim = report["restorePiece"] as? String, let kind = victim.last,
      let captured = Self.pieces[kind], let name = report["restoreAt"] as? String,
      let square = Self.square(name[...]) {
      instruction += "Restore the captured " + captured + " on " + square + ". "
    }
    return instruction + turn
  }
}

private final class Announcer: NSObject, AVSpeechSynthesizerDelegate {
  private let speech = AVSpeechSynthesizer()
  private var speakingWarning = false
  var event: (String) -> Void = { _ in }

  override init() {
    super.init()
    speech.delegate = self
  }

  func say(_ text: String, warning: Bool) {
    if warning || speakingWarning { speech.stopSpeaking(at: .immediate) }
    speakingWarning = warning
    let phrase = AVSpeechUtterance(string: text)
    phrase.voice = AVSpeechSynthesisVoice(language: "en-GB")
    speech.speak(phrase)
  }

  func stop() {
    speech.stopSpeaking(at: .immediate)
    speakingWarning = false
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    event("speech started · " + utterance.speechString)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    event("speech finished · " + utterance.speechString)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    event("speech cancelled · " + utterance.speechString)
  }
}

final class MediaFeedback {
  private var commentary = BoardSpeech()
  private lazy var announcer = Announcer()
  var speechEvent: (String) -> Void = { _ in }

  func announce(_ report: [String: Any], played: String?, enabled: Bool, at now: Double) {
    guard let text = commentary.update(report, played: played, enabled: enabled, at: now) else { return }
    let warning = report["illegal"] != nil
    let event = speechEvent
    event("speech queued · " + text)
    DispatchQueue.main.async {
      self.announcer.event = event
      self.announcer.say(text, warning: warning)
    }
  }

  private var drops = DropChirp()
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let status = AVAudioPlayerNode()
  private lazy var chirp = tone(.chirp)
  private lazy var ready = tone(.ready)
  private lazy var ching = tone(.ching)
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
    case .ching: duration = 0.38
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
      case .ching:
        signal = exp(-10 * t) * (0.65 * sin(phase * 2093) + 0.32 * sin(phase * 3136))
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
    let voice = cue == .ready || cue == .chirp || cue == .whoop || cue == .ching ? status : player
    let buffer: AVAudioPCMBuffer
    switch cue {
    case .beep: buffer = beep
    case .buzz: buffer = buzz
    case .ready: buffer = ready
    case .chirp: buffer = chirp
    case .ching: buffer = ching
    case .whoop: buffer = whoop
    }
    voice.volume = 1
    voice.scheduleBuffer(buffer, at: nil, options: cue == .whoop ? [] : .interrupts)
    voice.play()
  }

  func stop() {
    commentary = BoardSpeech()
    DispatchQueue.main.async { self.announcer.stop() }
    guard active else { return }
    status.stop()
    player.stop()
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    active = false
  }
}
