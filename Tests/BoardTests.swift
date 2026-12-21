import CoreVideo
import UIKit
import XCTest

@testable import ArucoChess

final class BoardTests: XCTestCase {
  func testRegistrationAndTracking() throws {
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
    try board.command(["type": "mode", "mode": "register"])
    try draw([(3, 400, 400)])
    for _ in 0..<2 { _ = board.observe(image) }
    XCTAssertNil(board.snapshot)
    _ = board.observe(image)
    let snap = try XCTUnwrap(board.snapshot)
    XCTAssertEqual(snap["id"] as? Int, 3)
    XCTAssertEqual((snap["bytes"] as? [Int])?.count, 2)
    try board.command([
      "type": "assign", "id": 3, "family": 4, "piece": "wR", "nonce": try XCTUnwrap(snap["nonce"]),
    ])
    XCTAssertEqual(try Board(database).library.pieces.first?.piece, "wR")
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
    XCTAssertEqual(tags.count, 5)
    XCTAssertEqual(tags.compactMap { $0["square"] as? String }, ["a1"])
    try draw([(90, 720, 80), (91, 80, 80), (92, 80, 720), (3, 680, 680)])
    let missing = try XCTUnwrap(
      board.observe(image, at: ProcessInfo.processInfo.systemUptime + 1)["tags"] as? [[String: Any]]
    )
    XCTAssertTrue(missing.contains { $0["id"] as? Int == 3 })
    XCTAssertTrue(missing.allSatisfy { $0["square"] == nil })
  }

  func testDetectionSounds() {
    var feedback = ReadFeedback()
    var library = Library()
    library.settings.stableFrames = 2
    library.pieces = [Piece(family: 4, id: 8, piece: "bK")]
    func track(_ ids: [Int], at time: Double) -> Cue? {
      feedback.update(
        mode: "track", snapshot: false, tags: ids.map { ["id": $0, "anchor": false] },
        library: library, now: time)
    }
    XCTAssertNil(track([], at: 0))
    XCTAssertNil(track([8], at: 1))
    XCTAssertEqual(track([8], at: 1.1), .beep)
    XCTAssertNil(track([8], at: 1.2))
    XCTAssertNil(track([], at: 2))
    XCTAssertNil(track([8], at: 2.1))
    XCTAssertNil(track([], at: 3))
    XCTAssertEqual(track([], at: 4), .buzz)
    XCTAssertNil(track([], at: 5))
    feedback = ReadFeedback()
    XCTAssertNil(
      feedback.update(mode: "register", snapshot: false, tags: [], library: library, now: 0))
    XCTAssertEqual(
      feedback.update(mode: "register", snapshot: false, tags: [], library: library, now: 2), .buzz)
    XCTAssertEqual(
      feedback.update(mode: "register", snapshot: true, tags: [], library: library, now: 3), .beep)
    XCTAssertNil(
      feedback.update(mode: "register", snapshot: true, tags: [], library: library, now: 4))
  }

  func testTagHoldAndEviction() throws {
    var history = TagHistory()
    var observation: [String: Any] = ["tags": [["id": 2, "square": "e4"]]]
    history.smooth(&observation, at: 1, hold: 0.45)
    observation = ["tags": []]
    history.smooth(&observation, at: 1.3, hold: 0.45)
    let held = try XCTUnwrap((observation["tags"] as? [[String: Any]])?.first)
    XCTAssertEqual(held["held"] as? Bool, true)
    XCTAssertEqual(held["square"] as? String, "e4")
    observation = ["tags": []]
    history.smooth(&observation, at: 1.46, hold: 0.45)
    XCTAssertEqual((observation["tags"] as? [[String: Any]])?.count, 0)
    observation = ["tags": [["id": 2, "square": "e4"]]]
    history.smooth(&observation, at: 2, hold: 0.45)
    observation = ["tags": [["id": 3, "square": "e4"]]]
    history.smooth(&observation, at: 2.1, hold: 0.45)
    XCTAssertEqual((observation["tags"] as? [[String: Any]])?.count, 1)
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
