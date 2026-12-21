import CoreVideo
import Foundation
import SQLite3

struct Settings: Codable, Equatable {
    var family = 4
    var anchors = [96, 97, 98, 99]
    var offsetMM = 0.0
    var squareMM = 50.0
    var minPixels = 16
    var refine = true
    var fps = 15
    var width = 960
    var mbps = 6.0
    var quality = 75
    var video = true
    var stableFrames = 3

    var valid: Bool {
        (4...6).contains(family) && anchors.count == 4 && Set(anchors).count == 4 &&
        anchors.allSatisfy { (0...99).contains($0) } && (10...150).contains(squareMM) &&
        (-0.5 * squareMM...2 * squareMM).contains(offsetMM) && (8...200).contains(minPixels) &&
        (1...30).contains(fps) && (320...1920).contains(width) && (0.5...100).contains(mbps) &&
        (15...95).contains(quality) && (1...15).contains(stableFrames)
    }

    var detector: [String: Any] {
        ["family": family, "anchors": anchors, "offsetMM": offsetMM, "squareMM": squareMM,
         "minPixels": minPixels, "refine": refine]
    }
}

struct Piece: Codable {
    let family: Int
    let id: Int
    let piece: String
}

struct Library: Codable {
    var settings = Settings()
    var pieces: [Piece] = []
}

enum BoardError: String, Error {
    case storage = "Could not read or write the phone database"
    case invalid = "Invalid command or configuration"
    case reserved = "An assigned tag cannot be a corner"
    case stale = "Capture changed. Scan the tag again"
}

final class Database {
    private var db: OpaquePointer?

    init(path: String) throws {
        guard sqlite3_open(path, &db) == SQLITE_OK,
              sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS board(id INTEGER PRIMARY KEY, data BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK
        else { throw BoardError.storage }
    }

    deinit { sqlite3_close(db) }

    func read() throws -> Library {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT data FROM board WHERE id=1", -1, &stmt, nil) == SQLITE_OK else { throw BoardError.storage }
        defer { sqlite3_finalize(stmt) }
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return Library() }
        guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { throw BoardError.storage }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
        return try JSONDecoder().decode(Library.self, from: data)
    }

    func write(_ value: Library) throws {
        let data = try JSONEncoder().encode(value)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO board VALUES (1,?)", -1, &stmt, nil) == SQLITE_OK else { throw BoardError.storage }
        defer { sqlite3_finalize(stmt) }
        try data.withUnsafeBytes { bytes in
            guard sqlite3_bind_blob(stmt, 1, bytes.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw BoardError.storage }
        }
    }
}

final class Board {
    private let db: Database
    private(set) var library: Library
    private(set) var mode = "track"
    private(set) var snapshot: [String: Any]?
    private var last: Int?
    private var count = 0
    let detector = Detector()

    init(_ database: Database) throws {
        db = database
        library = try db.read()
        guard library.settings.valid else { throw BoardError.storage }
    }

    func resetCapture() {
        snapshot = nil
        last = nil
        count = 0
    }

    func command(_ cmd: [String: Any]) throws {
        var next = library
        let config = library.settings
        switch cmd["type"] as? String {
        case "mode":
            guard let name = cmd["mode"] as? String, ["track", "register", "calibrate", "preview"].contains(name) else { throw BoardError.invalid }
            mode = name
            resetCapture()
            return
        case "configure":
            guard let payload = cmd["settings"] as? [String: Any] else { throw BoardError.invalid }
            next.settings = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: payload))
            guard next.settings.valid else { throw BoardError.invalid }
            guard !next.pieces.contains(where: { $0.family == next.settings.family && next.settings.anchors.contains($0.id) }) else {
                throw BoardError.reserved
            }
        case "assign", "remove":
            guard let id = cmd["id"] as? Int, (0...99).contains(id), cmd["family"] as? Int == config.family else { throw BoardError.invalid }
            next.pieces.removeAll { $0.id == id && $0.family == config.family }
            if cmd["type"] as? String == "assign" {
                guard mode == "register", snapshot?["id"] as? Int == id, let nonce = snapshot?["nonce"] as? String,
                      cmd["nonce"] as? String == nonce else { throw BoardError.stale }
                guard let name = cmd["piece"] as? String,
                      ["wK","wQ","wR","wB","wN","wP","bK","bQ","bR","bB","bN","bP"].contains(name) else { throw BoardError.invalid }
                next.pieces.append(Piece(family: config.family, id: id, piece: name))
            }
        default: throw BoardError.invalid
        }
        try db.write(next)
        library = next
        resetCapture()
        if cmd["type"] as? String == "assign" { mode = "track" }
    }

    func observe(_ buffer: CVPixelBuffer) -> [String: Any] {
        if mode == "preview" { return ["tags": [], "grid": [], "seen": 0] }
        let settings = library.settings
        let scanning = mode == "register" && snapshot == nil
        var result = detector.observe(buffer, settings: settings.detector, capture: scanning && count + 1 >= settings.stableFrames)
        let tags = result["tags"] as? [[String: Any]] ?? []
        if mode == "calibrate" {
            result["tags"] = tags.filter { $0["anchor"] as? Bool == true }
        }
        if scanning {
            let ids = tags.filter { $0["anchor"] as? Bool == false }.compactMap { $0["id"] as? Int }
            let candidate = ids.count == 1 ? ids.first : nil
            count = candidate == nil ? 0 : (candidate == last ? count + 1 : 1)
            last = candidate
            if count >= settings.stableFrames, var snap = result.removeValue(forKey: "snapshot") as? [String: Any] {
                snap["nonce"] = UUID().uuidString
                snapshot = snap
            }
        }
        result.removeValue(forKey: "snapshot")
        return result
    }
}
