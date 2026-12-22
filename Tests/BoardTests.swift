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
    XCTAssertEqual(tags.count, 4)
    let next = board.observe(image)
    let stable = try XCTUnwrap(next["tags"] as? [[String: Any]])
    let marker = try XCTUnwrap(stable.first { $0["id"] as? Int == 3 })
    let centre = try XCTUnwrap(marker["boardPoint"] as? [NSNumber])
    XCTAssertEqual(centre.count, 2)
    XCTAssertLessThan(centre[0].doubleValue, 1)
    XCTAssertGreaterThan(centre[1].doubleValue, 7)
    let time = ProcessInfo.processInfo.systemUptime
    _ = board.observe(image, at: time + 0.15)
    let tracked = board.observe(image, at: time + 0.3)
    let position = try XCTUnwrap(tracked["recognition"] as? [String: Any])
    XCTAssertEqual((position["ids"] as? [Int])?[56], 3)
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

  func testLocaliseCallout() {
    var callout = Localiser()
    XCTAssertFalse(callout.update(lost: true, now: 0))
    XCTAssertFalse(callout.update(lost: true, now: 1))
    XCTAssertTrue(callout.update(lost: true, now: 1.25))
    XCTAssertFalse(callout.update(lost: true, now: 3))
    XCTAssertTrue(callout.update(lost: true, now: 3.4))
    XCTAssertFalse(callout.update(lost: false, now: 3.5))
    XCTAssertFalse(callout.update(lost: true, now: 10))
    XCTAssertFalse(callout.update(lost: false, now: 11))
    XCTAssertFalse(callout.update(lost: true, now: 11.5))
  }

  func testDropChirpFollowsClockMinutes() {
    var chirp = DropChirp()
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 60)))
    XCTAssertFalse(chirp.allow(at: Date(timeIntervalSince1970: 119.99)))
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 120)))
    XCTAssertFalse(chirp.allow(at: Date(timeIntervalSince1970: 120.01)))
    XCTAssertTrue(chirp.allow(at: Date(timeIntervalSince1970: 3720)))
  }

  private struct Scene {
    var tracker = TopTags()
    var library = Library(pieces: [
      Piece(family: 4, id: 4, piece: "bR"),
      Piece(family: 4, id: 5, piece: "wR"),
    ])
    var held = [Int]()
    var published = [Int]()

    @discardableResult
    mutating func read(
      _ time: Double, id: Int? = nil, x: Double = 4.5, clear: [Int] = [],
      duplicate: Bool = false, seen: Int = 4, matched: [Int] = [], uncertain: [Int] = []
    ) -> [Int] {
      var tags = [[String: Any]]()
      if let id {
        let point: [Double] = [x, 5.5]
        tags.append([
          "id": id, "anchor": false, "boardPoint": point, "pixels": 18, "duplicate": duplicate,
        ])
      }
      var meta: [String: Any] = [
        "fit": ["segments": 120], "seen": seen, "tags": tags, "clearTags": clear,
        "presentTags": matched, "uncertainTags": uncertain,
      ]
      tracker.update(&meta, library: library, now: time)
      published = (meta["tags"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? Int }
      let report = meta["recognition"] as? [String: Any]
      held = report?["held"] as? [Int] ?? []
      return report?["ids"] as? [Int] ?? []
    }

    mutating func place(_ id: Int, at start: Double) {
      for i in 0..<4 { read(start + Double(i) * 0.1, id: id) }
    }
  }

  func testTopTagLossAndMove() {
    var scene = Scene()
    scene.place(4, at: 0)
    XCTAssertEqual(scene.read(0.5)[44], 4)
    XCTAssertTrue(scene.held.isEmpty)
    XCTAssertEqual(scene.read(3, seen: 0)[44], 4)
    XCTAssertEqual(scene.held, [44])
    XCTAssertEqual(scene.read(4, id: 4, duplicate: true)[44], 4)
    XCTAssertEqual(scene.read(4.1, id: 4, x: 5.01)[44], 4)
    XCTAssertEqual(scene.read(4.2, id: 4, x: 5.5)[44], 4)
    XCTAssertEqual(scene.read(4.3, id: 4, x: 5.5)[44], 4)
    let moved = scene.read(4.4, id: 4, x: 5.5)
    XCTAssertEqual(moved[44], -1)
    XCTAssertEqual(moved[45], 4)
  }

  func testStableCentresNearGridLinesHaveNoDeadZone() {
    var scene = Scene()
    for i in 0..<4 { scene.read(Double(i) * 0.1, id: 4, x: 4.98) }
    XCTAssertEqual(scene.read(0.35)[44], 4)
    for i in 0..<4 { scene.read(0.4 + Double(i) * 0.1, id: 4, x: 5.02) }
    let position = scene.read(0.8)
    XCTAssertEqual(position[44], -1)
    XCTAssertEqual(position[45], 4)
  }

  func testPhantomsAndCapturedPieces() {
    var scene = Scene()
    scene.read(0, id: 17)
    XCTAssertTrue(scene.published.isEmpty)
    scene.read(0.1, id: 4)
    XCTAssertTrue(scene.published.isEmpty)
    XCTAssertFalse(scene.read(1).contains(4))
    scene.place(4, at: 2)
    scene.place(5, at: 3)
    XCTAssertEqual(scene.read(4)[44], 5)
    for i in 1...12 { scene.read(4 + Double(i) * 0.16, clear: [5], seen: 0) }
    XCTAssertEqual(scene.read(6)[44], 5)
    for i in 1...12 { scene.read(6 + Double(i) * 0.16, clear: [5]) }
    XCTAssertEqual(scene.read(8)[44], -1)
  }

  func testLiftClearsEvenWhenBackgroundHasTexture() {
    var scene = Scene()
    scene.place(4, at: 0)
    for i in 0..<18 {
      XCTAssertEqual(scene.read(1 + Double(i) * 0.1, matched: [4])[44], 4)
      XCTAssertTrue(scene.held.isEmpty)
    }
    for i in 0..<10 { scene.read(3 + Double(i) * 0.1, uncertain: [4]) }
    XCTAssertEqual(scene.read(4, matched: [4])[44], 4)
    for i in 0..<19 { scene.read(5 + Double(i) * 0.1, uncertain: [4]) }
    XCTAssertEqual(scene.read(7)[44], -1)
    scene.place(5, at: 8)
    for i in 0..<5 { scene.read(9 + Double(i) * 0.15, clear: [5]) }
    XCTAssertEqual(scene.read(10)[44], -1)
  }

  func testRetryMissingTagAlongsideReadablePiece() {
    var planner = FocusPlanner()
    let fresh: [String: Any] = ["id": 5, "focus": [0.2, 0.3]]
    let retry: [[NSNumber]] = [[0.7, 0.8, 4]]
    XCTAssertEqual(planner.next(tags: [fresh], hints: [], now: 1, hold: 0.45)?.1, "tag #5")
    XCTAssertEqual(planner.next(tags: [fresh], hints: retry, now: 2, hold: 0.45)?.1, "retry #4")
    XCTAssertNil(planner.next(tags: [fresh], hints: retry, now: 2.1, hold: 0.45))
  }

  func testShortExposureRequiresFreshMotion() {
    var motion = TagMotion()
    func tag(_ x: Double, held: Bool = false) -> [[String: Any]] {
      [["id": 4, "motionXY": [x, 2.0], "held": held]]
    }
    XCTAssertEqual(motion.record(tag(1), now: 1), 0)
    XCTAssertEqual(motion.record(tag(3, held: true), now: 1.1), 0)
    XCTAssertEqual(motion.record(tag(3), now: 1.2), 0)
    XCTAssertGreaterThan(motion.record(tag(3.5), now: 1.3), 100)
    XCTAssertEqual(motion.record([], now: 2), 0)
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

  func testOldAssignmentsLoadWithoutCalibration() throws {
    let saved = Data(#"{"id":4,"family":4,"piece":"bR","height":0.92}"#.utf8)
    let piece = try JSONDecoder().decode(Piece.self, from: saved)
    XCTAssertEqual(piece.piece, "bR")
    let next = try JSONSerialization.jsonObject(with: JSONEncoder().encode(piece)) as? [String: Any]
    XCTAssertNil(next?["height"])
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
