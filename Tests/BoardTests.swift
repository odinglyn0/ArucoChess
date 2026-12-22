import CoreVideo
import UIKit
import XCTest

@testable import ArucoChess

final class BoardTests: XCTestCase {
  private func markerImage(_ board: Board, _ tags: [(Int, Int, Int)]) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    XCTAssertEqual(
      CVPixelBufferCreate(nil, 800, 800, kCVPixelFormatType_OneComponent8, nil, &buffer),
      kCVReturnSuccess)
    let image = try XCTUnwrap(buffer)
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
    return image
  }

  private let markers = [(90, 720, 80), (91, 80, 80), (92, 80, 720), (93, 720, 720), (3, 680, 680)]

  func testOccupancyWorkerProcessesCloselySpacedFramesAcrossReset() throws {
    let board = try Board(Database(path: ":memory:"))
    let image = try markerImage(board, markers)
    var settings = board.library.settings.detector
    settings["tracking"] = true
    settings["time"] = 1.0
    settings["stream"] = "previous"
    _ = board.detector.observe(image, settings: settings)
    settings["stream"] = "current"
    var times = [Double]()
    for i in 1...250 {
      settings["time"] = 1.0 + Double(i) * 0.0005
      let result = board.detector.observe(image, settings: settings)
      XCTAssertNil(result["paused"])
      for sample in result["samples"] as? [[String: Any]] ?? [] {
        XCTAssertEqual(sample["stream"] as? String, "current")
        XCTAssertEqual((sample["occupied"] as? [Double])?.count, 64)
        XCTAssertEqual((sample["tone"] as? [Double])?.count, 64)
        let time = try XCTUnwrap(sample["time"] as? Double)
        XCTAssertGreaterThan(time, times.last ?? 1)
        times.append(time)
      }
      if times.count >= 3 { break }
      Thread.sleep(forTimeInterval: 0.04)
    }
    XCTAssertGreaterThanOrEqual(times.count, 3)
  }

  func testCornerTrackingAndStraightLines() throws {
    let database = try Database(path: ":memory:")
    let board = try Board(database)
    let image = try markerImage(board, markers)
    let result = board.observe(image)
    let tags = try XCTUnwrap(result["tags"] as? [[String: Any]])
    let grid = try XCTUnwrap(result["grid"] as? [[[NSNumber]]])
    XCTAssertEqual(grid.count, 9)
    XCTAssertTrue(grid.allSatisfy { $0.count == 9 })
    let fit = try XCTUnwrap(result["fit"] as? [String: Any])
    XCTAssertEqual((fit["confidence"] as? [Int])?.count, 144)
    XCTAssertEqual(fit["corrected"] as? Bool, false)
    XCTAssertEqual(result["seen"] as? Int, 4)
    XCTAssertEqual(tags.count, 5)
    let time = ProcessInfo.processInfo.systemUptime
    for i in 1...4 { _ = board.observe(image, at: time + 0.1 * Double(i)) }
    let tracked = board.observe(image, at: time + 0.6)
    let position = try XCTUnwrap(tracked["recognition"] as? [String: Any])
    XCTAssertEqual((position["squares"] as? [String])?[56], "wR")
    let plane = try XCTUnwrap(tracked["fit"] as? [String: Any])
    XCTAssertEqual((plane["references"] as? [[String: Any]])?.first?["id"] as? Int, 3)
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
    let partial = try markerImage(board, [(90, 720, 80), (91, 80, 80), (93, 720, 720)])
    let angled = board.observe(partial, at: ProcessInfo.processInfo.systemUptime + 3)
    XCTAssertEqual(angled["seen"] as? Int, 3)
    let estimate = try XCTUnwrap(angled["grid"] as? [[[NSNumber]]])
    XCTAssertEqual(estimate.count, 9)
    XCTAssertEqual(estimate[8][8][0].doubleValue, grid[8][8][0].doubleValue, accuracy: 3)
    XCTAssertEqual(estimate[8][8][1].doubleValue, grid[8][8][1].doubleValue, accuracy: 3)
  }

  func testBracketRequiresSustainedGlareAndAlwaysRestoresExposure() {
    var meter = HighlightMeter()
    func sample(_ time: Double, locked: Bool = true, paired: Bool = false) {
      meter.update(at: time, clipped: 0.9, level: 110, reliable: locked, paired: paired,
                   revision: "a", changed: false)
    }
    for i in 1...3 { sample(Double(i)) }
    XCTAssertFalse(meter.active)
    sample(4)
    XCTAssertTrue(meter.active)
    for i in 1...3 { sample(4 + Double(i) * 0.2, paired: true) }
    XCTAssertFalse(meter.active)
    for i in 5...10 { sample(Double(i)) }
    XCTAssertFalse(meter.active)
    sample(36)
    XCTAssertTrue(meter.active)
    sample(36.1, locked: false)
    XCTAssertFalse(meter.active)
    for i in 45...48 { sample(Double(i)) }
    XCTAssertTrue(meter.active)
    sample(49.4)
    XCTAssertFalse(meter.active)
  }

  func testLowContrastNeedsStableLightAndRecovery() {
    var trigger = ContrastDrop()
    XCTAssertFalse(trigger.trigger(contrast: 18, now: 1, available: false))
    XCTAssertFalse(trigger.trigger(contrast: 18, now: 1.2, available: true))
    XCTAssertFalse(trigger.trigger(contrast: 18, now: 1.4, available: true))
    XCTAssertTrue(trigger.trigger(contrast: 18, now: 1.6, available: true))
    XCTAssertFalse(trigger.trigger(contrast: 18, now: 1.99, available: true))
    XCTAssertFalse(trigger.trigger(contrast: 18, now: 40, available: true))
    XCTAssertFalse(trigger.trigger(contrast: 18, now: 40.4, available: true))
    XCTAssertFalse(trigger.trigger(contrast: 50, now: 41, available: true))
    XCTAssertFalse(trigger.trigger(contrast: 18, now: 42, available: true))
    XCTAssertTrue(trigger.trigger(contrast: 18, now: 42.4, available: true))
  }

  func testDropChirpFollowsClockMinutes() {
    var chirp = DropChirp()
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 60)))
    XCTAssertFalse(chirp.allow(at: Date(timeIntervalSince1970: 119.99)))
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 120)))
    XCTAssertFalse(chirp.allow(at: Date(timeIntervalSince1970: 120.01)))
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 3720)))
  }

  func testOnlyLegalMovesAdvance() throws {
    var game = try Game()
    XCTAssertEqual(game.position.legal.count, 20)
    XCTAssertThrowsError(try game.play("e2e5"))
    for name in ["e2e4", "e7e5", "f1c4", "b8c6", "d1h5", "g8f6", "h5f7"] {
      try game.play(name)
    }
    XCTAssertTrue(game.position.legal.isEmpty)
  }

  func testSpecialMoves() throws {
    let castled = try Game(moves: ["e2e4", "e7e5", "g1f3", "g8f6", "f1e2", "f8e7", "e1g1"])
    XCTAssertEqual(castled.position.squares[61], "wR")
    XCTAssertEqual(castled.position.squares[62], "wK")
    let passing = try Game(moves: ["e2e4", "a7a5", "e4e5", "f7f5", "e5f6"])
    XCTAssertEqual(passing.position.squares[29], "")
    XCTAssertEqual(passing.position.squares[21], "wP")
    var promotion = Position()
    promotion.squares[8] = "wP"
    promotion.squares[0] = ""
    XCTAssertEqual(promotion.legal.filter { $0.from == 8 && $0.to == 0 }.count, 4)
  }

  func testStableMoveAndCapture() throws {
    var game = try Game()
    var p = game.position.squares.map { $0.isEmpty ? 0.01 : 0.99 }
    var tone = Array(repeating: 0.5, count: 64)
    var now = 0.0
    func sample() -> String? {
      now += 0.2
      return game.read(p, shades: tone, at: now)
    }
    for _ in 0..<5 { XCTAssertNil(sample()) }
    p[52] = 0.01
    for _ in 0..<4 { XCTAssertNil(sample()) }
    p[36] = 0.99
    XCTAssertNil(sample())
    XCTAssertNil(sample())
    XCTAssertEqual(sample(), "e2e4")
    try game.play("e2e4")
    try game.play("d7d5")
    p[11] = 0.01
    p[27] = 0.99
    for _ in 0..<5 { XCTAssertNil(sample()) }
    p[36] = 0.01
    for _ in 0..<5 { XCTAssertNil(sample()) }
    tone[27] = 0.8
    XCTAssertNil(sample())
    XCTAssertNil(sample())
    XCTAssertEqual(sample(), "e4d5")
  }

  func testPersistenceAndStaleCommand() throws {
    let db = try Database(path: ":memory:")
    let board = try Board(db)
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 256, 256, kCVPixelFormatType_OneComponent8, nil, &buffer)
    let report = try XCTUnwrap(
      board.observe(try XCTUnwrap(buffer))["recognition"] as? [String: Any])
    let revision = try XCTUnwrap(report["revision"] as? String)
    try board.command(["type": "move", "move": "e2e4", "revision": revision])
    XCTAssertThrowsError(try board.command(["type": "undo", "revision": revision]))
    XCTAssertEqual(try Board(db).library.moves, ["e2e4"])
  }

  func testWhoopNeedsSustainedNetworkPressure() {
    for congested in [false, true] {
      var alert = BitrateAlert()
      var warnings = 0
      for i in 0..<90 {
        let low = i >= 35 || i == 30
        let sample = StreamSample(
          time: Double(i) / 10, rtt: 35, fps: low ? 3 : 15, mbps: low ? 0.4 : 4, drops: 0)
        if alert.update(sample, blocked: congested && low) {
          XCTAssertGreaterThanOrEqual(i, 45)
          warnings += 1
        }
      }
      XCTAssertEqual(warnings, congested ? 1 : 0)
    }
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
