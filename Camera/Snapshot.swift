import ARKit
import CryptoKit

final class Snapshot {
  let id: String
  private let key = SymmetricKey(size: .bits256)
  private let client = URLSession(configuration: .ephemeral)
  private let worker = DispatchQueue(label: "chess.still", qos: .utility)
  private var transfer: Task<Void, Never>?

  var header: [String: String] {
    ["id": id, "key": key.withUnsafeBytes { Data($0).base64EncodedString() }]
  }

  init(_ id: String) {
    self.id = id
  }

  func cancel() {
    transfer?.cancel()
    client.invalidateAndCancel()
  }

  func send(_ frame: ARFrame, metadata: [String: Any], settings: Settings, pair: Pair,
            completion: @escaping (Bool) -> Void) {
    let buffer = frame.capturedImage
    transfer = Task(priority: .utility) {
      do {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
          worker.async {
            var parameters = settings.detector
            parameters["intrinsics"] = metadata["intrinsics"]
            parameters["time"] = frame.timestamp
            parameters["fastSearch"] = true
            var result = Detector().observe(buffer, settings: parameters)
            result.merge(metadata) { _, new in new }
            result["id"] = self.id
            let context = CIContext(options: [.cacheIntermediates: false, .priorityRequestLow: true])
            guard let jpeg = context.jpegRepresentation(
              of: CIImage(cvPixelBuffer: buffer), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
              options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.96]),
              var bytes = try? JSONSerialization.data(withJSONObject: result)
            else {
              continuation.resume(throwing: BoardError.invalid)
              return
            }
            bytes.append(10)
            bytes.append(jpeg)
            continuation.resume(returning: bytes)
          }
        }
        let size = 96000
        let count = (data.count + size - 1) / size
        guard count <= 256 else { throw BoardError.invalid }
        for i in 0..<count {
          try Task.checkCancellation()
          let part = data[i*size..<min((i+1)*size, data.count)]
          let aad = Data("\(id)/\(i)/\(count)".utf8)
          let box = try AES.GCM.seal(part, using: key, authenticating: aad)
          let message: [String: Any] = [
            "topic": "still-" + id, "event": "part",
            "payload": ["index": i, "count": count, "box": box.combined!.base64EncodedString()] as [String: Any],
          ]
          var request = URLRequest(url: URL(string: "https://\(pair.domain)/realtime/v1/api/broadcast")!)
          request.httpMethod = "POST"
          request.timeoutInterval = 6
          request.networkServiceType = .background
          request.setValue(pair.anon, forHTTPHeaderField: "apikey")
          if pair.anon.hasPrefix("eyJ") {
            request.setValue("Bearer " + pair.anon, forHTTPHeaderField: "Authorization")
          }
          request.setValue("application/json", forHTTPHeaderField: "Content-Type")
          request.httpBody = try JSONSerialization.data(withJSONObject: ["messages": [message]])
          for attempt in 0...2 {
            try Task.checkCancellation()
            if let (_, reply) = try? await client.data(for: request),
              let http = reply as? HTTPURLResponse, (200..<300).contains(http.statusCode) { break }
            if attempt == 2 { throw BoardError.invalid }
            try await Task.sleep(nanoseconds: 300_000_000)
          }
        }
        completion(true)
      } catch {
        completion(false)
      }
    }
  }
}
