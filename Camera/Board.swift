import CoreVideo
import Foundation
import SQLite3

struct Settings: Codable, Equatable {
  var family = 4
  var anchors = [90, 91, 92, 93]
  var minPixels = 9
  var refine = true
  var fps = 15
  var width = 960
  var mbps = 6.0
  var quality = 75
  var video = true
  var sound: Bool? = true
  var stableFrames = 3
  var holdMs: Int? = 450

  var valid: Bool {
    (4...6).contains(family) && anchors.count == 4 && Set(anchors).count == 4
      && anchors.allSatisfy { (0...99).contains($0) }
      && (8...200).contains(minPixels)
      && (1...30).contains(fps) && (320...1920).contains(width) && (0.5...100).contains(mbps)
      && (15...95).contains(quality) && (1...15).contains(stableFrames)
      && (0...2000).contains(holdMs ?? 450)
  }

  var detector: [String: Any] {
    [
      "family": family, "anchors": anchors,
      "minPixels": minPixels, "refine": refine,
    ]
  }
}

struct Library: Codable {
  var settings = Settings()
  var moves: [String]?
  var previousGame: [String]?
  var previousOutcome: String?
}

enum BoardError: String, Error {
  case lighting = "Lighting unavailable. Check camera access and phone temperature."
  case storage = "Could not read or write the phone database"
  case invalid = "Invalid command or configuration"
  case stale = "Capture changed. Scan the tag again"
}

final class Database {
  private var db: OpaquePointer?

  init(path: String) throws {
    guard sqlite3_open(path, &db) == SQLITE_OK,
      sqlite3_exec(
        db, "CREATE TABLE IF NOT EXISTS board(id INTEGER PRIMARY KEY, data BLOB NOT NULL)", nil,
        nil, nil) == SQLITE_OK
    else { throw BoardError.storage }
  }

  deinit { sqlite3_close(db) }

  func read() throws -> Library {
    var stmt: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        db, "SELECT id,data FROM board WHERE id IN (1,2,3) ORDER BY id DESC", -1, &stmt, nil)
        == SQLITE_OK
    else { throw BoardError.storage }
    defer { sqlite3_finalize(stmt) }
    var settings: Settings?

    while true {
      let status = sqlite3_step(stmt)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 1) else {
        throw BoardError.storage
      }
      let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1)))
      switch sqlite3_column_int(stmt, 0) {
      case 3: return try JSONDecoder().decode(Library.self, from: data)
      case 2:
        struct CameraOnly: Decodable { let settings: Settings }
        settings = try JSONDecoder().decode(CameraOnly.self, from: data).settings
      default:
        let original = try JSONDecoder().decode(Library.self, from: data)
        settings = settings ?? original.settings

      }
    }
    return Library(settings: settings ?? Settings())
  }

  func write(_ value: Library) throws {
    let data = try JSONEncoder().encode(value)
    var stmt: OpaquePointer?
    guard
      sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO board VALUES (3,?)", -1, &stmt, nil)
        == SQLITE_OK
    else { throw BoardError.storage }
    defer { sqlite3_finalize(stmt) }
    try data.withUnsafeBytes { bytes in
      guard
        sqlite3_bind_blob(
          stmt, 1, bytes.baseAddress, Int32(bytes.count),
          unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
        sqlite3_step(stmt) == SQLITE_DONE
      else { throw BoardError.storage }
    }
  }
}

struct CornerScan: Equatable {
  static let order = [0, 1, 3, 2]
  static let labels = ["Top left", "Top right", "Bottom right", "Bottom left"]
  private(set) var ids = [Int?](repeating: nil, count: 4)
  private(set) var index: Int?
  private(set) var step = UUID().uuidString
  private(set) var candidate: Int?
  private(set) var message = "Select a corner to begin"
  private var first = 0.0
  private var last = 0.0
  private var count = 0

  var complete: Bool { ids.allSatisfy { $0 != nil } }
  var state: [String: Any] {
    var values: [String: Any] = [
      "ids": ids.map { $0 as Any? ?? NSNull() }, "step": step,
      "message": message, "complete": complete,
    ]
    values["index"] = index
    values["candidate"] = candidate
    return values
  }

  mutating func select(_ slot: Int) {
    if complete { self = CornerScan() }
    ids[slot] = nil
    index = slot
    step = UUID().uuidString
    clear("Centre one corner tag")
  }

  private mutating func clear(_ reason: String) {
    candidate = nil
    count = 0
    message = reason
  }

  mutating func read(_ tags: [[String: Any]], library: Library, now: Double) -> Bool {
    guard index != nil else { return false }
    let centred = tags.filter { tag in
      guard tag["held"] as? Bool != true, let point = tag["focus"] as? [NSNumber], point.count == 2
      else { return false }
      return point.allSatisfy { abs($0.doubleValue - 0.5) <= 0.22 }
    }
    guard centred.count == 1, let tag = centred.first, tag["duplicate"] as? Bool != true,
      let id = tag["id"] as? Int, (0...99).contains(id)
    else {
      clear(centred.isEmpty ? "Centre one corner tag" : "Show just one unique tag")
      return false
    }
    guard !ids.contains(id) else {
      clear("Already scanned #\(id) · move to the next corner")
      return false
    }
    let settings = library.settings
    if candidate != id || now - last > max(0.35, 1.6 / Double(settings.fps)) {
      count = 0
      first = now
    }
    last = now
    count += 1
    candidate = id
    message = "Hold steady · #\(id)"
    return count >= max(2, settings.stableFrames) && now - first >= 0.65
  }

  mutating func accept(step: String, id: Int, now: Double, fps: Int) throws {
    guard let index, self.step == step, candidate == id, now >= last,
      now - last < max(0.4, 1.5 / Double(fps))
    else { throw BoardError.stale }
    ids[index] = id
    if let next = Self.order.first(where: { ids[$0] == nil }) {
      select(next)
    } else {
      self.index = nil
      clear("All four corners saved")
    }
  }
}

final class Board {
  private let db: Database
  private(set) var library: Library
  private(set) var mode = "track"
  private var game: Game
  private var stream = UUID().uuidString
  private var reviewUntil = -Double.infinity
  private var nextCrop = 0.0
  private var sharedFrames = [Int]()
  private var alternatives = [String]()
  private var correctionUntil = -Double.infinity
  private var lastAudit = -Double.infinity
  private var reacquiring = false
  private var burstUntil = 0.0
  private var previousChanges = Set<Int>()
  var expectingReview: Bool {
    reviewEnabled && (game.checkingPlacement || ProcessInfo.processInfo.systemUptime < burstUntil)
  }
  private var fastSearch = false
  private var serverMove: String?
  private var captureReview: Game.CaptureReview?
  var reviewEnabled: Bool {
    mode == "track" && ProcessInfo.processInfo.systemUptime < reviewUntil
  }
  private(set) var scan = CornerScan()
  var onCorner: (Int, Int) -> Void = { _, _ in }
  private var history = TagHistory()
  private var proposedFamily = 0
  private var familyVotes = 0
  private var lastTune = -Double.infinity
  private var lastDrops = 0
  private var stableIntervals = 0
  private var nextIncrease = 0.0
  private var budget = 2
  private(set) var detector = Detector()

  private func capture(step: String, id: Int, now: Double) throws {
    if scan.step != step && scan.ids.contains(id) { return }
    guard mode == "calibrate", let slot = scan.index else { throw BoardError.stale }
    var next = scan
    try next.accept(step: step, id: id, now: now, fps: library.settings.fps)
    if next.complete {
      var saved = library
      saved.settings.anchors = next.ids.compactMap { $0 }
      guard saved.settings.valid else { throw BoardError.invalid }
      try db.write(saved)
      library = saved
      resetTracking()
    }
    scan = next
    onCorner(slot, id)
  }

  func resetTracking() {
    scan = CornerScan()
    detector = Detector()
    resetCapture()
  }

  init(_ database: Database) throws {
    db = database
    library = try db.read()
    game = try Game(moves: library.moves ?? [])
    if library.settings.anchors == [96, 97, 98, 99] && library.settings.holdMs == nil {
      library.settings.anchors = [90, 91, 92, 93]
      library.settings.holdMs = 450
      try db.write(library)
    }
    guard library.settings.valid else { throw BoardError.storage }
    let old = library.settings
    library.settings = Settings()
    library.settings.anchors = old.anchors
    library.settings.family = old.family
    library.settings.video = old.video
  }

  func resetCapture() {
    fastSearch = false
    alternatives.removeAll()
    reacquiring = true
    lastAudit = -.infinity
    nextCrop = 0
    previousChanges.removeAll()
    reviewUntil = -.infinity
    sharedFrames.removeAll()
    serverMove = nil
    captureReview = nil
    stream = UUID().uuidString
    history = TagHistory()
    game.pause("Looking for board")
  }

  private func save(_ next: Game) throws {
    var copy = library
    if next.moves.isEmpty && !game.moves.isEmpty {
      copy.previousGame = game.moves
      copy.previousOutcome = game.outcome ?? "Board reset"
    }
    copy.moves = next.moves
    try db.write(copy)
    library = copy
    alternatives.removeAll()
    sharedFrames.removeAll()
    captureReview = nil
    game = next
  }

  func setVideo(_ enabled: Bool) throws {
    guard library.settings.video != enabled else { return }
    var next = library
    next.settings.video = enabled
    try db.write(next)
    library = next
  }

  func command(_ cmd: [String: Any]) throws {
    switch cmd["type"] as? String {
    case "mode":
      guard let name = cmd["mode"] as? String,
        ["track", "calibrate"].contains(name)
      else { throw BoardError.invalid }
      scan = CornerScan()
      mode = name
      resetCapture()
      return
    case "corner":
      guard mode == "calibrate", let slot = cmd["index"] as? Int, CornerScan.order.contains(slot)
      else { throw BoardError.invalid }
      scan.select(slot)
      return
    case "done":
      guard let step = cmd["step"] as? String, let id = cmd["id"] as? Int else {
        throw BoardError.invalid
      }
      try capture(step: step, id: id, now: ProcessInfo.processInfo.systemUptime)
      return
    case "reviewBoard":
      guard mode == "track", let enabled = cmd["enabled"] as? Bool
      else { throw BoardError.invalid }
      if !enabled || !reviewEnabled {
        game.clearPlacement()
        sharedFrames.removeAll()
        nextCrop = 0
      }
      if let seq = cmd["audit"] as? Int, sharedFrames.contains(seq) {
        lastAudit = Double(seq) / 1000
      }
      reviewUntil = enabled ? ProcessInfo.processInfo.systemUptime + 25 : -.infinity
    case "reviewWarning":
      guard reviewEnabled, cmd["revision"] as? String == game.revision,
        let request = cmd["placement"] as? [String: String],
        let seq = cmd["seq"] as? Int, let frames = cmd["frames"] as? [Int],
        frames.last == seq, frames.allSatisfy(sharedFrames.contains)
      else { throw BoardError.stale }
      try game.confirmPlacement(request, frames: frames, at: ProcessInfo.processInfo.systemUptime)
    case "reviewPosition":
      guard reviewEnabled, cmd["revision"] as? String == game.revision,
        let seq = cmd["seq"] as? Int, sharedFrames.contains(seq),
        let frames = cmd["frames"] as? [Int], frames.last == seq,
        Set(frames).count >= 3, frames.allSatisfy(sharedFrames.contains),
        cmd["move"] is String || cmd["start"] as? Bool == true
      else { throw BoardError.stale }
      var next = game
      let move = cmd["move"] as? String
      let now = ProcessInfo.processInfo.systemUptime
      if let move, cmd["replace"] as? Bool == true {
        guard now < correctionUntil, alternatives.contains(move) else { throw BoardError.stale }
        next = try game.replacingLast(move, at: now, frame: Double(seq) / 1000)
      } else {
        try next.verifyBoard(move, at: now, frame: Double(seq) / 1000)
      }
      if let move {
        try save(next)
        serverMove = move
        stream = UUID().uuidString
      } else {
        game = next
      }
      sharedFrames.removeAll()
    case "reviewResult":
      guard reviewEnabled, cmd["revision"] as? String == game.revision,
        let seq = cmd["seq"] as? Int, sharedFrames.contains(seq),
        ProcessInfo.processInfo.systemUptime - Double(seq) / 1000 < 1.8,
        let id = cmd["proposal"] as? String else { throw BoardError.stale }
      if let name = try game.review(
        id, move: cmd["move"] as? String, at: ProcessInfo.processInfo.systemUptime,
        conflict: cmd["conflict"] as? Bool == true) {
        var next = game
        try next.play(name)
        try save(next)
        serverMove = name
        stream = UUID().uuidString
      } else if cmd["conflict"] as? Bool == true {
        captureReview = nil
      }
    case "undo", "newGame", "move":
      guard mode == "track", cmd["revision"] as? String == game.revision else {
        throw BoardError.invalid
      }
      switch cmd["type"] as? String {
      case "undo":
        guard !game.moves.isEmpty else { throw BoardError.invalid }
        try save(Game(moves: Array(game.moves.dropLast())))
      case "newGame": try save(Game())
      default:
        guard let name = cmd["move"] as? String else { throw BoardError.invalid }
        var next = game
        try next.play(name)
        try save(next)
      }
      stream = UUID().uuidString
    default: throw BoardError.invalid
    }
  }

  func adapt(
    at now: Double, tags: [[String: Any]], ms: Double, moving: Bool, network: StreamSample?,
    lowLight: Bool
  ) -> String? {
    guard now - lastTune > 1.5 else { return nil }
    lastTune = now
    var tuned = library.settings
    let heat = ProcessInfo.processInfo.thermalState
    let hot = heat == .serious || heat == .critical
    let rtt = network?.rtt ?? 100
    let dropped = max(0, (network?.drops ?? 0) - lastDrops)
    lastDrops = network?.drops ?? 0
    let room = budget < 3 ? (ms < 35 && rtt < 80) : (ms < 19 && rtt < 32)
    let delivered = !tuned.video || (network?.fps ?? 0) >= max(1, tuned.fps - 1)
    if hot || ms > 60 || rtt > 200 || dropped >= 2 || (budget == 4 && (ms > 28 || rtt > 55)) {
      nextIncrease = now + (budget == 4 ? 45 : 10)
      budget = max(0, budget - 1)
      stableIntervals = 0
    } else if room && delivered && dropped == 0 && now >= nextIncrease {
      stableIntervals = min(10, stableIntervals + 1)
      if stableIntervals >= (budget == 3 ? 8 : 3) {
        budget = min(4, budget + 1)
        stableIntervals = 0
      }
    } else {
      stableIntervals = 0
    }
    let fresh = tags.filter { $0["held"] as? Bool != true }
    let widths = fresh.compactMap { tag -> Double? in
      guard let corners = tag["corners"] as? [[NSNumber]], corners.count == 4 else { return nil }
      return hypot(
        corners[1][0].doubleValue - corners[0][0].doubleValue,
        corners[1][1].doubleValue - corners[0][1].doubleValue)
    }
    let small = widths.min() ?? 20
    tuned.minPixels = small < 28 ? 8 : 9
    tuned.refine = !hot || small < 32
    tuned.fps = hot ? 6 : [reviewEnabled && ms < 85 && rtt < 150 ? 10 : 8, 10, 15, 15, 30][budget]
    tuned.width = [480, 640, 960, 1280, 1600][budget]
    tuned.mbps = [1.0, 2.0, 4.0, 6.0, 9.0][budget]
    tuned.quality = [50, 62, 74, 82, 90][budget]
    tuned.stableFrames = max(
      2, Int((Double(tuned.fps) * (moving || lowLight ? 0.26 : 0.17)).rounded()))
    tuned.holdMs = moving ? 250 : min(900, max(450, 4000 / tuned.fps + (lowLight ? 180 : 0)))
    guard tuned != library.settings else { return nil }
    library.settings = tuned
    return
      "auto · \(tuned.fps) fps · \(tuned.width) px · JPEG \(tuned.quality)% · \(tuned.mbps) Mbps · \(tuned.minPixels) px tags · \(tuned.holdMs ?? 0) ms hold"
  }

  func observe(
    _ buffer: CVPixelBuffer, at now: Double = ProcessInfo.processInfo.systemUptime,
    motion: [String: Any] = [:]
  )
    -> [String: Any]
  {

    let settings = library.settings
    let hold = Double(settings.holdMs ?? 450) / 1000
    var parameters = settings.detector.merging(motion) { _, new in new }
    parameters["time"] = now
    parameters["fastSearch"] = fastSearch
    let heat = ProcessInfo.processInfo.thermalState
    parameters["conservePower"] = heat == .serious || heat == .critical
    parameters["tracking"] = mode == "track"
    parameters["stream"] = stream
    if reviewEnabled {
      parameters["reviewEnabled"] = true
      if now + 0.002 >= nextCrop { parameters["reviewCrop"] = true }
    }
    var result = detector.observe(buffer, settings: parameters)
    fastSearch = mode == "track" && settings.fps <= 10 && (result["seen"] as? Int ?? 0) >= 3
    if let proposal = result.removeValue(forKey: "alternativeFamily") as? Int,
      !scan.ids.contains(where: { $0 != nil })
    {
      familyVotes = proposedFamily == proposal ? familyVotes + 1 : 1
      proposedFamily = proposal
      if familyVotes >= 3 {
        library.settings.family = proposal
        familyVotes = 0
        resetCapture()
      }
    } else {
      familyVotes = 0
    }
    let tags = result["tags"] as? [[String: Any]] ?? []
    if mode == "calibrate", scan.read(tags, library: library, now: now), let id = scan.candidate {
      do {
        try capture(step: scan.step, id: id, now: now)
      } catch {
        if let slot = scan.index { scan.select(slot) }
        result["calibrationError"] = "Could not save corner tags"
      }
    }
    if mode == "track" {
      if let serverMove {
        result["played"] = serverMove
        result["verified"] = true
        self.serverMove = nil
      }
      let samples = result.removeValue(forKey: "samples") as? [[String: Any]] ?? []
      for sample in samples where sample["stream"] as? String == stream {
        guard let probabilities = sample["occupied"] as? [Double],
          let levels = sample["tone"] as? [Double], let time = sample["time"] as? Double,
          let tiles = sample["patterns"] as? [Data]
        else { continue }
        result["sampleAgeMs"] = Int((now - time) * 1000)
        result["evidence"] = probabilities.map { Int(($0 * 100).rounded()) }
        if sample["transitional"] as? Bool == true { continue }
        let canLearn = sample["canLearn"] as? Bool == true
        let obscured = sample["obscured"] as? [Int] ?? []
        let move = game.read(
          probabilities, shades: levels, at: time, patterns: tiles, reviewer: reviewEnabled,
          obscured: obscured, canLearn: canLearn)
        result["appearance"] = game.appearance
        result["texture"] = tiles.map(Game.contrast)
        if game.resetDetected {
          do {
            try save(Game())
            stream = UUID().uuidString
            result["reset"] = true
          } catch { game.pause("Could not save new game") }
        } else if let move {
          do {
            let choices = reviewEnabled ? game.alternatives(to: move) : []
            var next = game
            try next.play(move)
            try save(next)
            alternatives = choices
            correctionUntil = now + 8
            result["played"] = move
          } catch { game.pause("Could not save move") }
        } else if let next = game.recapture(
          &captureReview, shades: levels, patterns: tiles, obscured: obscured, canLearn: canLearn
        ) {
          do {
            try save(next)
            stream = UUID().uuidString
            result["played"] = next.moves.suffix(2).joined(separator: " ")
          } catch { game.pause("Could not save move") }
        }
      }
      if let reason = result["paused"] as? String {
        game.unavailable(reason, at: now)
      } else if result["fit"] == nil {
        game.unavailable("Looking for board", at: now)
      }
      let fit = result["fit"] as? [String: Any]
      let usable = result["paused"] == nil && (result["seen"] as? Int ?? 0) >= 3
        && (fit?["segments"] as? Int ?? 0) >= 55 && (fit?["cells"] as? Int ?? 0) >= 6
      if !usable || !reviewEnabled { game.clearPlacement() }
      var report = game.report
      if !usable {
        reacquiring = true
        nextCrop = 0
        sharedFrames.removeAll()
        result.removeValue(forKey: "reviewCrop")
      } else {
        let changes = Set(game.appearance.indices.filter { game.appearance[$0] >= 10 })
        if reacquiring || result["played"] != nil || !changes.isSubset(of: previousChanges) {
          burstUntil = now + 1.6
        }
        previousChanges = changes
        let waiting = game.checkingPlacement || report["proposal"] != nil && report["review"] == nil
        let urgent = waiting || report["illegal"] != nil || game.uncertain
        if result["reviewCrop"] != nil {
          result["reviewReason"] = reacquiring ? "reacquired" : urgent ? "uncertain" : "periodic"
          sharedFrames = Array(sharedFrames.suffix(25)) + [Int(now * 1000)]
          nextCrop = nextCrop > now - 0.1 ? nextCrop + 0.1 : now + 0.1
          reacquiring = false
        }
      }
      report["reviewEnabled"] = reviewEnabled
      if reviewEnabled && now < correctionUntil && !alternatives.isEmpty {
        report["alternatives"] = alternatives
      }
      if reviewEnabled && now >= lastAudit && now - lastAudit < 25 {
        report["auditAgeMs"] = Int((now - lastAudit) * 1000)
      }
      if let previous = library.previousOutcome, game.moves.isEmpty {
        report["previous"] = previous
      }
      result["recognition"] = report
    }
    if hold > 0 { history.smooth(&result, at: now, hold: hold) }
    return result
  }
}

struct TagHistory {
  private var last = [Int: (time: Double, tag: [String: Any])]()
  private var grid: (time: Double, lines: [Any])?

  mutating func smooth(_ observation: inout [String: Any], at now: Double, hold: Double) {
    var tags = observation["tags"] as? [[String: Any]] ?? []
    let current = Set(tags.compactMap { $0["id"] as? Int })
    last = last.filter { now - $0.value.time <= hold && now >= $0.value.time }
    let lines = observation["grid"] as? [Any] ?? []
    if !lines.isEmpty {
      grid = (now, lines)
    } else if let grid, now - grid.time <= hold {
      observation["grid"] = grid.lines
      observation["gridHeld"] = true
    } else {
      grid = nil
    }
    for i in tags.indices {
      guard let id = tags[i]["id"] as? Int else { continue }
      if tags[i]["duplicate"] as? Bool == true {
        last[id] = nil
        continue
      }
      last[id] = (now, tags[i])
    }
    for (id, value) in last where !current.contains(id) {
      var tag = value.tag
      tag["held"] = true
      tag["ageMs"] = Int((now - value.time) * 1000)
      tags.append(tag)
    }
    observation["tags"] = tags
  }
}
