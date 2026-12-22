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
  private(set) var revision = UUID().uuidString
  private var baseline = [Double]()
  private var tone = [Double]()
  private var previous = [Double]()
  private var last = -Double.infinity
  private var pending = [String]()
  private var since = 0.0
  private var votes = 0
  private var status = "Show the starting position"

  init(moves: [String] = []) throws {
    for name in moves { try play(name) }
  }

  mutating func play(_ name: String) throws {
    guard let move = legal.first(where: { $0.notation == name }) else { throw BoardError.invalid }
    position = position.applying(move)
    moves.append(name)
    legal = position.legal
    revision = UUID().uuidString
    pause("Checking position")
    baseline = []
  }

  mutating func pause(_ reason: String) {
    status = reason
    votes = 0
    pending = []
    previous = []
    last = -.infinity
  }

  var report: [String: Any] {
    [
      "squares": position.squares, "turn": position.side, "ply": moves.count,
      "recent": Array(moves.suffix(8)), "legal": legal.map(\.notation), "revision": revision,
      "options": votes >= 3 && pending.count > 1 ? pending : [],
      "status": legal.isEmpty ? "No legal moves" : status,
    ]
  }

  mutating func read(_ p: [Double], shades: [Double], at now: Double) -> String? {
    guard p.count == 64, shades.count == 64, p.allSatisfy({ (0...1).contains($0) }),
      shades.allSatisfy({ $0.isFinite })
    else {
      pause("Occupancy unavailable")
      return nil
    }
    if now - last > 0.85 || now <= last { pause("Stabilising") }
    last = now
    let old = previous
    previous = shades
    guard !old.isEmpty, p.indices.filter({ abs(old[$0] - shades[$0]) > 0.10 }).count <= 2 else {
      votes = 0
      pending = []
      status = "Waiting for a clear board"
      return nil
    }
    let board = position.squares
    let wrong = p.indices.filter { board[$0].isEmpty ? p[$0] > 0.75 : p[$0] < 0.25 }
    guard wrong.count <= 5, p.filter({ $0 > 0.25 && $0 < 0.75 }).count <= 8 else {
      pause("Check board visibility")
      return nil
    }
    if baseline.isEmpty {
      guard wrong.count <= 2 else {
        pause("Check position")
        return nil
      }
      votes += 1
      if votes >= 3 {
        baseline = p
        tone = shades
        votes = 0
        status = "Tracking"
      }
      return nil
    }
    let changes = Set(p.indices.filter { abs(p[$0] - baseline[$0]) > 0.62 })
    if changes.isEmpty {
      pending = []
      votes = 0
      status = "Tracking"
      for i in p.indices where abs(shades[i] - tone[i]) < 0.08 {
        tone[i] += 0.08 * (shades[i] - tone[i])
      }
      return nil
    }
    let shift = p.indices.map { shades[$0] - tone[$0] }.sorted()[32]
    let candidates = legal.filter { move in
      guard changes.contains(move.from), p[move.from] < 0.2, p[move.to] > 0.8 else { return false }
      var expected: Set<Int> = [move.from]
      if board[move.to].isEmpty { expected.insert(move.to) }
      if let (a, b) = move.rook { expected.formUnion([a, b]) }
      if let taken = move.removed { expected.insert(taken) }
      return expected == changes
    }
    let supported = candidates.filter { move in
      guard !board[move.to].isEmpty else { return true }
      let delta = (shades[move.to] - tone[move.to] - shift) * (position.side == "w" ? 1 : -1)
      return delta > 0.15 && baseline[move.to] > 0.8
    }
    let names = supported.map(\.notation)
    guard !names.isEmpty else {
      pending = []
      votes = 0
      status = candidates.isEmpty ? "Waiting for a legal move" : "Waiting for capture evidence"
      return nil
    }
    if names != pending {
      since = now
      votes = 0
      pending = names
    }
    votes += 1
    status = names.count > 1 ? "Choose move" : "Confirming " + names[0]
    guard names.count == 1, votes >= 3, now - since >= 0.32 else { return nil }
    return names[0]
  }
}
