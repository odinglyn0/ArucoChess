import Foundation
import CryptoKit

struct Pair: Codable {
    let project: String
    let anon: String
    let sid: UUID
    let invite: String
    let key: Data

    var valid: Bool {
        project.range(of: "^[a-z0-9]{20}$", options: .regularExpression) != nil &&
        key.count == 32 && invite.count == 43 && (anon.hasPrefix("sb_publishable_") || anon.hasPrefix("eyJ"))
    }

    var domain: String { "\(project).supabase.co" }
    var topic: String { "realtime:chess-\(sid.uuidString.lowercased())" }
}

private func secret() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
}

private func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

final class Link {
    let pair: Pair
    let queue: DispatchQueue
    let token = secret()
    private let client = URLSession(configuration: .ephemeral)
    private var socket: URLSessionWebSocketTask?
    private var active = true
    private var authenticated = false
    private var revision = 0
    private var pending = Set<String>()
    private var lastSuccess = Date()
    private var lastReply = Date()
    private var lastHeartbeat = Date.distantPast
    private var failure: String?
    private(set) var joined = false
    var canSend: Bool { joined && pending.count < 2 }
    var log: (String) -> Void = { _ in }
    var received: ([String: Any]) throws -> Void = { _ in }
    var report: () -> [String: Any] = { [:] }
    var expired: () -> Void = {}

    init(_ pair: Pair, queue: DispatchQueue) {
        self.pair = pair
        self.queue = queue
    }

    private func rpc(_ name: String, _ body: [String: Any], completion: @escaping (Any?) -> Void) {
        var request = URLRequest(url: URL(string: "https://\(pair.domain)/rest/v1/rpc/chess_\(name)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue(pair.anon, forHTTPHeaderField: "apikey")
        if pair.anon.hasPrefix("eyJ") { request.setValue("Bearer " + pair.anon, forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var data = body
        data["sid"] = pair.sid.uuidString
        request.httpBody = try? JSONSerialization.data(withJSONObject: data)
        client.dataTask(with: request) { bytes, response, _ in
            self.queue.async {
                guard self.active, (response as? HTTPURLResponse)?.statusCode == 200, let bytes else {
                    if self.active { completion(nil) }
                    return
                }
                completion(try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed))
            }
        }.resume()
    }

    func begin() {
        let verifier = secret()
        log("claiming \(pair.domain)")
        rpc("claim", ["invite": pair.invite, "proof": digest(verifier)]) { ticket in
            guard let code = ticket as? String else { self.expired(); return }
            self.rpc("redeem", ["code": code, "verifier": verifier, "device": digest(self.token)]) { ok in
                guard ok as? Bool == true else { self.expired(); return }
                self.authenticated = true
                self.log("session authorised")
                self.connect()
                self.pulse()
            }
        }
    }

    func end() {
        guard active else { return }
        active = false
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        joined = false
        if authenticated { rpc("end", ["token": token]) { _ in } }
        client.finishTasksAndInvalidate()
    }

    private func pulse() {
        guard active else { return }
        var state = report()
        state["error"] = failure
        rpc("pulse", ["token": token, "ack": revision, "observation": state]) { result in
            var delay = 0.65
            if let row = result as? [String: Any] {
                self.lastSuccess = Date()
                if let number = row["revision"] as? Int, number > self.revision, let cmd = row["command"] as? [String: Any] {
                    self.failure = nil
                    do { try self.received(cmd) }
                    catch { self.failure = (error as? BoardError)?.rawValue ?? "Invalid settings" }
                    self.revision = number
                    delay = 0
                }
            } else if result is NSNull || Date().timeIntervalSince(self.lastSuccess) > 12 {
                self.expired()
                return
            }
            if Date().timeIntervalSince(self.lastReply) > 12 {
                self.connect()
            } else if Date().timeIntervalSince(self.lastHeartbeat) > 5 {
                self.lastHeartbeat = Date()
                self.push("heartbeat", topic: "phoenix", payload: [:])
            }
            self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.pulse() }
        }
    }

    private func connect() {
        socket?.cancel(with: .goingAway, reason: nil)
        pending.removeAll()
        lastReply = Date()
        joined = false
        var url = URLComponents(string: "wss://\(pair.domain)/realtime/v1/websocket")!
        url.queryItems = [URLQueryItem(name: "apikey", value: pair.anon), URLQueryItem(name: "vsn", value: "1.0.0")]
        let task = client.webSocketTask(with: url.url!)
        socket = task
        task.resume()
        listen(task)
        let config: [String: Any] = ["broadcast": ["ack": true, "self": false], "presence": ["enabled": false], "private": false, "postgres_changes": []]
        push("phx_join", topic: pair.topic, payload: ["config": config], ref: "join")
    }

    private func listen(_ task: URLSessionWebSocketTask) {
        task.receive { outcome in
            self.queue.async {
                guard self.active, self.socket === task else { return }
                guard case .success(let packet) = outcome else {
                    self.joined = false
                    self.queue.asyncAfter(deadline: .now() + 1) {
                        if self.active && self.socket === task { self.connect() }
                    }
                    return
                }
                if case .string(let text) = packet,
                   let data = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                   let event = data["event"] as? String {
                    if event == "phx_reply", let ref = data["ref"] as? String {
                        self.lastReply = Date()
                        self.pending.remove(ref)
                        if ref == "join" {
                            self.joined = (data["payload"] as? [String: Any])?["status"] as? String == "ok"
                            self.log(self.joined ? "realtime connected" : "realtime unavailable")
                            if !self.joined { task.cancel() }
                        }
                    } else if event == "phx_error" || event == "phx_close" { task.cancel() }
                }
                self.listen(task)
            }
        }
    }

    private func push(_ event: String, topic: String, payload: [String: Any], ref: String = UUID().uuidString) {
        let msg: [String: Any] = ["topic": topic, "event": event, "payload": payload, "ref": ref]
        guard let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        socket?.send(.string(String(decoding: data, as: UTF8.self))) { error in
            if error != nil { self.queue.async { self.pending.remove(ref) } }
        }
    }

    func frame(_ bytes: Data) {
        guard canSend, let encrypted = try? AES.GCM.seal(bytes, using: SymmetricKey(data: pair.key)).combined else { return }
        let ref = UUID().uuidString
        pending.insert(ref)
        push("broadcast", topic: pair.topic, payload: ["type": "broadcast", "event": "frame", "payload": ["box": encrypted.base64EncodedString()]], ref: ref)
    }
}
