import Foundation
import simd

struct HeightFit {
  private struct Ray {
    let point: SIMD2<Double>
    let slope: SIMD2<Double>
    let time: Double
  }
  private var rays: [Ray] = []
  private var prior: Double?
  private var votes = 0

  mutating func add(_ point: SIMD2<Double>, _ slope: SIMD2<Double>, at now: Double) -> Double? {
    if let last = rays.last {
      let shift = simd_distance(last.slope, slope)
      if now - last.time > 1.2 || simd_distance(last.point, point) > 0.24 + 4.5 * shift {
        self = HeightFit()
      } else if now - last.time < 0.06 {
        return nil
      }
    }
    rays.removeAll { now - $0.time > 5 }
    rays.append(Ray(point: point, slope: slope, time: now))
    guard rays.count >= 6, let first = rays.first, now - first.time >= 0.4 else { return nil }
    let count = Double(rays.count)
    let p = rays.reduce(SIMD2<Double>.zero) { $0 + $1.point } / count
    let d = rays.reduce(SIMD2<Double>.zero) { $0 + $1.slope } / count
    var variance = 0.0
    var covariance = 0.0
    for ray in rays {
      variance += simd_length_squared(ray.slope - d)
      covariance += simd_dot(ray.slope - d, ray.point - p)
    }
    guard variance / count > 0.004 else { return nil }
    let height = -covariance / variance
    let foot = p + d * height
    let residual = rays.reduce(0.0) {
      $0 + simd_length_squared($1.point + $1.slope * height - foot)
    }
    guard (0.08...4.5).contains(height), residual / count < 0.004,
      (0...8).contains(foot.x), (0...8).contains(foot.y)
    else {
      votes = 0
      return nil
    }
    votes = abs((prior ?? -10) - height) < 0.08 ? votes + 1 : 1
    prior = height
    return votes >= 3 ? height : nil
  }
}

struct TopTags {
  private struct Track {
    var fit = HeightFit()
    var square: Int?
    var footprint: [Double]?
    var pending: Int?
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
    let x = p.x - floor(p.x)
    let y = p.y - floor(p.y)
    guard min(x, 1 - x, y, 1 - y) > 0.09 else { return nil }
    return Int(p.y) * 8 + Int(p.x)
  }

  private func name(_ square: Int) -> String {
    String("abcdefgh".dropFirst(square % 8).prefix(1)) + String(8 - square / 8)
  }

  private func estimatedRange(_ item: Piece, in library: Library) -> ClosedRange<Double> {
    let heights = library.pieces.filter {
      $0.family == item.family && $0.piece.last == item.piece.last
    }.compactMap(\.height).sorted()
    guard !heights.isEmpty else { return 0...4.5 }
    let mid = heights[heights.count / 2]
    let spread = max(0.18, mid * 0.25)
    return max(0, heights[0] - spread)...(heights[heights.count - 1] + spread)
  }

  mutating func update(_ meta: inout [String: Any], library: inout Library, now: Double) -> Bool {
    let config = library.settings
    let hold = max(0.65, Double(config.holdMs ?? 450) / 1000)
    let fit = meta["fit"] as? [String: Any]
    let anchors = meta["seen"] as? Int ?? 0
    let segments = fit?["segments"] as? Int ?? 0
    let reliable = anchors >= 3 && segments >= 40
    let located = anchors >= 3 || (anchors == 2 && segments >= 55)
    let steady = (anchors == 4 || reliable) && fit?["moving"] as? Bool != true
    let uncertain = Set(meta.removeValue(forKey: "uncertainTags") as? [Int] ?? [])
    let present = Set(meta.removeValue(forKey: "presentTags") as? [Int] ?? [])
    let clear = Set(meta.removeValue(forKey: "clearTags") as? [Int] ?? [])
    var changed = false
    var learning = 0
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
        let slot = library.pieces.firstIndex(where: { $0.family == config.family && $0.id == id })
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
      if located, let ray = tag["ray"] as? [NSNumber], ray.count == 4 {
        let p = SIMD2(ray[0].doubleValue, ray[1].doubleValue)
        let d = SIMD2(ray[2].doubleValue, ray[3].doubleValue)
        if library.pieces[slot].height == nil, reliable, let height = track.fit.add(p, d, at: now) {
          library.pieces[slot].height = height
          changed = true
        }
        let item = library.pieces[slot]
        var xy: SIMD2<Double>
        var candidate: Int?
        if let height = item.height {
          xy = p + d * height
          if let base = tag["base"] as? [NSNumber], base.count == 2 {
            xy = SIMD2(base[0].doubleValue, base[1].doubleValue)
          }
          candidate = index(xy)
          if reliable && (min(xy.x, xy.y) < -0.15 || max(xy.x, xy.y) > 8.15) { absent.insert(id) }
        } else {
          if hits >= 2 { learning += 1 }
          let range = estimatedRange(item, in: library)
          xy = p + d * ((range.lowerBound + range.upperBound) / 2)
          let low = index(p + d * range.lowerBound)
          candidate = low == index(p + d * range.upperBound) ? low : nil
        }
        if item.height != nil, xy.x >= 0, xy.y >= 0, xy.x < 8, xy.y < 8 {
          tag["motionXY"] = [xy.x, xy.y]
        }
        if let candidate {
          if track.pending != candidate {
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
        "squares": codes, "ids": ids, "count": count, "held": held.sorted(), "learning": learning,
        "unassigned": unassigned, "duplicates": duplicates, "conflicts": conflicts,
        "unknown": unassigned + duplicates + conflicts,
        "recovered": recovered.sorted(), "cleared": removed.sorted(), "matched": present.sorted(),
      ] as [String: Any]
    return changed
  }
}
