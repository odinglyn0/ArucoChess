import CoreVideo
import UIKit
import XCTest

@testable import ArucoChess

final class BoardTests: XCTestCase {
  func testCornerTrackingAndStraightLines() throws {
    let database = try Database(path: ":memory:")
    let board = try Board(database)
    var buffer: CVPixelBuffer?
    XCTAssertEqual(
      CVPixelBufferCreate(nil, 800, 800, kCVPixelFormatType_OneComponent8, nil, &buffer),
      kCVReturnSuccess)
    let image = try XCTUnwrap(buffer)
    func draw(_ tags: [(Int, Int, Int)]) throws {
      CVPixelBufferLockBaseAddress(image, [])
      defer { CVPixelBufferUnlockBaseAddress(image, []) }
      let canvas = try XCTUnwrap(
        CGContext(
          data: CVPixelBufferGetBaseAddress(image), width: 800, height: 800,
          bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(image),
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
      canvas.setFillColor(gray: 1, alpha: 1)
      canvas.fill(CGRect(x: 0, y: 0, width: 800, height: 800))
      canvas.interpolationQuality = .none
      for (id, x, y) in tags {
        let bytes = try XCTUnwrap(Data(base64Encoded: board.detector.marker(id, family: 4)))
        canvas.draw(
          try XCTUnwrap(UIImage(data: bytes)?.cgImage),
          in: CGRect(x: x - 15, y: 800 - y - 15, width: 30, height: 30))
      }
    }
    XCTAssertThrowsError(try board.command(["type": "mode", "mode": "register"]))
    try draw([(90, 720, 80), (91, 80, 80), (92, 80, 720), (93, 720, 720), (3, 680, 680)])
    let result = board.observe(image)
    let tags = try XCTUnwrap(result["tags"] as? [[String: Any]])
    let grid = try XCTUnwrap(result["grid"] as? [[[NSNumber]]])
    XCTAssertEqual(grid.count, 9)
    XCTAssertTrue(grid.allSatisfy { $0.count == 9 })
    let fit = try XCTUnwrap(result["fit"] as? [String: Any])
    XCTAssertEqual((fit["confidence"] as? [Int])?.count, 144)
    XCTAssertEqual(fit["corrected"] as? Bool, false)
    XCTAssertEqual(result["seen"] as? Int, 4)
    XCTAssertEqual(tags.count, 4)
    XCTAssertFalse(tags.contains { $0["id"] as? Int == 3 })
    for index in 0..<9 {
      for line in [grid[index], grid.map({ $0[index] })] {
        let x = line[0][0].doubleValue
        let y = line[0][1].doubleValue
        let dx = line[8][0].doubleValue - x
        let dy = line[8][1].doubleValue - y
        XCTAssertGreaterThan(hypot(dx, dy), 400)
        for point in line {
          let cross = (point[0].doubleValue - x) * dy - (point[1].doubleValue - y) * dx
          XCTAssertEqual(cross / hypot(dx, dy), 0, accuracy: 0.01)
        }
      }
    }
    try draw([(90, 720, 80), (91, 80, 80), (93, 720, 720)])
    let angled = board.observe(image, at: ProcessInfo.processInfo.systemUptime + 3)
    XCTAssertEqual(angled["seen"] as? Int, 3)
    let estimate = try XCTUnwrap(angled["grid"] as? [[[NSNumber]]])
    XCTAssertEqual(estimate.count, 9)
    XCTAssertEqual(estimate[8][8][0].doubleValue, grid[8][8][0].doubleValue, accuracy: 3)
    XCTAssertEqual(estimate[8][8][1].doubleValue, grid[8][8][1].doubleValue, accuracy: 3)
  }

  func testDropChirpFollowsClockMinutes() {
    var chirp = DropChirp()
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 60)))
    XCTAssertFalse(chirp.allow(at: Date(timeIntervalSince1970: 119.99)))
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 120)))
    XCTAssertFalse(chirp.allow(at: Date(timeIntervalSince1970: 120.01)))
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 3720)))
  }

  private func readings(_ pieces: [Int: Int]) -> [[Float]] {
    (0..<64).map { i in
      var row = Array(repeating: Float(0), count: 13)
      row[pieces[i] ?? 0] = 1
      return row
    }
  }

  func testBufferHoldsThroughRotationNoiseAndLoss() {
    var reader = PieceConsensus()
    let rows = readings([52: 1, 4: 12, 57: 2, 60: 6])
    for n in 0..<4 {
      let result = reader.combine(rows, at: Double(n) * 0.32)
      XCTAssertTrue(result.codes.allSatisfy { $0 == "?" })
    }
    let initial = reader.combine(rows, at: 1.28)
    XCTAssertEqual(initial.codes[52], "wP")
    XCTAssertEqual(initial.cue, .beep)
    var rotated = rows
    for i in 0..<64 {
      let row = 7 - i % 8
      let col = i / 8
      rotated[i] = rows[row * 8 + col]
    }
    for n in 5..<18 {
      let result = reader.combine(rotated, at: Double(n) * 0.32)
      XCTAssertEqual(result.codes, initial.codes)
      XCTAssertNil(result.cue)
    }
    reader.interrupt()
    for n in 0..<6 {
      let result = reader.combine(readings([20: 1]), at: 10 + Double(n) * 0.32)
      XCTAssertEqual(result.codes, initial.codes)
      XCTAssertGreaterThan(result.held, 0)
    }
    XCTAssertEqual(reader.combine(rows, at: 20).codes, initial.codes)
  }

  func testMoveCommitsBothSquaresTogether() {
    var reader = PieceConsensus()
    let rows = readings([52: 1, 4: 12, 57: 2, 60: 6])
    for n in 0..<6 { _ = reader.combine(rows, at: Double(n) * 0.32) }
    let moved = readings([36: 1, 4: 12, 57: 2, 60: 6])
    var beeps = 0
    for n in 6..<15 {
      let result = reader.combine(moved, at: Double(n) * 0.32)
      XCTAssertEqual([result.codes[52], result.codes[36]].filter { $0 == "wP" }.count, 1)
      if n < 10 { XCTAssertEqual(result.codes[52], "wP") }
      if n == 14 { XCTAssertEqual(result.codes[36], "wP") }
      if result.cue == .beep { beeps += 1 }
    }
    XCTAssertEqual(beeps, 1)
  }

  func testFlatSquareVetoesGhostAndAlignmentUsesImageEvidence() {
    var reader = PieceConsensus()
    let rows = readings([0: 6, 8: 1, 16: 7])
    var signal = Array(repeating: Float(0), count: 192)
    signal[7 * 3] = 100
    signal[7 * 3 + 2] = 35
    signal[5 * 3 + 1] = 80
    signal[5 * 3 + 2] = 35
    for i in 0..<6 { _ = reader.combine(rows, at: Double(i) * 0.32, evidence: signal) }
    let result = reader.combine(rows, at: 2, evidence: signal)
    XCTAssertEqual(result.rotation, 1)
    XCTAssertEqual(result.codes[7], "wK")
    XCTAssertEqual(result.codes[5], "bP")
    XCTAssertEqual(result.codes[6], ".")
    XCTAssertEqual(result.codes[0], ".")
  }

  func testUnsupportedPieceExpiresToUnknown() {
    var reader = PieceConsensus()
    let rows = readings([0: 4])
    for n in 0..<6 { _ = reader.combine(rows, at: Double(n) * 0.32) }
    var disputed = rows
    disputed[0] = Array(repeating: 1.0 / 13.0, count: 13)
    XCTAssertEqual(reader.combine(disputed, at: 2).codes[0], "wR")
    for n in 7..<16 { _ = reader.combine(disputed, at: Double(n) * 0.32) }
    XCTAssertEqual(reader.combine(disputed, at: 5.2).codes[0], "?")
  }

  func testDuplicateKingsStayUncertain() {
    var reader = PieceConsensus()
    let rows = readings([0: 6, 1: 6])
    var buzzes = 0
    for n in 0..<16 {
      let result = reader.combine(rows, at: Double(n) * 0.32)
      XCTAssertEqual(result.codes[0], "?")
      XCTAssertEqual(result.codes[1], "?")
      if result.cue == .buzz { buzzes += 1 }
    }
    XCTAssertEqual(buzzes, 1)
  }

  func testTagHoldAndEviction() throws {
    var history = TagHistory()
    var observation: [String: Any] = ["tags": [["id": 2]]]
    history.smooth(&observation, at: 1, hold: 0.45)
    observation = ["tags": []]
    history.smooth(&observation, at: 1.3, hold: 0.45)
    let held = try XCTUnwrap((observation["tags"] as? [[String: Any]])?.first)
    XCTAssertEqual(held["held"] as? Bool, true)
    XCTAssertEqual(held["id"] as? Int, 2)
    observation = ["tags": []]
    history.smooth(&observation, at: 1.46, hold: 0.45)
    XCTAssertEqual((observation["tags"] as? [[String: Any]])?.count, 0)
  }

  func testMaskNeverRevealsHeldTags() {
    let source = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(
      to: CGRect(x: 0, y: 0, width: 100, height: 100))
    let tag: [String: Any] = ["corners": [[10, 10], [40, 10], [40, 30], [10, 30]]]
    let context = CIContext()
    func red(_ image: CIImage, _ x: Int, _ y: Int) -> UInt8 {
      var pixel = [UInt8](repeating: 0, count: 4)
      context.render(
        image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
        format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
      return pixel[0]
    }
    let live = FeedMode.redacted.render(source, tags: [tag])
    XCTAssertGreaterThan(red(live, 25, 80), 240)
    XCTAssertEqual(red(live, 25, 20), 0)
    XCTAssertEqual(red(FeedMode.redacted.render(source, tags: []), 25, 80), 0)
    let stale = tag.merging(["held": true]) { _, new in new }
    XCTAssertEqual(red(FeedMode.redacted.render(source, tags: [stale]), 25, 80), 0)
  }

  func testFocusRetriesLastDetection() {
    var planner = FocusPlanner()
    let tag: [String: Any] = ["id": 9, "focus": [0.2, 0.3]]
    XCTAssertEqual(planner.next(tags: [tag], hints: [], now: 1, hold: 0.45)?.1, "tag #9")
    XCTAssertNil(planner.next(tags: [], hints: [], now: 1.1, hold: 0.45))
    XCTAssertEqual(planner.next(tags: [], hints: [], now: 2, hold: 0.45)?.1, "refocus")
    XCTAssertEqual(planner.next(tags: [tag], hints: [], now: 3, hold: 0.45)?.1, "tag #9")
  }

  func testBlankFeedPersistsWithoutLosingCornerSelection() throws {
    let database = try Database(path: ":memory:")
    let board = try Board(database)
    try board.command(["type": "mode", "mode": "calibrate"])
    try board.command(["type": "corner", "index": 3])
    try board.setVideo(false)
    XCTAssertFalse(try Board(database).library.settings.video)
    XCTAssertEqual(board.scan.index, 3)
    try board.setVideo(true)
    XCTAssertTrue(try Board(database).library.settings.video)
    XCTAssertEqual(board.scan.index, 3)
  }

  func testGuidedCorners() throws {
    var scan = CornerScan()
    let library = Library()
    func tag(_ id: Int) -> [String: Any] { ["focus": [0.5, 0.5], "id": id] }
    scan.select(0)
    XCTAssertFalse(scan.read([tag(30), tag(31)], library: library, now: 0))
    XCTAssertNil(scan.candidate)
    XCTAssertFalse(
      scan.read([["focus": [0.5, 0.5], "id": 30, "held": true]], library: library, now: 0.1))
    XCTAssertNil(scan.candidate)
    let first = scan.step
    for (i, id) in [30, 31, 33, 32].enumerated() {
      let start = Double(i) * 2 + 1
      XCTAssertEqual(scan.index, [0, 1, 3, 2][i])
      XCTAssertFalse(scan.read([tag(id)], library: library, now: start))
      XCTAssertFalse(scan.read([tag(id)], library: library, now: start + 0.25))
      XCTAssertFalse(scan.read([tag(id)], library: library, now: start + 0.5))
      XCTAssertTrue(scan.read([tag(id)], library: library, now: start + 0.75))
      if i > 0 {
        XCTAssertThrowsError(try scan.accept(step: first, id: id, now: start + 0.75, fps: 15))
      }
      let step = scan.step
      try scan.accept(step: step, id: id, now: start + 0.75, fps: 15)
      XCTAssertFalse(scan.read([tag(id)], library: library, now: start + 0.8))
      XCTAssertNil(scan.candidate)
    }
    XCTAssertTrue(scan.complete)
    XCTAssertNil(scan.index)
    XCTAssertEqual(scan.ids.compactMap { $0 }, [30, 31, 32, 33])
  }

  func testServerAcknowledgements() throws {
    var meter = StreamMeter()
    meter.acknowledge(sent: 1, at: 1.05, videoBytes: 125000)
    meter.acknowledge(sent: 1.1, at: 1.2, videoBytes: 0)
    meter.drop()
    let point = meter.sample(at: 1.5)
    XCTAssertEqual(try XCTUnwrap(point.rtt), 75, accuracy: 0.001)
    XCTAssertEqual(point.fps, 1)
    XCTAssertEqual(point.mbps, 1)
    let silent = meter.sample(at: 2.5)
    XCTAssertNil(silent.rtt)
    XCTAssertEqual(silent.fps, 0)
    XCTAssertEqual(silent.drops, 1)
  }

  func testAutomaticCameraControls() throws {
    let board = try Board(Database(path: ":memory:"))
    XCTAssertThrowsError(try board.command(["type": "configure", "settings": [:]]))
    XCTAssertThrowsError(try board.command(["type": "mode", "mode": "preview"]))
    XCTAssertThrowsError(try board.command(["type": "lighting", "torch": 100]))
    let poor = StreamSample(time: 2, rtt: 240, fps: 4, mbps: 0.2, drops: 6)
    _ = board.adapt(at: 2, tags: [], ms: 45, moving: true, network: poor, lowLight: true)
    XCTAssertLessThan(board.library.settings.fps, 15)
    XCTAssertTrue(board.library.settings.valid)
    let good = StreamSample(time: 4, rtt: 15, fps: 30, mbps: 8, drops: 6)
    _ = board.adapt(at: 4, tags: [], ms: 15, moving: false, network: good, lowLight: false)
    XCTAssertLessThan(board.library.settings.fps, 15)
  }

  func testInvalidConfiguration() throws {
    var settings = Settings()
    settings.anchors = [1, 1, 2, 3]
    XCTAssertFalse(settings.valid)
    let board = try Board(Database(path: ":memory:"))
    XCTAssertThrowsError(
      try board.command(["type": "assign", "family": 4, "id": 2, "piece": "wQ"]))
  }
}
