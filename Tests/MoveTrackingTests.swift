import XCTest

@testable import ArucoChess

final class MoveTrackingTests: XCTestCase {
  private struct Camera {
    var game: Game
    var p: [Double]
    var shades = Array(repeating: 0.5, count: 64)
    var patterns = Array(repeating: Data(), count: 64)
    var now = 0.0
    var reviewer = false

    init(_ moves: [String] = []) throws {
      game = try Game(moves: moves)
      p = game.position.squares.map { $0.isEmpty ? 0.01 : 0.99 }
    }

    mutating func read(after delay: Double = 0.08) -> String? {
      now += delay
      return game.read(p, shades: shades, at: now, patterns: patterns, reviewer: reviewer)
    }

    mutating func prime() {
      XCTAssertNil(read())
      XCTAssertNil(read())
    }

    mutating func confirm(_ move: String) throws {
      XCTAssertNil(read())
      XCTAssertNil(read())
      let detected = try XCTUnwrap(read())
      XCTAssertEqual(detected, move)
      try game.play(detected)
    }
  }

  func testPartialGridCanTrackButCannotTeachReferences() throws {
    var camera = try Camera(["g1f3", "g8f6"])
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    func partial() -> String? {
      camera.now += 0.1
      return camera.game.read(
        camera.p, shades: camera.shades, at: camera.now, patterns: camera.patterns, canLearn: false)
    }
    for _ in 0..<6 { XCTAssertNil(partial()) }
    XCTAssertEqual(camera.game.report["status"] as? String, "Checking position")
    XCTAssertNil(camera.read())
    camera.patterns = Array(repeating: Data(repeating: 150, count: 36), count: 64)
    XCTAssertNil(camera.read())
    XCTAssertEqual(camera.game.report["status"] as? String, "Checking position")
    XCTAssertNil(camera.read())
    camera.p[52] = 0.02
    camera.p[36] = 0.98
    for i in [52, 36] { camera.patterns[i] = Data(repeating: 70, count: 36) }
    XCTAssertNil(partial())
    XCTAssertNil(partial())
    XCTAssertEqual(partial(), "e2e4")
  }

  func testLocalEvidenceDuringOcclusionAndImmediateReply() throws {
    var camera = try Camera()
    for i in 0..<24 where i != 12 { camera.p[i] = 0.5 }
    camera.prime()
    camera.p[52] = 0.01
    camera.p[36] = 0.99
    for i in 0..<8 { camera.p[i] = 0.01 }
    for i in 24..<28 { camera.shades[i] = 0.9 }
    XCTAssertNil(camera.read())
    for i in 24..<28 { camera.shades[i] = 0.1 }
    XCTAssertNil(camera.read())
    camera.p[12] = 0.01
    camera.p[28] = 0.99
    XCTAssertEqual(camera.read(), "e2e4")
    try camera.game.play("e2e4")
    try camera.confirm("e7e5")
    XCTAssertEqual(camera.game.moves, ["e2e4", "e7e5"])
  }

  func testFlickeringPredictionsAndHandOverSeveralSquares() throws {
    var camera = try Camera(["e2e4"])
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[8] = 0.02
    camera.p[24] = 0.97
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    for i in [8, 24, 25, 32] { camera.patterns[i] = Data(repeating: 175, count: 36) }
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    for i in [25, 32] { camera.patterns[i] = Data(repeating: 100, count: 36) }
    try camera.confirm("a7a5")
  }

  func testKnightLeavesSquareThatModelStillCallsOccupied() throws {
    var camera = try Camera(["e2e4", "e7e5"])
    camera.patterns = Array(repeating: Data(repeating: 90, count: 36), count: 64)
    camera.patterns[62] = Data(repeating: 220, count: 36)
    camera.prime()
    camera.p[45] = 0.97
    camera.patterns[45] = Data(repeating: 220, count: 36)
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    camera.patterns[62] = Data(repeating: 90, count: 36)
    try camera.confirm("g1f3")
  }

  func testPawnLiftThenGlareAndTwoCaptures() throws {
    var camera = try Camera(["e2e4", "e7e5", "g1f3", "b8c6"])
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[51] = 0.03
    camera.patterns[51] = Data(repeating: 175, count: 36)
    XCTAssertNil(camera.read())
    camera.p[51] = 0.74
    camera.patterns[51] = Data(repeating: 125, count: 36)
    camera.p[35] = 0.98
    camera.patterns[35] = Data(repeating: 175, count: 36)
    camera.shades[35] = 0.79
    try camera.confirm("d2d4")
    camera.p[28] = 0.03
    camera.patterns[28] = Data(repeating: 117, count: 36)
    camera.patterns[35] = Data(repeating: 94, count: 36)
    camera.shades[35] = 0.36
    try camera.confirm("e5d4")
    camera.p[45] = 0.03
    camera.patterns[45] = Data(repeating: 145, count: 36)
    camera.patterns[35] = Data(repeating: 195, count: 36)
    camera.shades[35] = 0.77
    try camera.confirm("f3d4")
  }

  func testLiftExpiresOrCancelsWhenPieceReturns() throws {
    for returned in [true, false] {
      var camera = try Camera()
      camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
      camera.prime()
      camera.p[51] = 0.03
      camera.patterns[51] = Data(repeating: 175, count: 36)
      XCTAssertNil(camera.read())
      camera.p[51] = 0.95
      if returned {
        camera.patterns[51] = Data(repeating: 100, count: 36)
        XCTAssertNil(camera.read())
      } else {
        camera.now += 3
      }
      camera.patterns[51] = Data(repeating: 125, count: 36)
      camera.p[35] = 0.98
      camera.patterns[35] = Data(repeating: 175, count: 36)
      for _ in 0..<4 { XCTAssertNil(camera.read()) }
    }
  }

  func testOneUncertainSampleAndBriefLossOfLock() throws {
    var camera = try Camera()
    camera.prime()
    camera.p[52] = 0.01
    camera.p[36] = 0.99
    XCTAssertNil(camera.read())
    camera.game.unavailable("Hold steady", at: camera.now + 0.02)
    camera.p[36] = 0.5
    XCTAssertNil(camera.read())
    camera.p[36] = 0.99
    XCTAssertNil(camera.read())
    XCTAssertEqual(camera.read(), "e2e4")
  }

  func testContradictionAndLongGapInvalidateVotes() throws {
    var camera = try Camera()
    camera.prime()
    camera.p[52] = 0.01
    camera.p[36] = 0.99
    camera.prime()
    camera.p[36] = 0.01
    XCTAssertNil(camera.read())
    camera.p[36] = 0.99
    camera.prime()
    XCTAssertNil(camera.read(after: 1.1))
    XCTAssertNil(camera.read(after: 0))
    XCTAssertNil(camera.read())
    XCTAssertEqual(camera.read(), "e2e4")
  }

  func testNoGuessFromLiftUnseenTargetOrCompetingMoves() throws {
    var camera = try Camera()
    camera.p[36] = 0.5
    camera.prime()
    camera.p[52] = 0.01
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    camera.p[36] = 0.99
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    camera.p[36] = 0.01
    camera.prime()
    camera.p[36] = 0.99
    camera.p[51] = 0.01
    camera.p[35] = 0.99
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    camera.p[51] = 0.99
    camera.p[35] = 0.01
    try camera.confirm("e2e4")
  }

  func testCastlingRequiresBothPieces() throws {
    var camera = try Camera(["e2e4", "e7e5", "g1f3", "g8f6", "f1e2", "f8e7"])
    camera.prime()
    camera.p[60] = 0.01
    camera.p[62] = 0.99
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    camera.p[63] = 0.01
    camera.p[61] = 0.99
    try camera.confirm("e1g1")
  }

  func testEnPassantRequiresRemoval() throws {
    var camera = try Camera(["e2e4", "a7a5", "e4e5", "f7f5"])
    camera.prime()
    camera.p[28] = 0.01
    camera.p[21] = 0.99
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    camera.p[29] = 0.01
    try camera.confirm("e5f6")
  }

  func testCaptureNeedsLocalToneChangeBeyondExposureShift() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.prime()
    camera.p[36] = 0.01
    camera.shades = Array(repeating: 0.7, count: 64)
    for _ in 0..<4 { XCTAssertNil(camera.read()) }
    camera.shades[27] = 0.95
    try camera.confirm("e4d5")
  }

  func testStartResetAndRepetition() throws {
    var camera = try Camera(["e2e4", "e7e5"])
    camera.p = Position().squares.map { $0.isEmpty ? 0.01 : 0.99 }
    for _ in 0..<8 { _ = camera.read(after: 0.25) }
    XCTAssertFalse(camera.game.resetDetected)
    for _ in 0..<6 { _ = camera.read(after: 0.25) }
    XCTAssertTrue(camera.game.resetDetected)
    camera.p[36] = 0.99
    _ = camera.read()
    XCTAssertFalse(camera.game.resetDetected)

    let cycle = ["g1f3", "g8f6", "f3g1", "f6g8"]
    var repeated = try Camera(cycle)
    for _ in 0..<18 { _ = repeated.read(after: 0.2) }
    XCTAssertFalse(repeated.game.resetDetected)
    let draw = try Game(moves: Array(repeating: cycle, count: 4).flatMap { $0 })
    XCTAssertEqual(draw.outcome, "Draw · fivefold repetition")
  }

  func testResetWithFlatReflectionOnFormerPawnSquare() throws {
    var camera = try Camera(["e2e4", "a7a5"])
    camera.p = Position().squares.map { $0.isEmpty ? 0.01 : 0.99 }
    camera.p[24] = 0.95
    camera.patterns[24] = Data(repeating: 100, count: 36)
    camera.p[8] = 0.08
    for _ in 0..<18 { _ = camera.read(after: 0.2) }
    XCTAssertFalse(camera.game.resetDetected)
    camera.patterns[8] = Data(Array(repeating: UInt8(90), count: 18) + Array(repeating: UInt8(128), count: 18))
    for _ in 0..<18 { _ = camera.read(after: 0.2) }
    XCTAssertTrue(camera.game.resetDetected)
    camera.patterns[24] = camera.patterns[8]
    _ = camera.read()
    XCTAssertFalse(camera.game.resetDetected)
  }

  func testMateAndReturnToStart() throws {
    var camera = try Camera(["f2f3", "e7e5", "g2g4", "d8h4"])
    XCTAssertEqual(camera.game.outcome, "Checkmate · Black wins")
    XCTAssertThrowsError(try camera.game.play("a2a3"))
    camera.p = Position().squares.map { $0.isEmpty ? 0.01 : 0.99 }
    for _ in 0..<16 { XCTAssertNil(camera.read(after: 0.2)) }
    XCTAssertTrue(camera.game.resetDetected)
  }

  func testIllegalAndWrongTurnClearOnRestoration() throws {
    for (from, to, warning) in [(52, 28, "Illegal move"), (12, 28, "Wrong turn")] {
      var camera = try Camera()
      camera.prime()
      camera.p[from] = 0.01
      camera.p[to] = 0.99
      for _ in 0..<3 { XCTAssertNil(camera.read()) }
      XCTAssertNil(camera.game.report["illegal"])
      for _ in 0..<8 { XCTAssertNil(camera.read()) }
      XCTAssertNil(camera.game.report["illegal"])
      XCTAssertNil(camera.game.report["placements"])
      camera.reviewer = true
      for _ in 0..<10 { XCTAssertNil(camera.read()) }
      let request = try XCTUnwrap((camera.game.report["placements"] as? [[String: String]])?.first)
      XCTAssertNil(camera.game.report["illegal"])
      XCTAssertFalse((camera.game.report["status"] as? String ?? "").contains(warning))
      let now = camera.now
      let seq = Int(now * 1000)
      let frames = [seq - 400, seq - 200, seq]
      XCTAssertThrowsError(try camera.game.confirmPlacement(request, frames: [seq, seq, seq], at: now))
      XCTAssertThrowsError(try camera.game.confirmPlacement(request, frames: frames, at: now + 1))
      try camera.game.confirmPlacement(request, frames: frames, at: now)
      XCTAssertThrowsError(try camera.game.confirmPlacement(request, frames: frames, at: now))
      XCTAssertEqual((camera.game.report["illegal"] as? String)?.hasPrefix(warning), true)
      XCTAssertNil(camera.game.report["placements"])
      camera.p[from] = 0.99
      camera.p[to] = 0.01
      XCTAssertNil(camera.read())
      XCTAssertNil(camera.game.report["illegal"])
      XCTAssertTrue(camera.game.moves.isEmpty)
      camera.p[from] = 0.01
      camera.p[to] = 0.99
      for _ in 0..<10 { XCTAssertNil(camera.read()) }
      let later = camera.now
      let newSeq = Int(later * 1000)
      XCTAssertThrowsError(try camera.game.confirmPlacement(
        request, frames: [newSeq - 400, newSeq - 200, newSeq], at: later))
      XCTAssertNil(camera.game.report["illegal"])
    }
  }

  func testFastReviewerCanFinishBeforeStabilityWithoutAnotherRoundTrip() throws {
    for restore in [true, false] {
      var camera = try Camera()
      camera.reviewer = true
      camera.prime()
      camera.p[12] = 0.02
      camera.p[28] = 0.98
      for _ in 0..<3 { XCTAssertNil(camera.read(after: 0.1)) }
      let request = try XCTUnwrap((camera.game.report["placements"] as? [[String: String]])?.first)
      let now = camera.now
      let seq = Int(now * 1000)
      let frames = [seq - 180, seq - 80, seq]
      try camera.game.confirmPlacement(request, frames: frames, at: now)
      XCTAssertNil(camera.game.report["illegal"])
      XCTAssertNil(camera.game.report["placements"])
      if restore {
        camera.p[12] = 0.98
        camera.p[28] = 0.02
      }
      for _ in 0..<3 {
        XCTAssertNil(camera.read(after: 0.1))
        XCTAssertNil(camera.game.report["illegal"])
      }
      XCTAssertNil(camera.read(after: 0.1))
      XCTAssertEqual(camera.game.report["illegal"] as? String, restore ? nil : "Wrong turn · e7 → e5")
      XCTAssertTrue(camera.game.moves.isEmpty)
    }
  }

  func testWrongTurnCaptureRestoresBothPieces() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.reviewer = true
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[27] = 0.03
    camera.patterns[27] = Data(repeating: 125, count: 36)
    camera.patterns[36] = Data(repeating: 45, count: 36)
    for _ in 0..<5 { XCTAssertNil(camera.read(after: 0.15)) }
    XCTAssertNil(camera.game.report["placements"])
    camera.shades[36] = 0.3
    for _ in 0..<6 { XCTAssertNil(camera.read(after: 0.15)) }
    let request = try XCTUnwrap((camera.game.report["placements"] as? [[String: String]])?.first)
    XCTAssertEqual(request["move"], "d5e4")
    let now = camera.now
    let seq = Int(now * 1000)
    try camera.game.confirmPlacement(request, frames: [seq - 400, seq - 200, seq], at: now)
    var speech = BoardSpeech()
    XCTAssertEqual(speech.update(camera.game.report, enabled: true, at: now),
      "Wrong turn. Return the pawn to dee five. Restore the captured pawn on ee four. White to move.")
    camera.p[27] = 0.97
    camera.patterns[27] = Data(repeating: 100, count: 36)
    camera.patterns[36] = camera.patterns[27]
    camera.shades[36] = 0.5
    XCTAssertNil(camera.read())
    XCTAssertNil(camera.game.report["illegal"])
    XCTAssertEqual(camera.game.moves, ["e2e4", "d7d5"])
  }

  func testPartialGridRejectsWidespreadChanges() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    for i in [0, 1, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 60] {
      camera.p[i] = 0.03
      camera.patterns[i] = Data(repeating: 150, count: 36)
    }
    camera.p[52] = 0.97
    camera.patterns[52] = Data(repeating: 114, count: 36)
    for t in 1...8 {
      XCTAssertNil(camera.game.read(camera.p, shades: camera.shades, at: Double(t),
        patterns: camera.patterns, reviewer: true, canLearn: false))
    }
    XCTAssertEqual(camera.game.report["status"] as? String, "Checking board alignment")
  }

  func testIsolatedGlareDoesNotRequestCorrectionOrMaskAnotherPlacement() throws {
    var camera = try Camera(["c2c3", "a7a5"])
    camera.reviewer = true
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[42] = 0.03
    camera.patterns[42] = Data(repeating: 125, count: 36)
    for _ in 0..<14 { XCTAssertNil(camera.read(after: 0.16)) }
    XCTAssertNil(camera.game.report["resolve"])
    XCTAssertNil(camera.game.report["placements"])
    camera.p[55] = 0.03
    camera.p[37] = 0.97
    for i in [55, 37] { camera.patterns[i] = Data(repeating: 170, count: 36) }
    for _ in 0..<6 { XCTAssertNil(camera.read(after: 0.16)) }
    let candidates = try XCTUnwrap(camera.game.report["placements"] as? [[String: String]])
    let request = try XCTUnwrap(candidates.first(where: { $0["move"] == "h2f4" }))
    camera.p[8] = 0.94
    camera.patterns[8] = Data(repeating: 150, count: 36)
    XCTAssertNil(camera.read())
    let later = try XCTUnwrap(camera.game.report["placements"] as? [[String: String]])
    XCTAssertTrue(later.contains(request))
    XCTAssertNil(camera.game.report["illegal"])
  }

  func testDisplacedPawnCannotBeRecordedFromAnotherSquare() throws {
    var camera = try Camera()
    camera.reviewer = true
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[55] = 0.02
    camera.p[37] = 0.96
    camera.p[53] = 0.11
    camera.patterns[55] = Data(repeating: 145, count: 36)
    camera.patterns[37] = Data(repeating: 166, count: 36)
    camera.patterns[53] = Data(repeating: 106, count: 36)
    for _ in 0..<6 { XCTAssertNil(camera.read(after: 0.16)) }
    let request = try XCTUnwrap((camera.game.report["placements"] as? [[String: String]])?.first)
    let now = camera.now
    let seq = Int(now * 1000)
    try camera.game.confirmPlacement(request, frames: [seq - 400, seq - 200, seq], at: now)
    camera.patterns[53] = Data(repeating: 121, count: 36)
    for _ in 0..<10 { XCTAssertNil(camera.read(after: 0.16)) }
    XCTAssertEqual(camera.game.report["illegal"] as? String, "Illegal move · h2 → f4")
    var speech = BoardSpeech()
    XCTAssertEqual(speech.update(camera.game.report, enabled: true, at: camera.now),
      "Illegal move. Return the pawn to aitch two. White to move.")
    camera.p[55] = 0.98
    camera.p[37] = 0.02
    camera.p[53] = 0.98
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    XCTAssertNil(camera.read())
    XCTAssertNil(camera.game.report["illegal"])
    camera.p[52] = 0.01
    camera.p[36] = 0.98
    for i in [52, 36] { camera.patterns[i] = Data(repeating: 145, count: 36) }
    try camera.confirm("e2e4")
  }

  func testWarningSpeechFiresOnceAndRespectsMute() {
    var speech = BoardSpeech()
    let report = ["illegal": "Wrong turn · e7 → e5", "turn": "w", "returnTo": "e7", "returnPiece": "bP"]
    let prompt = "Wrong turn. Return the pawn to ee seven. White to move."
    XCTAssertNil(speech.update(["status": "Checking position"], enabled: true, at: 0))
    XCTAssertEqual(speech.update(report, enabled: true, at: 1), prompt)
    XCTAssertNil(speech.update(report, enabled: true, at: 4))
    XCTAssertNil(speech.update([:], enabled: true, at: 4.1))
    XCTAssertNil(speech.update(report, enabled: true, at: 4.3))
    XCTAssertNil(speech.update([:], enabled: true, at: 6))
    XCTAssertEqual(speech.update(report, enabled: true, at: 7), prompt)
    let illegal = ["illegal": "Illegal move · f6 → f5", "turn": "b", "returnTo": "f6", "returnPiece": "bN"]
    XCTAssertNil(speech.update(illegal, enabled: false, at: 8))
    XCTAssertNil(speech.update([:], played: "e2e4", enabled: false, at: 9))
    XCTAssertEqual(speech.update([:], played: "e2e4", enabled: true, at: 10), "ee two to ee four.")
    XCTAssertEqual(speech.update(illegal, enabled: true, at: 11),
      "Illegal move. Return the knight to eff six. Black to move.")
    XCTAssertEqual(speech.update([:], played: "e4d5 d8d5", enabled: true, at: 12),
      "ee four to dee five. dee eight to dee five.")
    XCTAssertEqual(speech.update([:], played: "a7a8q", enabled: true, at: 13),
      "ay seven to ay eight, promoting to queen.")
  }

  func testGlareDoesNotSuppressUnrelatedStartEvidence() throws {
    for index in [16, 52] {
      var camera = try Camera()
      camera.p[index] = 0.5
      for frame in 1...12 {
        _ = camera.game.read(camera.p, shades: camera.shades, at: Double(frame) * 0.1, obscured: [index])
      }
      XCTAssertEqual(camera.game.report["start"] as? Bool, index == 16)
    }
  }

  func testBorderlineCaptureSurvivesFlickerAndReviewerTimeout() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.reviewer = true
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[36] = 0.02
    camera.p[27] = 0.03
    camera.patterns[36] = Data(repeating: 120, count: 36)
    camera.patterns[27] = Data(Array(repeating: UInt8(40), count: 18) + Array(repeating: UInt8(210), count: 18))
    var detected: String?
    for i in 0..<12 {
      camera.shades[27] = i.isMultiple(of: 2) ? 0.64 : 0.66
      detected = camera.read(after: 0.17)
      if detected != nil { break }
    }
    XCTAssertEqual(detected, "e4d5")
  }

  func testWeakCaptureOffersCorrectionWhileStillListening() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.reviewer = true
    camera.prime()
    camera.p[36] = 0.01
    camera.shades[27] = 0.85
    for _ in 0..<14 { XCTAssertNil(camera.read(after: 0.16)) }
    XCTAssertEqual(camera.game.report["resolve"] as? Bool, true)
    let id = try XCTUnwrap(camera.game.report["proposal"] as? String)
    XCTAssertEqual(try camera.game.review(id, move: "e4d5", at: camera.now), "e4d5")
  }

  func testLowContrastPawnAndQueenTransitions() throws {
    var camera = try Camera()
    camera.reviewer = true
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[52] = 0.02
    camera.p[36] = 0.98
    for i in [52, 36] { camera.patterns[i] = Data(repeating: 113, count: 36) }
    try camera.confirm("e2e4")
    camera.p[11] = 0.03
    camera.p[27] = 0.98
    camera.patterns[11] = Data(repeating: 143, count: 36)
    camera.patterns[27] = Data(repeating: 61, count: 36)
    camera.shades[27] = 0.28
    try camera.confirm("d7d5")
    camera.p[36] = 0.03
    camera.patterns[36] = Data(repeating: 100, count: 36)
    camera.patterns[27] = Data(Array(repeating: UInt8(101), count: 18) + Array(repeating: UInt8(147), count: 18))
    camera.shades[27] = 0.53
    for move in ["e4d5", "d8d5"] {
      var detected: String?
      for _ in 0..<12 {
        detected = camera.read(after: 0.17)
        if detected != nil { break }
      }
      XCTAssertEqual(detected, move)
      try camera.game.play(try XCTUnwrap(detected))
      camera.p[3] = 0.04
      camera.patterns[3] = Data(repeating: 108, count: 36)
      camera.patterns[27] = Data(Array(repeating: UInt8(5), count: 18) + Array(repeating: UInt8(111), count: 18))
      camera.shades[27] = 0.27
    }
  }

  func testPendingCaptureAndRecaptureAreSavedTogether() throws {
    for scenario in ["reply", "expired", "returned", "unchanged", "hidden"] {
      var camera = try Camera(["e2e4", "d7d5"])
      camera.reviewer = true
      camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
      camera.prime()
      var review: Game.CaptureReview?
      func observe() -> Game? {
        XCTAssertNil(camera.read())
        return camera.game.recapture(&review, shades: camera.shades, patterns: camera.patterns, obscured: [])
      }
      camera.p[36] = 0.02
      camera.patterns[36] = Data(repeating: 50, count: 36)
      camera.patterns[27] = Data(repeating: 156, count: 36)
      camera.shades[27] = 0.75
      for _ in 0..<4 { XCTAssertNil(observe()) }
      XCTAssertEqual(review?.move.notation, "e4d5")
      if scenario == "expired" { camera.now += 9 }
      if scenario == "returned" {
        camera.patterns[36] = Data(repeating: 100, count: 36)
        camera.p[36] = 0.99
        XCTAssertNil(observe())
        XCTAssertNil(review)
        camera.patterns[36] = Data(repeating: 50, count: 36)
        camera.p[36] = 0.02
      }
      camera.p[3] = 0.02
      camera.patterns[3] = Data(repeating: 170, count: 36)
      camera.patterns[27] = Data(repeating: scenario == "unchanged" ? 100 : 70, count: 36)
      camera.shades[27] = 0.4
      if scenario == "hidden" { camera.p[27] = 0.5 }
      XCTAssertNil(observe())
      XCTAssertNil(observe())
      let result = observe()
      XCTAssertEqual(camera.game.moves, ["e2e4", "d7d5"])
      if scenario == "reply" {
        XCTAssertEqual(result?.moves, ["e2e4", "d7d5", "e4d5", "d8d5"])
        XCTAssertNil(review)
      } else {
        XCTAssertNil(result, scenario)
      }
    }
  }

  func testReviewRequiresCurrentCandidateAndFreshEvidence() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.reviewer = true
    camera.prime()
    camera.p[36] = 0.01
    camera.shades[27] = 0.85
    for _ in 0..<3 { XCTAssertNil(camera.read()) }
    let id = try XCTUnwrap(camera.game.report["proposal"] as? String)
    XCTAssertThrowsError(try camera.game.review("old", move: "e4d5", at: camera.now))
    XCTAssertThrowsError(try camera.game.review(id, move: "e4e5", at: camera.now))
    XCTAssertThrowsError(try camera.game.review(id, move: "e4d5", at: camera.now + 1))
    XCTAssertEqual(try camera.game.review(id, move: "e4d5", at: camera.now), "e4d5")
    XCTAssertNil(try camera.game.review(id, move: nil, at: camera.now))
    XCTAssertEqual(camera.game.report["proposal"] as? String, id)
    XCTAssertThrowsError(try camera.game.review(id, move: nil, at: camera.now))
    XCTAssertEqual(try camera.game.review(id, move: "e4d5", at: camera.now), "e4d5")
  }

  func testCaptureReferenceSurvivesDelayedReview() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.reviewer = true
    camera.patterns = Array(repeating: Data(repeating: 100, count: 36), count: 64)
    camera.prime()
    camera.p[36] = 0.01
    camera.shades[27] = 0.85
    for i in [36, 27] { camera.patterns[i] = Data(repeating: 190, count: 36) }
    for _ in 0..<18 { XCTAssertNil(camera.read(after: 0.2)) }
    let id = try XCTUnwrap(camera.game.report["proposal"] as? String)
    XCTAssertEqual(try camera.game.review(id, move: "e4d5", at: camera.now), "e4d5")
  }

  func testIndependentReviewChecksVisibleEndpointsAndAge() throws {
    var camera = try Camera(["e2e4", "d7d5"])
    camera.reviewer = true
    camera.prime()
    XCTAssertThrowsError(try camera.game.verifyBoard("e4d5", at: camera.now, frame: camera.now))
    camera.p[36] = 0.01
    for _ in 0..<12 { _ = camera.read(after: 0.2) }
    XCTAssertThrowsError(try camera.game.verifyBoard("e4d5", at: camera.now, frame: 0))
    XCTAssertThrowsError(try camera.game.verifyBoard("e4e6", at: camera.now, frame: camera.now))
    try camera.game.verifyBoard("e4d5", at: camera.now, frame: camera.now)
    XCTAssertEqual(camera.game.moves.last, "e4d5")
  }
}
