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
    try draw([(96, 720, 80), (97, 80, 80), (98, 80, 720), (99, 720, 720), (3, 680, 680)])
    let result = board.observe(image)
    let tags = try XCTUnwrap(result["tags"] as? [[String: Any]])
    XCTAssertEqual(result["seen"] as? Int, 4)
    XCTAssertEqual(tags.count, 5)
    XCTAssertEqual(tags.compactMap { $0["square"] as? String }, ["a1"])
    try draw([(96, 720, 80), (97, 80, 80), (98, 80, 720), (3, 680, 680)])
    let missing = try XCTUnwrap(board.observe(image)["tags"] as? [[String: Any]])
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

  func testInvalidConfiguration() throws {
    var settings = Settings()
    settings.anchors = [1, 1, 2, 3]
    XCTAssertFalse(settings.valid)
    let board = try Board(Database(path: ":memory:"))
    XCTAssertThrowsError(
      try board.command(["type": "assign", "family": 4, "id": 2, "piece": "wQ"]))
  }
}
