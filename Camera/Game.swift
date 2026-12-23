import Foundation

struct Move {
  let from: Int
  let to: Int
  var promotion = ""
  var rook: (Int, Int)?
  var removed: Int?

  static func name(_ index: Int) -> String {
    String(UnicodeScalar(97 + index % 8)!) + String(8 - index / 8)
  }

  var squares: [Int] {
    var indices = [from, to]
    if let (a, b) = rook { indices += [a, b] }
    if let removed { indices.append(removed) }
    return indices
  }

  var notation: String { Self.name(from) + Self.name(to) + promotion.lowercased() }
}

struct Position {
  static let back = ["R", "N", "B", "Q", "K", "B", "N", "R"]
  var squares =
    back.map { "b" + $0 } + Array(repeating: "bP", count: 8)
    + Array(repeating: "", count: 32) + Array(repeating: "wP", count: 8) + back.map { "w" + $0 }
  var side = "w"
  var rights: Set<Int> = [0, 7, 56, 63]
  var passing: Int?
  var enemy: String { side == "w" ? "b" : "w" }

  func applying(_ move: Move) -> Position {
    var next = self
    let man = squares[move.from]
    next.squares[move.to] = move.promotion.isEmpty ? man : side + move.promotion
    next.squares[move.from] = ""
    if let index = move.removed { next.squares[index] = "" }
    if let (from, to) = move.rook {
      next.squares[to] = squares[from]
      next.squares[from] = ""
    }
    next.rights.subtract([move.from, move.to])
    if man == side + "K" { next.rights.subtract(side == "w" ? [56, 63] : [0, 7]) }
    next.passing =
      man == side + "P" && abs(move.from - move.to) == 16
      ? (move.from + move.to) / 2 : nil
    next.side = enemy
    return next
  }

  private func reaches(_ start: Int, _ end: Int) -> Bool {
    let dx = end % 8 - start % 8
    let dy = end / 8 - start / 8
    let diagonal = abs(dx) == abs(dy)
    let straight = dx == 0 || dy == 0
    switch squares[start].last {
    case "P": return abs(dx) == 1 && dy == (squares[start] == "wP" ? -1 : 1)
    case "K": return max(abs(dx), abs(dy)) == 1
    case "N": return abs(dx * dy) == 2
    case "R": if !straight { return false }
    case "B": if !diagonal { return false }
    case "Q": if !diagonal && !straight { return false }
    default: return false
    }
    let step = dx.signum() + 8 * dy.signum()
    guard step != 0 else { return false }
    return stride(from: start + step, to: end, by: step).allSatisfy { squares[$0].isEmpty }
  }

  private func attacked(_ index: Int, by colour: String) -> Bool {
    squares.indices.contains { squares[$0].hasPrefix(colour) && reaches($0, index) }
  }

  var inCheck: Bool {
    guard let king = squares.firstIndex(of: side + "K") else { return false }
    return attacked(king, by: enemy)
  }

  var insufficient: Bool {
    let material = squares.indices.filter { !squares[$0].isEmpty && squares[$0].last != "K" }
    if material.isEmpty { return true }
    if material.count == 1 && squares[material[0]].last == "N" { return true }
    return material.allSatisfy { squares[$0].last == "B" }
      && Set(material.map { ($0 / 8 + $0 % 8) % 2 }).count == 1
  }

  var legal: [Move] {
    var moves = [Move]()
    for i in squares.indices where squares[i].hasPrefix(side) {
      let man = squares[i]
      for j in squares.indices where !squares[j].hasPrefix(side) && squares[j] != enemy + "K" {
        var move = Move(from: i, to: j)
        if man == side + "P" {
          let step = side == "w" ? -8 : 8
          if reaches(i, j) {
            if squares[j].isEmpty {
              guard j == passing && squares[j - step] == enemy + "P" else { continue }
              move.removed = j - step
            }
          } else {
            guard squares[j].isEmpty,
              j == i + step
                || (j == i + 2 * step && i / 8 == (side == "w" ? 6 : 1)
                  && squares[i + step].isEmpty)
            else { continue }
          }
        } else if man == side + "K", i == (side == "w" ? 60 : 4), abs(j - i) == 2 {
          let d = (j - i).signum()
          let rook = i + (d > 0 ? 3 : -4)
          guard rights.contains(rook), squares[rook] == side + "R",
            stride(from: i + d, to: rook, by: d).allSatisfy({ squares[$0].isEmpty }),
            !attacked(i, by: enemy), !applying(Move(from: i, to: i + d)).attacked(i + d, by: enemy)
          else { continue }
          move.rook = (rook, i + d)
        } else if !reaches(i, j) {
          continue
        }
        let next = applying(move)
        guard let king = next.squares.firstIndex(of: side + "K"), !next.attacked(king, by: enemy)
        else { continue }
        if man == side + "P", j < 8 || j >= 56 {
          for piece in ["Q", "R", "B", "N"] {
            move.promotion = piece
            moves.append(move)
          }
        } else {
          moves.append(move)
        }
      }
    }
    return moves
  }
}

struct Game {
  private(set) var position = Position()
  private(set) var moves = [String]()
  private var legal = Position().legal
  private(set) var outcome: String?
  private var quiet = 0
  private var repetitions = [String: Int]()
  private var startSince: Double?
  private var startCount = 0
  private(set) var starting = false
  private struct Placement {
    let id = UUID().uuidString
    let move: Move
    let since: Double
    var count = 0
    var verified = false
  }
  private var placements = [String: Placement]()
  private var proposal = ""
  private var reviewing = false
  private var needsReview = false
  private var reviewMessage = ""
  private var contradicted = false
  private var blockedSince: Double?
  private var localVotes = 0
  private var occupancy = [Double]()
  private var activity = [Int]()
  private var verifiedStart = -Double.infinity
  private var verifiedOccupancy = [Double]()

  var resetDetected: Bool {
    starting && !moves.isEmpty && position.squares.map(\.isEmpty) != Position().squares.map(\.isEmpty)
  }
  private var verifiedPlacement: Move? {
    placements.values.first(where: { $0.verified && $0.count >= 4 && last - $0.since >= 0.55 })?.move
  }

  private var illegal: String? {
    guard let move = verifiedPlacement else { return nil }
    let reason = position.squares[move.from].hasPrefix(position.side) ? "Illegal move" : "Wrong turn"
    return reason + " · " + Move.name(move.from) + " → " + Move.name(move.to)
  }

  var checkingPlacement: Bool {
    reviewing && pending.isEmpty && !placements.isEmpty && !placements.values.contains(where: { $0.verified })
  }
  private var key: String {
    let passing = legal.contains { $0.removed != nil } ? position.passing : nil
    return position.squares.joined(separator: ",") + position.side
      + String(describing: position.rights.sorted()) + String(describing: passing)
  }
  private(set) var revision = UUID().uuidString

  private struct Reference {
    var tone = 0.0
    var readings = 0
    var matched = false
    var pattern = Data()
    var stable = 0
    var liftedAt = -Double.infinity
    var steadyPattern = Data()
    var steadySince = 0.0

    mutating func refresh(_ current: Data, tone level: Double, at now: Double) {
      if steadyPattern.isEmpty || Game.difference(current, steadyPattern) > 0.04 {
        steadySince = now
        steadyPattern = current
      } else if now - steadySince >= 1.2 && now - liftedAt > 2.5 {
        pattern = current
        tone = level
        steadyPattern = Data()
      }
    }
    var ready: Bool { readings >= 2 }
  }

  private var references = Array(repeating: Reference(), count: 64)
  private var last = -Double.infinity
  private var pending = [Move]()
  private var lastShades = [Double]()
  private var lastPatterns = [Data]()
  private(set) var appearance = [Int]()
  private var since = 0.0
  private var votes = 0
  private var missed = false
  private var status = "Show the starting position"

  init(moves: [String] = []) throws {
    repetitions[key] = 1
    for name in moves { try play(name) }
  }

  mutating func play(_ name: String) throws {
    guard outcome == nil, let move = legal.first(where: { $0.notation == name }) else { throw BoardError.invalid }
    quiet = position.squares[move.from].last == "P" || !position.squares[move.to].isEmpty ? 0 : quiet + 1
    position = position.applying(move)
    moves.append(name)
    legal = position.legal
    let current = key
    repetitions[current, default: 0] += 1
    if legal.isEmpty {
      outcome = position.inCheck ? "Checkmate · " + (position.side == "w" ? "Black wins" : "White wins") : "Stalemate"
    } else if position.insufficient {
      outcome = "Draw · insufficient material"
    } else if quiet >= 150 {
      outcome = "Draw · 75 moves"
    } else if repetitions[current, default: 0] >= 5 {
      outcome = "Draw · fivefold repetition"
    }
    resetObservations()
    revision = UUID().uuidString
    if confirmed && pending.contains(where: { $0.notation == name }) {
      for square in move.squares {
        let matched = position.squares[square].isEmpty ? occupancy[square] < 0.2 : occupancy[square] > 0.8
        references[square] = Reference(
          tone: lastShades[square], readings: 2, matched: matched, pattern: lastPatterns[square])
      }
      for i in references.indices { references[i].liftedAt = -.infinity }
      clearCandidate()
      status = "Tracking"
    } else {
      references = Array(repeating: Reference(), count: 64)
      pause("Checking position")
    }
  }

  var uncertain: Bool {
    !pending.isEmpty || status == "Waiting for a legal move" || status == "Waiting for capture evidence"
  }

  private var confirmed: Bool { votes >= 3 && last - since >= 0.12 && !missed }

  private mutating func resetObservations() {
    blockedSince = nil
    startSince = nil
    startCount = 0
    starting = false
    verifiedStart = -.infinity
    placements.removeAll()
  }

  private mutating func clearCandidate() {
    proposal = ""
    localVotes = 0
    needsReview = false
    reviewMessage = ""
    contradicted = false
    votes = 0
    pending = []
    missed = false
  }

  mutating func pause(_ reason: String) {
    resetObservations()
    status = reason
    clearCandidate()
    last = -.infinity
    for i in references.indices { references[i].liftedAt = -.infinity }
  }

  mutating func unavailable(_ reason: String, at now: Double) {
    if now - last > 0.85 || now < last { clearCandidate(); resetObservations() }
    status = reason
  }

  var report: [String: Any] {
    let request = reviewing && needsReview && !missed && votes > 0
    let options = confirmed && (pending.count > 1 || needsReview && (reviewing || !reviewMessage.isEmpty))
    var result: [String: Any] = [
      "squares": position.squares, "turn": position.side, "ply": moves.count,
      "recent": Array(moves.suffix(8)), "legal": legal.map(\.notation), "revision": revision,
      "options": options ? pending.map(\.notation) : [],
      "status": outcome ?? illegal ?? (starting ? "Starting position detected" : status),
      "start": starting, "inCheck": position.inCheck,
    ]
    if let blockedSince, last - blockedSince >= 1.5, outcome == nil, illegal == nil {
      result["resolve"] = true
      result["status"] = "Unclear move · confirm or correct"
    }
    if let outcome { result["outcome"] = outcome }
    if let illegal, let move = verifiedPlacement {
      result["illegal"] = illegal
      result["returnTo"] = Move.name(move.from)
      result["returnPiece"] = position.squares[move.from]
      if !position.squares[move.to].isEmpty {
        result["restorePiece"] = position.squares[move.to]
        result["restoreAt"] = Move.name(move.to)
      }
    }
    if checkingPlacement {
      result["placements"] = placements.values.map { ["id": $0.id, "move": $0.move.notation] }
      if result["resolve"] == nil { result["status"] = "Checking position" }
    }
    if request {
      result["proposal"] = proposal
      result["reviewMoves"] = pending.map(\.notation)
      result["reviewReady"] = confirmed
    }
    if !reviewMessage.isEmpty { result["review"] = reviewMessage }
    return result
  }

  mutating func review(_ id: String, move: String?, at now: Double, conflict: Bool = false) throws -> String? {
    guard reviewing, needsReview, confirmed, !id.isEmpty, id == proposal, reviewMessage.isEmpty || move != nil,
      now >= last && now - last < 0.85 else { throw BoardError.stale }
    if let move {
      guard pending.contains(where: { $0.notation == move }) else { throw BoardError.invalid }
      return move
    }
    contradicted = conflict
    reviewMessage = "Vision inconclusive · choose a move"
    return nil
  }

  func alternatives(to name: String) -> [String] {
    guard let selected = legal.first(where: { $0.notation == name }), selected.squares.count == 2,
      selected.promotion.isEmpty, position.squares[selected.to].isEmpty,
      position.squares[selected.from].last != "K" else { return [] }
    return legal.filter {
      $0.from == selected.from && $0.to != selected.to && $0.squares.count == 2
        && $0.promotion.isEmpty && position.squares[$0.to].isEmpty
    }.map(\.notation)
  }

  func replacingLast(_ move: String, at now: Double, frame: Double) throws -> Game {
    guard reviewing, pending.isEmpty, outcome == nil, let old = moves.last,
      frame <= now, now - frame < 1.8, now >= last && now - last < 0.6
    else { throw BoardError.stale }
    var previous = try Game(moves: Array(moves.dropLast()))
    guard previous.alternatives(to: old).contains(move),
      let original = previous.legal.first(where: { $0.notation == old }),
      let change = previous.legal.first(where: { $0.notation == move }),
      occupancy[original.from] < 0.4, occupancy[original.to] < 0.4,
      occupancy[change.to] != 0.5, occupancy[change.to] > 0.6 || activity[change.to] >= 18
    else { throw BoardError.invalid }
    try previous.play(move)
    return previous
  }

  mutating func verifyBoard(_ move: String?, at now: Double, frame: Double) throws {
    guard reviewing, pending.isEmpty, occupancy.count == 64,
      frame <= now, now - frame < 1.8, now >= last && now - last < 0.6
    else { throw BoardError.stale }
    if let move {
      guard outcome == nil, illegal == nil, let change = legal.first(where: { $0.notation == move }),
        change.removed == nil, change.rook == nil, change.promotion.isEmpty,
        occupancy[change.from] != 0.5, occupancy[change.to] != 0.5,
        occupancy[change.from] < 0.4 || (position.side == "b" && activity[change.from] > 0
          && activity[change.from] < 32 && activity[change.to] > 50 && occupancy[change.to] > 0.55),
        occupancy[change.to] > 0.6 || activity[change.to] >= 18
      else { throw BoardError.invalid }
      try play(move)
    } else {
      guard occupancy.allSatisfy({ $0 != 0.5 }),
        occupancy.indices.filter({ ($0 < 16 || $0 >= 48) == (occupancy[$0] > 0.5) }).count >= 54
      else { throw BoardError.invalid }
      verifiedStart = frame
      verifiedOccupancy = occupancy
    }
  }

  private mutating func checkStart(_ p: [Double], at now: Double, patterns: [Data], obscured: [Int]) {
    var home = 0
    var centre = 0
    var possible = true
    for i in p.indices {
      if p[i] == 0.5 {
        if obscured.count <= 2 && obscured.contains(i) && (16..<48).contains(i)
          && position.squares[i].isEmpty { continue }
        possible = false
        break
      }
      let occupied = i < 16 || i >= 48
      let texture = activity[i]
      if occupied {
        if p[i] > 0.7 || texture >= 32 { home += 1 }
        else if position.squares[i].isEmpty { possible = false }
      } else {
        let flat = texture < 32 && !patterns[i].isEmpty
        if p[i] < 0.3 || flat { centre += 1 }
        let limit = position.squares[i].isEmpty ? 0.8 : 0.45
        if texture > 90 || !flat && p[i] > limit { possible = false }
      }
    }
    let verified = reviewing && verifiedOccupancy.count == 64 && now - verifiedStart < 3 && !p.contains(0.5)
      && p.indices.allSatisfy({ abs(p[$0] - verifiedOccupancy[$0]) < 0.7 })
    guard verified || possible && home >= 30 && centre >= 29 else {
      startSince = nil
      startCount = 0
      starting = false
      return
    }
    if startSince == nil { startSince = now }
    startCount += 1
    starting = verified || startCount >= 5 && now - (startSince ?? now) >= (moves.isEmpty ? 0.6 : 2.5)
  }

  mutating func clearPlacement() {
    placements.removeAll()
  }

  private mutating func checkPlacement(_ changed: [Int], captures: [Int], at now: Double) {
    guard reviewing, !changed.isEmpty, changed.count <= 5, captures.count <= 5 else {
      clearPlacement()
      return
    }
    let empty = changed.filter { position.squares[$0].isEmpty }
    var next = [String: Placement]()
    for from in changed where !position.squares[from].isEmpty {
      let victims = captures.filter { position.squares[$0].first != position.squares[from].first }
      for to in empty + victims {
        guard !legal.contains(where: { $0.from == from && $0.to == to }) else { continue }
        let move = Move(from: from, to: to)
        var candidate = placements[move.notation] ?? Placement(move: move, since: now)
        candidate.count += 1
        next[move.notation] = candidate
      }
    }
    placements = next
  }

  mutating func confirmPlacement(_ request: [String: String], frames: [Int], at now: Double) throws {
    guard checkingPlacement, let move = request["move"], let candidate = placements[move],
      outcome == nil, request["id"] == candidate.id,
      now >= last, now - last < 0.6,
      frames.count == 3, frames[0] < frames[1], frames[1] < frames[2],
      frames[0] >= Int(candidate.since * 1000), now - Double(frames[0]) / 1000 < 2.5,
      Double(frames[2]) / 1000 <= now, now - Double(frames[2]) / 1000 < 1.8
    else { throw BoardError.stale }
    placements[move]?.verified = true
  }

  private static func difference(_ a: Data, _ b: Data, shift: Double = 0) -> Double {
    guard !a.isEmpty, a.count == b.count else { return 0 }
    var total = 0.0
    for i in a.indices {
      total += abs((Double(a[i]) - Double(b[i])) / 255 - shift)
    }
    return total / Double(a.count)
  }

  static func contrast(_ pattern: Data) -> Int {
    let levels = pattern.sorted()
    guard levels.count == 36 else { return 0 }
    return Int(levels[32]) - Int(levels[3])
  }

  struct CaptureReview {
    let revision: String
    let move: Move
    var time: Double
    var next: Game
  }

  func recapture(
    _ review: inout CaptureReview?, shades: [Double], patterns: [Data], obscured: [Int],
    canLearn: Bool = true
  ) -> Game? {
    guard reviewing, !contradicted, !starting, outcome == nil, appearance.count == 64,
      occupancy.count == 64, last.isFinite
    else {
      review = nil
      return nil
    }
    if confirmed, pending.count == 1, let move = pending.first, !position.squares[move.to].isEmpty,
      occupancy[move.from] < 0.12, appearance[move.from] >= 2, appearance[move.to] >= 15 {
      if review?.revision != revision || review?.move.notation != move.notation {
        var next = self
        guard (try? next.play(move.notation)) != nil else { return nil }
        review = CaptureReview(revision: revision, move: move, time: last, next: next)
      }
      review?.time = last
      return nil
    }
    guard var line = review, line.revision == revision, last >= line.time, last - line.time < 8,
      occupancy[line.move.from] == 0.5 || appearance[line.move.from] >= 2
    else {
      review = nil
      return nil
    }
    let reply = line.next.read(
      occupancy, shades: shades, at: last, patterns: patterns, obscured: obscured, canLearn: canLearn)
    review = line
    guard let reply, let move = line.next.legal.first(where: { $0.notation == reply }),
      move.to == line.move.to, occupancy[line.move.from] < 0.12, occupancy[move.from] < 0.12,
      occupancy[move.to] > 0.88, appearance[move.to] >= 8, illegal == nil,
      (try? line.next.play(reply)) != nil
    else { return nil }
    review = nil
    return line.next
  }

  mutating func read(
    _ p: [Double], shades: [Double], at now: Double,
    patterns: [Data] = Array(repeating: Data(), count: 64), reviewer: Bool = false,
    obscured: [Int] = [], canLearn: Bool = true
  ) -> String? {
    guard p.count == 64, shades.count == 64, patterns.count == 64, now.isFinite,
      p.allSatisfy({ (0...1).contains($0) }), shades.allSatisfy({ $0.isFinite })
    else {
      pause("Occupancy unavailable")
      return nil
    }
    guard now > last else { return nil }
    if now - last > 0.85 {
      clearCandidate()
      resetObservations()
      for i in references.indices { references[i].steadyPattern = Data() }
    }
    last = now
    reviewing = reviewer
    occupancy = p
    activity = patterns.map(Self.contrast)
    checkStart(p, at: now, patterns: patterns, obscured: obscured)
    if outcome != nil || resetDetected { return nil }

    defer {
      if uncertain || status == "Multiple pieces moving" {
        if blockedSince == nil { blockedSince = now }
      } else {
        blockedSince = nil
      }
    }
    let board = position.squares
    let matches = p.indices.filter { board[$0].isEmpty ? p[$0] < 0.2 : p[$0] > 0.8 }
    let offsets = matches.filter { references[$0].ready }.map {
      shades[$0] - references[$0].tone
    }.sorted()
    let shift = offsets.isEmpty ? 0 : offsets[offsets.count / 2]
    let differences = p.indices.map {
      Self.difference(patterns[$0], references[$0].pattern, shift: shift)
    }
    appearance = differences.map { Int(($0 * 100).rounded()) }
    for i in p.indices where canLearn && !references[i].ready && !patterns[i].isEmpty && p[i] != 0.5 {
      if references[i].pattern.isEmpty || differences[i] > 0.04 {
        references[i].stable = 0
        references[i].readings = 0
        references[i].matched = false
      }
      references[i].stable += 1
      references[i].pattern = patterns[i]
      references[i].tone = shades[i]
      if references[i].stable >= 5 { references[i].readings = 2 }
    }
    for i in p.indices {
      guard canLearn, matches.contains(i) else {
        references[i].steadyPattern = Data()
        continue
      }
      references[i].matched = true
      if !references[i].ready {
        references[i].tone = shades[i]
        references[i].pattern = patterns[i]
        references[i].readings += 1
      } else if !patterns[i].isEmpty && differences[i] < 0.065
        && !pending.contains(where: { $0.squares.contains(i) }) {
        references[i].refresh(patterns[i], tone: shades[i], at: now)
      } else {
        references[i].steadyPattern = Data()
      }
    }

    for i in p.indices where references[i].ready && board[i].hasPrefix(position.side) {
      if p[i] < 0.2 && differences[i] > 0.08 {
        references[i].liftedAt = now
      } else if differences[i] < 0.04 {
        references[i].liftedAt = -.infinity
      }
    }
    let disturbed = p.indices.filter { i in
      guard references[i].ready else { return false }
      let flipped = board[i].isEmpty ? p[i] > 0.8 : p[i] < 0.2
      return flipped && (patterns[i].isEmpty || differences[i] > 0.065)
    }
    if !canLearn && disturbed.count > 5 && appearance.filter({ $0 >= 12 }).count > 10 {
      pause("Checking board alignment")
      return nil
    }
    let captures = reviewing && !disturbed.isEmpty ? p.indices.filter { i in
      guard !board[i].isEmpty, references[i].ready, p[i] > 0.8, differences[i] >= 0.15,
        !obscured.contains(i) else { return false }
      let delta = shades[i] - references[i].tone - shift
      return board[i].hasPrefix("w") ? delta <= -0.09 : delta >= 0.09
    } : []
    if reviewing, let move = verifiedPlacement, p[move.from] < 0.4, p[move.to] > 0.6,
      !obscured.contains(move.from), !obscured.contains(move.to),
      board[move.to].isEmpty || differences[move.to] > 0.1 {
      clearCandidate()
      status = "Tracking"
      return nil
    }
    checkPlacement(disturbed.filter { !obscured.contains($0) }, captures: captures, at: now)
    var capture = false
    var candidates = legal.filter { move in
      let involved = move.squares
      let source = differences[move.from]
      let target = differences[move.to]
      let vacated = p[move.from] < 0.2
      let filled = p[move.to] > 0.8
      let transition = vacated && filled && references[move.from].matched
        && (!board[move.to].isEmpty || references[move.to].matched)
      if source < 0.065 && placements.values.contains(where: {
        $0.move.to == move.to && differences[$0.move.from] >= 0.12
      }) { return false }
      let minimum = transition ? 0.02 : 0.055
      guard involved.allSatisfy({
        references[$0].ready && p[$0] != 0.5 && (patterns[$0].isEmpty || differences[$0] >= minimum)
      }) else { return false }
      if !vacated || !filled {
        let lifted = now - references[move.from].liftedAt < 2.5
        let arrival = lifted && p[move.to] > 0.9 && source > 0.065 && target > 0.16
        let strongChange = (vacated || filled) && source > 0.12 && target > 0.12
        if board[move.to].isEmpty {
          guard move.rook == nil, move.removed == nil else { return false }
          if p[move.to] > 0.55 {
            guard arrival || strongChange else { return false }
          } else {
            let contrast = Self.contrast(patterns[move.to])
            let previous = Self.contrast(references[move.to].pattern)
            guard vacated, target > 0.16, contrast >= 80, contrast - previous >= 45 else {
              return false
            }
          }
        } else {
          guard vacated, target > 0.16, Self.contrast(patterns[move.to]) >= 40 else {
            return false
          }
        }
      }
      for square in involved {
        let nearby = p.indices.filter { other in
          !involved.contains(other) && abs(other % 8 - square % 8) <= 1
            && abs(other / 8 - square / 8) <= 1
        }
        if nearby.filter({ differences[$0] > 0.12 }).count >= 2
          || nearby.filter({ disturbed.contains($0) }).count >= 2
        { return false }
      }
      if let (from, to) = move.rook { return p[from] < 0.2 && p[to] > 0.8 }
      if let victim = move.removed { return p[victim] < 0.2 }
      if board[move.to].isEmpty { return true }
      capture = true
      let delta = shades[move.to] - references[move.to].tone - shift
      let change = position.side == "w" ? delta : -delta
      let textured = vacated && source >= 0.05 && target >= 0.16 && activity[move.to] >= 95
      return change > 0.15 || (reviewing && textured && change >= 0.09)
    }

    for castle in legal where castle.rook != nil {
      guard let (from, to) = castle.rook,
        p[castle.from] <= 0.8 && (p[from] <= 0.8 || p[castle.to] > 0.8)
      else { continue }
      candidates.removeAll {
        $0.rook == nil && ($0.from == from || $0.from == castle.from)
          && ($0.to == to || $0.to == castle.to)
      }
    }
    guard let first = candidates.first else {
      if !pending.isEmpty && !missed && pending.allSatisfy({ move in
        move.squares.contains { (0.2...0.8).contains(p[$0]) }
          && p[move.from] <= 0.8 && p[move.to] >= 0.2
      }) {
        missed = true
        return nil
      }
      clearCandidate()
      if capture {
        status = "Waiting for capture evidence"
      } else if legal.contains(where: {
        disturbed.contains($0.from) && (disturbed.contains($0.to) || differences[$0.to] >= 0.055)
      }) {
        status = "Waiting for a legal move"
      } else {
        status = legal.contains { $0.squares.allSatisfy { references[$0].ready } }
          ? "Tracking" : "Checking position"
      }
      return nil
    }
    clearPlacement()
    guard candidates.allSatisfy({ $0.from == first.from }) else {
      clearCandidate()
      status = "Multiple pieces moving"
      return nil
    }
    let names = candidates.map(\.notation)
    if names != pending.map(\.notation)
      || candidates.contains(where: { move in
        move.squares.contains {
          abs(shades[$0] - lastShades[$0]) > 0.10
            || Self.difference(patterns[$0], lastPatterns[$0]) > 0.065
        }
      })
    {
      since = now
      votes = 0
      localVotes = 0
      pending = candidates
      proposal = UUID().uuidString
      reviewMessage = ""
      contradicted = false
      needsReview = names.count > 1 || p[first.from] >= 0.2 || p[first.to] <= 0.8
        || !board[first.to].isEmpty
        || position.side == "b" && (first.to / 8 + first.to % 8) % 2 == 1
    }
    lastPatterns = patterns
    lastShades = shades
    votes += 1
    missed = false
    status = names.count > 1 ? "Choose move" : "Confirming " + names[0]
    if reviewing && (p[first.from] >= 0.2 || p[first.to] <= 0.8) { needsReview = true }
    if confirmed && needsReview && (reviewing || !reviewMessage.isEmpty) {
      let delta = shades[first.to] - references[first.to].tone - shift
      let strongCapture = !board[first.to].isEmpty && (activity[first.to] >= 105 || p[first.to] > 0.9 && activity[first.to] >= 32)
        && differences[first.to] >= 0.17 && (position.side == "w" ? delta : -delta) >= 0.12
      let strongArrival = board[first.to].isEmpty && p[first.to] > 0.9 && differences[first.to] > 0.12
      let clear = names.count == 1 && p[first.from] < 0.12 && differences[first.from] >= 0.02
        && (strongCapture || strongArrival) && differences.filter { $0 > 0.12 }.count <= 5
      localVotes = clear ? localVotes + 1 : 0
      if now - since >= 1.5 && localVotes >= 4 && !contradicted {
        return names[0]
      }
      status = reviewMessage.isEmpty ? "Checking with vision server" : reviewMessage
      return nil
    }
    guard names.count == 1, confirmed else { return nil }
    return names[0]
  }
}
