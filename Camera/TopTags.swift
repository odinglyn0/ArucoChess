import Foundation
import simd

struct TopTags {
  private struct Track {
    var square: Int?
    var footprint: [Double]?
    var pending: Int?
    var origin = SIMD2<Double>.zero
    var streak = 0
    var started = 0.0
    var observed = -Double.infinity
    var confirmed = -Double.infinity
    var weakFrames = 0
    var clearSince: Double?
    var clearFrames = 0
    var lastClear = -Double.infinity

    mutating func clearEvidence(_ clear: Bool, uncertain: Bool, now: Double) -> Bool {
      if (!clear && !uncertain) || now - lastClear > 0.45 {
        clearSince = nil
        clearFrames = 0
        weakFrames = 0
      }
      guard clear || uncertain else { return false }
      if clearSince == nil { clearSince = now }
      lastClear = now
      weakFrames += 1
      clearFrames = clear ? clearFrames + 1 : 0
      let elapsed = now - (clearSince ?? now)
      return (clearFrames >= 4 && elapsed >= 0.55) || (weakFrames >= 8 && elapsed >= 1.6)
    }
  }

  private var tracks = [Int: Track]()
  private var reads = [Int: (time: Double, count: Int)]()

  var watch: [Int: [Double]] { tracks.compactMapValues { $0.footprint } }

  mutating func forget(_ id: Int) {
    tracks[id] = nil
    reads[id] = nil
  }

  private func index(_ p: SIMD2<Double>) -> Int? {
    guard p.x >= 0, p.y >= 0, p.x < 8, p.y < 8 else { return nil }
    return Int(p.y) * 8 + Int(p.x)
  }

  private func name(_ square: Int) -> String {
    String("abcdefgh".dropFirst(square % 8).prefix(1)) + String(8 - square / 8)
  }

  mutating func update(_ meta: inout [String: Any], library: Library, now: Double) {
    let config = library.settings
    let hold = max(0.65, Double(config.holdMs ?? 450) / 1000)
    let fit = meta["fit"] as? [String: Any]
    let anchors = meta["seen"] as? Int ?? 0
    let segments = fit?["segments"] as? Int ?? 0
    let located = anchors >= 3 || (anchors == 2 && segments >= 55)
    let steady = located && fit?["moving"] as? Bool != true
    let uncertain = Set(meta.removeValue(forKey: "uncertainTags") as? [Int] ?? [])
    let present = Set(meta.removeValue(forKey: "presentTags") as? [Int] ?? [])
    let clear = Set(meta.removeValue(forKey: "clearTags") as? [Int] ?? [])
    var unassigned = 0
    var duplicates = 0
    var current = Set<Int>()
    var tags = [[String: Any]]()
    var nextReads = [Int: (time: Double, count: Int)]()
    var absent = clear
    var removed = [Int]()
    var recovered = [Int]()
    for var tag in meta["tags"] as? [[String: Any]] ?? [] {
      guard tag["anchor"] as? Bool == false, let id = tag["id"] as? Int else {
        tags.append(tag)
        continue
      }
      let footprint = tag.removeValue(forKey: "footprint") as? [Double]
      absent.remove(id)
      guard tag["held"] as? Bool != true, (tag["pixels"] as? Int ?? 10) >= 10 else { continue }
      guard tag["duplicate"] as? Bool != true else {
        tracks[id]?.pending = nil
        if tracks[id]?.square != nil {
          duplicates += 1
          tags.append(tag)
        }
        continue
      }
      let prior = reads[id]
      let hits = now - (prior?.time ?? -.infinity) < 0.4 ? (prior?.count ?? 0) + 1 : 1
      nextReads[id] = (now, hits)
      guard
        library.pieces.contains(where: { $0.family == config.family && $0.id == id })
      else {
        if hits >= 3 {
          unassigned += 1
          tags.append(tag)
        }
        continue
      }
      var track = tracks[id] ?? Track()
      if now - track.observed > 0.4 { track.pending = nil }
      track.observed = now
      if steady && tag["offBoard"] as? Bool == true { absent.insert(id) }
      if located, let point = tag["boardPoint"] as? [NSNumber], point.count == 2 {
        let xy = SIMD2(point[0].doubleValue, point[1].doubleValue)
        tag["motionXY"] = [xy.x, xy.y]
        if let candidate = index(xy) {
          if track.pending != candidate || simd_distance(track.origin, xy) > 0.25 {
            track.origin = xy
            track.pending = candidate
            track.started = now
            track.streak = 0
          }
          track.streak += 1
          let stable = track.streak >= max(3, config.stableFrames) && now - track.started >= 0.12
          if stable || track.square == candidate {
            track.square = candidate
            track.confirmed = now
            track.footprint = footprint
            if tag["recovered"] as? Bool == true { recovered.append(id) }
            current.insert(id)
            tag["square"] = name(candidate)
            tag["xy"] = [xy.x, xy.y]
          }
        } else {
          track.pending = nil
        }
      } else {
        track.pending = nil
      }
      tracks[id] = track
      if hits >= 2 || track.square != nil { tags.append(tag) }
    }
    reads = nextReads
    let occupied = Set(current.compactMap { tracks[$0]?.square })
    var positions = [Int: [Int]]()
    for (id, var track) in tracks {
      guard let square = track.square else { continue }
      let replaced = occupied.contains(square) && !current.contains(id)
      if steady && present.contains(id) { track.confirmed = now }
      if replaced
        || track.clearEvidence(
          steady && absent.contains(id), uncertain: steady && uncertain.contains(id), now: now)
      {
        removed.append(id)
        tracks[id] = nil
        continue
      }
      tracks[id] = track
      positions[square, default: []].append(id)
    }
    var codes = Array(repeating: ".", count: 64)
    var ids = Array(repeating: -1, count: 64)
    var held = [Int]()
    var count = 0
    var conflicts = 0
    for (square, group) in positions {
      guard group.count == 1, let id = group.first,
        let item = library.pieces.first(where: { $0.id == id && $0.family == config.family })
      else {
        codes[square] = "?"
        conflicts += 1
        continue
      }
      codes[square] = item.piece
      ids[square] = id
      if let track = tracks[id], now - track.confirmed > hold { held.append(square) }
      count += 1
    }
    meta["tags"] = tags
    meta["recognition"] =
      [
        "squares": codes, "ids": ids, "count": count, "held": held.sorted(),
        "unassigned": unassigned, "duplicates": duplicates, "conflicts": conflicts,
        "unknown": unassigned + duplicates + conflicts,
        "recovered": recovered.sorted(), "cleared": removed.sorted(), "matched": present.sorted(),
      ] as [String: Any]
  }
}
