import XCTest
import ZapiackCore
@testable import ZapiackRealtime

/// The client against a real gateway, over a real URLSession WebSocket. Runs only when RT_INTEROP names the gateway
/// (for example `RT_INTEROP=localhost:3015,localhost:3016` = gateway, then the address of the server that mints tokens).
final class InteropTests: XCTestCase {
    private var spec: [String]? { ProcessInfo.processInfo.environment["RT_INTEROP"]?.split(separator: ",").map(String.init) }

    private func client(_ query: String) -> ZapiackRealtime {
        let tokenURL = URL(string: "http://\(spec![1])/?\(query)")!
        return ZapiackRealtime(url: URL(string: "ws://\(spec![0])")!, backoff: 0.05...0.2, getToken: {
            let (data, _) = try await URLSession.shared.data(from: tokenURL)
            return String(decoding: data, as: UTF8.self)
        })
    }

    private func until(_ what: String, timeout: TimeInterval = 4, _ cond: () async -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !(await cond()) {
            if Date() > end { XCTFail("Timed out waiting for: \(what)"); return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testTalksToTheRealGateway() async throws {
        try XCTSkipIf(spec == nil, "set RT_INTEROP to run against a gateway")
        let ch = "chat:interop-swift-\(UInt32.random(in: 0...UInt32.max))"
        let a = client("user=alice"), b = client("user=bob")
        let bGot = Box<RealtimeMessage>()

        try await a.connect()
        let aId = await a.connectionId
        XCTAssertTrue(aId?.hasPrefix("cn_") == true)
        await a.subscribe(ch) { _ in }
        try await b.connect()
        let stopB = await b.subscribe(ch) { bGot.add($0) }
        try await Task.sleep(nanoseconds: 150_000_000)

        let r = try await a.publish(ch, data: .object(["text": .string("hello"), "n": .number(1)]), persist: true)
        XCTAssertEqual(r.delivered, 2)
        await until("bob receives") { bGot.all.count == 1 }
        XCTAssertEqual(bGot.all.first?.from, "alice")
        XCTAssertEqual(bGot.all.first?.event, "message")

        // Resume: bob goes away, alice publishes twice, bob returns asking from the last id he saw.
        let lastSeen = bGot.all[0].msgId
        stopB.cancel()
        await b.disconnect()
        _ = try await a.publish(ch, data: .object(["n": .number(2)]), persist: true)
        _ = try await a.publish(ch, data: .object(["n": .number(3)]), persist: true)
        let b2 = client("user=bob")
        let got2 = Box<RealtimeMessage>()
        try await b2.connect()
        await b2.subscribe(ch, resumeFrom: lastSeen) { got2.add($0) }
        await until("replay") { got2.all.count == 2 }
        XCTAssertEqual(got2.all.map { $0.data }, [.object(["n": .number(2)]), .object(["n": .number(3)])])
        XCTAssertTrue(got2.all.allSatisfy { $0.replayed })

        // Presence and signal.
        let events = Box<String>()
        await b2.onPresence(ch) { action, m in events.add("\(action):\(m.user ?? "-")") }
        await a.enterPresence(ch, data: .object(["name": .string("Alice")]))
        await until("presence") { !events.all.isEmpty }
        XCTAssertEqual(events.all.first, "enter:alice")
        let sig = Box<RealtimeMessage>()
        await b2.subscribe(ch) { if $0.event == "offer" { sig.add($0) } }
        try await Task.sleep(nanoseconds: 100_000_000)
        let b2Id = await b2.connectionId!
        await a.signal(ch, to: b2Id, event: "offer", data: .object(["sdp": .string("v=0")]))
        await until("signal") { sig.all.count == 1 }

        // Refusals.
        do { _ = try await a.publish("admin:x", data: .number(1)); XCTFail("should be refused") } catch let e as RealtimeError { XCTAssertEqual(e.code, 403) }
        let off = client("off=1")
        do { try await off.connect(); XCTFail("should be refused") } catch let e as RealtimeError { XCTAssertEqual(e.code, 403) }
        let offState = await off.state
        XCTAssertEqual(offState, .closed)

        await a.disconnect()
        await b2.disconnect()
    }
}
