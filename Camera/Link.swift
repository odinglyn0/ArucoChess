import CryptoKit
import Foundation
import Security

struct Pair: Codable {
  let project: String
  let anon: String
  let sid: UUID
  let invite: String
  let key: Data

  var valid: Bool {
    project.range(of: "^[a-z0-9]{20}$", options: .regularExpression) != nil && key.count == 32
      && invite.count == 43 && (anon.hasPrefix("sb_publishable_") || anon.hasPrefix("eyJ"))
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

struct StreamSample {
  let time: Double
  let rtt: Double?
  let fps: Int
  let mbps: Double
  let drops: Int
}

struct StreamMeter {
  private var received = [(time: Double, ms: Double, videoBytes: Int)]()
  private(set) var drops = 0

  mutating func drop() { drops += 1 }

  mutating func acknowledge(sent: Double, at now: Double, videoBytes: Int) {
    received.append((now, max(0, now - sent) * 1000, videoBytes))
  }

  mutating func sample(at now: Double) -> StreamSample {
    received.removeAll { now - $0.time >= 1 }
    let videos = received.filter { $0.videoBytes > 0 }
    let bytes = videos.reduce(0) { $0 + $1.videoBytes }
    let ms = received.isEmpty ? nil : received.reduce(0.0) { $0 + $1.ms } / Double(received.count)
    return StreamSample(
      time: now, rtt: ms, fps: videos.count, mbps: Double(bytes) / 125000, drops: drops)
  }
}

final class Link {
  let pair: Pair
  let queue: DispatchQueue
  private let token: String
  private let resuming: Bool
  private let client = URLSession(configuration: .ephemeral)
  private var socket: URLSessionWebSocketTask?
  private var active = true
  private(set) var authenticated = false
  private var revision = 0
  private var pending = [String: (sent: Double, videoBytes: Int)]()
  private var meter = StreamMeter()
  var onSample: (StreamSample) -> Void = { _ in }

  var onDrop: () -> Void = {}
  var trace: (String) -> Void = { _ in }

  func dropVideo(_ cause: String = "send failed") {
    meter.drop()
    trace("video · dropped #\(meter.drops) · " + cause)
    onDrop()
  }

  private func tick() {
    guard active else { return }
    onSample(meter.sample(at: ProcessInfo.processInfo.systemUptime))
    queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.tick() }
  }

  private var lastSuccess = Date()
  private var lastReply = Date()
  private var lastHeartbeat = Date.distantPast
  private var failure: String?
  private(set) var joined = false
  var canSend: Bool { joined && pending.count < 2 }
  var videoBlocked: Bool {
    let now = ProcessInfo.processInfo.systemUptime
    return !joined || pending.values.contains { $0.videoBytes > 0 && now - $0.sent > 0.3 }
  }
  var log: (String) -> Void = { _ in }
  var received: ([String: Any]) throws -> Void = { _ in }
  var report: () -> [String: Any] = { [:] }
  var expectingReview: () -> Bool = { false }
  var expired: () -> Void = {}
  var authorised: () -> Void = {}

  init(_ pair: Pair, queue: DispatchQueue, ticket: ResumeTicket? = nil) {
    token = ticket?.token ?? secret()
    revision = ticket?.revision ?? 0
    resuming = ticket != nil
    self.pair = pair
    self.queue = queue
  }

  private func rpc(_ name: String, _ body: [String: Any], completion: @escaping (Any?) -> Void) {
    var request = URLRequest(url: URL(string: "https://\(pair.domain)/rest/v1/rpc/chess_\(name)")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 5
    request.setValue(pair.anon, forHTTPHeaderField: "apikey")
    if pair.anon.hasPrefix("eyJ") {
      request.setValue("Bearer " + pair.anon, forHTTPHeaderField: "Authorization")
    }
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var data = body
    data["sid"] = pair.sid.uuidString
    request.httpBody = try? JSONSerialization.data(withJSONObject: data)
    let started = ProcessInfo.processInfo.systemUptime
    trace("iPhone → Supabase Data API · chess_" + name)
    client.dataTask(with: request) { bytes, response, _ in
      self.queue.async {
        guard self.active else { return }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        self.trace(
          "Data API → iPhone · chess_\(name) · HTTP \(status) · \(Int((ProcessInfo.processInfo.systemUptime-started)*1000)) ms"
        )
        guard self.active, (response as? HTTPURLResponse)?.statusCode == 200, let bytes else {
          if self.active { completion(nil) }
          return
        }
        completion(try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed))
      }
    }.resume()
  }

  private func remember() {
    let saved = ResumeTicket(
      pair: pair, token: token, revision: revision, mode: report()["mode"] as? String ?? "track"
    ).save()
    if !saved { log("resume unavailable") }
  }

  func begin() {
    tick()
    if resuming {
      log("keychain → Supabase · checking session lease")
      pulse()
      return
    }
    let verifier = secret()
    log("QR → Supabase · claiming single-use invite")
    rpc("claim", ["invite": pair.invite, "proof": digest(verifier)]) { ticket in
      guard let code = ticket as? String else {
        self.expired()
        return
      }
      self.rpc("redeem", ["code": code, "verifier": verifier, "device": digest(self.token)]) { ok in
        guard ok as? Bool == true else {
          self.expired()
          return
        }
        self.authenticated = true
        self.authorised()
        self.remember()
        self.log("session authorised")
        self.connect()
        self.pulse()
      }
    }
  }

  func end(revoke: Bool = true) {
    guard active else { return }
    active = false
    socket?.cancel(with: .goingAway, reason: nil)
    socket = nil
    joined = false
    if revoke {
      ResumeTicket.clear()
      if authenticated || resuming { rpc("end", ["token": token]) { _ in } }
    }
    client.finishTasksAndInvalidate()
  }

  private var scheduledPulse: DispatchWorkItem?

  func expediteReview() {
    guard let scheduledPulse else { return }
    scheduledPulse.cancel()
    pulse()
  }

  private func pulse() {
    scheduledPulse = nil
    guard active else { return }
    var state = report()
    state["error"] = failure
    rpc("pulse", ["token": token, "ack": revision, "observation": state]) { [self] result in
      var delay = self.expectingReview() ? 0.08 : 0.65
      if let row = result as? [String: Any] {
        self.lastSuccess = Date()
        if !self.authenticated {
          self.authenticated = true
          self.authorised()
          self.log("session resumed")
          self.connect()
        }
        if let number = row["revision"] as? Int, number > self.revision,
          let cmd = row["command"] as? [String: Any]
        {
          self.trace("Data API → iPhone · applying revision \(number)")
          self.failure = nil
          do { try self.received(cmd) } catch {
            self.failure = (error as? BoardError)?.rawValue ?? "Invalid settings"
          }
          self.revision = number
          self.remember()
          delay = 0
        }
      } else if result is NSNull || Date().timeIntervalSince(self.lastSuccess) > 12 {
        self.expired()
        return
      }
      if !self.authenticated {
        self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.pulse() }
        return
      }
      if Date().timeIntervalSince(self.lastReply) > 12
        || self.pending.values.contains(where: {
          ProcessInfo.processInfo.systemUptime - $0.sent > 4
        })
      {
        self.connect()
      } else if Date().timeIntervalSince(self.lastHeartbeat) > 5 {
        self.lastHeartbeat = Date()
        self.push("heartbeat", topic: "phoenix", payload: [:])
      }
      let next = DispatchWorkItem { [weak self] in self?.pulse() }
      if delay > 0.1 { self.scheduledPulse = next }
      self.queue.asyncAfter(deadline: .now() + delay, execute: next)
    }
  }

  private func connect() {
    socket?.cancel(with: .goingAway, reason: nil)
    for frame in pending.values where frame.videoBytes > 0 {
      dropVideo("disconnected before acknowledgement")
    }
    pending.removeAll()
    lastReply = Date()
    joined = false
    var url = URLComponents(string: "wss://\(pair.domain)/realtime/v1/websocket")!
    url.queryItems = [
      URLQueryItem(name: "apikey", value: pair.anon), URLQueryItem(name: "vsn", value: "1.0.0"),
    ]
    log("iPhone → Supabase Realtime · joining over WSS")
    let task = client.webSocketTask(with: url.url!)
    socket = task
    task.resume()
    listen(task)
    let config: [String: Any] = [
      "broadcast": ["ack": true, "self": false], "presence": ["enabled": false], "private": false,
      "postgres_changes": [],
    ]
    push("phx_join", topic: pair.topic, payload: ["config": config], ref: "join")
  }

  private func listen(_ task: URLSessionWebSocketTask) {
    task.receive { outcome in
      let now = ProcessInfo.processInfo.systemUptime
      self.queue.async {
        guard self.active, self.socket === task else { return }
        guard case .success(let packet) = outcome else {
          self.log("Realtime disconnected · retry in 1 s")
          self.joined = false
          self.queue.asyncAfter(deadline: .now() + 1) {
            if self.active && self.socket === task { self.connect() }
          }
          return
        }
        if case .string(let text) = packet,
          let data = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let event = data["event"] as? String
        {
          if event == "phx_reply", let ref = data["ref"] as? String {
            self.lastReply = Date()
            let ok = (data["payload"] as? [String: Any])?["status"] as? String == "ok"
            if let frame = self.pending.removeValue(forKey: ref) {
              if ok {
                self.trace(
                  "Realtime → iPhone · ack \(ref.prefix(6)) · \(Int((now-frame.sent)*1000)) ms")
                self.meter.acknowledge(sent: frame.sent, at: now, videoBytes: frame.videoBytes)
              } else if frame.videoBytes > 0 {
                self.dropVideo("broadcast rejected")
              }
            }
            if ref == "join" {
              self.joined = ok
              self.log(self.joined ? "realtime connected" : "realtime unavailable")
              if !self.joined { task.cancel() }
            }
          } else if event == "phx_error" || event == "phx_close" {
            task.cancel()
          }
        }
        self.listen(task)
      }
    }
  }

  private func push(
    _ event: String, topic: String, payload: [String: Any], ref: String = UUID().uuidString,
    video: Bool? = nil
  ) {
    let msg: [String: Any] = ["topic": topic, "event": event, "payload": payload, "ref": ref]
    guard let socket, let data = try? JSONSerialization.data(withJSONObject: msg) else {
      if video == true { dropVideo() }
      return
    }
    let message = URLSessionWebSocketTask.Message.string(String(decoding: data, as: UTF8.self))
    if let video { pending[ref] = (ProcessInfo.processInfo.systemUptime, video ? data.count : 0) }
    if video != nil { trace("iPhone → Realtime · AES-GCM \(ref.prefix(6)) · \(data.count) B") }
    socket.send(message) { error in
      if error != nil {
        self.queue.async {
          if let failed = self.pending.removeValue(forKey: ref), failed.videoBytes > 0 {
            self.dropVideo()
          }
        }
      }
    }
  }

  func frame(_ bytes: Data, video: Bool) {
    guard canSend,
      let encrypted = try? AES.GCM.seal(bytes, using: SymmetricKey(data: pair.key)).combined
    else {
      if video { dropVideo() }
      return
    }
    push(
      "broadcast", topic: pair.topic,
      payload: [
        "type": "broadcast", "event": "frame", "payload": ["box": encrypted.base64EncodedString()],
      ], video: video)
  }
}

struct ResumeTicket: Codable {
  let pair: Pair
  let token: String
  let revision: Int
  let mode: String

  private static let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "com.odinglyn.arucochess",
    kSecAttrAccount as String: "active-session",
  ]

  static func clear() {
    SecItemDelete(query as CFDictionary)
  }

  static func load() -> ResumeTicket? {
    var item: CFTypeRef?
    var request = query
    request[kSecReturnData as String] = true
    guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data,
      let ticket = try? JSONDecoder().decode(ResumeTicket.self, from: data),
      ticket.pair.valid
    else { return nil }
    return ticket
  }

  func save() -> Bool {
    guard let data = try? JSONEncoder().encode(self) else { return false }
    var attrs: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemUpdate(Self.query as CFDictionary, attrs as CFDictionary)
    if status != errSecItemNotFound { return status == errSecSuccess }
    attrs.merge(Self.query) { value, _ in value }
    return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
  }
}
