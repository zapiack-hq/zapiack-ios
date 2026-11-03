import Foundation
@testable import ZapiackCore

final class FakeTransport: HTTPTransport {
    var requests: [URLRequest] = []
    var responses: [(status: Int, body: String)] = []
    var failWithError = false
    private let lock = NSLock()

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        if failWithError { throw URLError(.notConnectedToInternet) }
        let next = responses.isEmpty ? (status: 200, body: "{\"accepted\":1,\"ignored\":0,\"rejected\":[]}") : responses.removeFirst()
        let http = HTTPURLResponse(url: request.url!, statusCode: next.status, httpVersion: nil, headerFields: nil)!
        return (Data(next.body.utf8), http)
    }

    func bodies() -> [[String: Any]] {
        requests.compactMap { $0.httpBody }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("zapiack-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

let config = ZapiackConfig(appKey: "pk_test_123", baseUrl: URL(string: "https://api.example.test/v1")!, installationId: "install-1")

/// The shape the service sends for an iOS push with a picture, buttons and tracking.
let apnsUserInfo: [AnyHashable: Any] = [
    "aps": ["alert": ["title": "Order shipped", "body": "On its way"], "mutable-content": 1, "category": "zapiack-actions"],
    "orderId": "ord_789",
    "zapiack": [
        "m": "msg_1", "d": "del_1", "l": "myshop://orders/ord_789", "i": "https://cdn.example.test/p.jpg", "e": "order_opened",
        "t": ["w": 45, "s": true],
        "a": [["id": "track", "title": "Track", "event": "track_clicked", "link": "myshop://orders/ord_789/track"]],
    ] as [String: Any],
]
