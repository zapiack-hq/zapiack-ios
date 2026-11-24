import XCTest
import ZapiackCore
@testable import ZapiackRealtime

/// A line that tests drive: they push frames in as the server would, and read what the client sent.
final class FakeSocket: RealtimeSocket, @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var _sent: [[String: Any]] = []
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, Error>?
    private var closed = false

    init(url: URL) { self.url = url }

    var sent: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _sent }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    func send(_ text: String) async throws {
        lock.lock(); defer { lock.unlock() }
        if let o = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] { _sent.append(o) }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
            lock.lock()
            if !inbox.isEmpty { let next = inbox.removeFirst(); lock.unlock(); c.resume(returning: next); return }
            if closed { lock.unlock(); c.resume(throwing: URLError(.networkConnectionLost)); return }
            waiter = c
            lock.unlock()
        }
    }

    func close() { drop() }

    /// What the server does.
    func receive(_ frame: [String: Any]) {
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
        lock.lock()
        if let w = waiter { waiter = nil; lock.unlock(); w.resume(returning: text) } else { inbox.append(text); lock.unlock() }
    }

    func drop() {
        lock.lock()
        closed = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume(throwing: URLError(.networkConnectionLost))
    }
}

final class Rig: @unchecked Sendable {
    private let lock = NSLock()
    private var _sockets: [FakeSocket] = []
    private var _tokens: [String]
    private(set) var asked = 0
    var sockets: [FakeSocket] { lock.lock(); defer { lock.unlock() }; return _sockets }
    var last: FakeSocket { sockets.last! }

    init(tokens: [String] = ["tok-1", "tok-2", "tok-3", "tok-4"]) { _tokens = tokens }

    func client(heartbeat: TimeInterval = 25, ackTimeout: TimeInterval = 5) -> ZapiackRealtime {
        ZapiackRealtime(
            url: URL(string: "wss://rt.test")!,
            heartbeat: heartbeat,
            backoff: 0.02...0.05,
            ackTimeout: ackTimeout,
            socketFactory: { [self] url in
                let s = FakeSocket(url: url)
                lock.lock(); _sockets.append(s); lock.unlock()
                return s
            },
            getToken: { [self] in
                lock.lock(); defer { lock.unlock() }
                asked += 1
                guard !_tokens.isEmpty else { throw URLError(.cannotConnectToHost) }
                return _tokens.removeFirst()
            }
        )
    }

    /// Waits until `condition` holds, or fails the test.
    func until(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { XCTFail("Timed out waiting for: \(what)", file: file, line: line); return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Connects, and has the server say hello.
    func up(_ rt: ZapiackRealtime, id: String = "cn_1") async throws {
        let connecting = Task { try await rt.connect() }
        await until("a socket") { !self.sockets.isEmpty }
        last.receive(["op": "hello", "connId": id])
        try await connecting.value
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _v: [T] = []
    func add(_ x: T) { lock.lock(); _v.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return _v }
}

final class RealtimeTests: XCTestCase {
    func testConnectsWithTheTokenInTheAddressAndReportsState() async throws {
        let rig = Rig(tokens: ["a b/c"])
        let rt = rig.client()
        let states = Box<RealtimeState>()
        await rt.setOnState { states.add($0) }
        try await rig.up(rt, id: "cn_9")
        XCTAssertEqual(rig.last.url.absoluteString, "wss://rt.test/?token=a%20b/c")
        let state = await rt.state, id = await rt.connectionId
        XCTAssertEqual(state, .connected)
        XCTAssertEqual(id, "cn_9")
        XCTAssertEqual(states.all, [.connecting, .connected])
    }

    func testSubscribesWhenTheLineOpensAndDeliversMessages() async throws {
        let rig = Rig()
        let rt = rig.client()
        let got = Box<String>()
        // Subscribed before connecting: sent as soon as it can be.
        await rt.subscribe("chat:r1") { got.add("\($0.event):\($0.data)") }
        try await rig.up(rt)
        await rig.until("subscribe") { rig.last.sent.contains { $0["op"] as? String == "subscribe" && $0["channel"] as? String == "chat:r1" } }
        rig.last.receive(["op": "message", "msgId": "1-0", "ts": 1, "channel": "chat:r1", "event": "message", "data": ["hi": 1], "from": "u1"])
        rig.last.receive(["op": "message", "msgId": "1-1", "ts": 1, "channel": "other", "event": "message", "data": 0, "from": "u1"])
        await rig.until("the message") { got.all.count == 1 }
        XCTAssertEqual(got.all, ["message:object([\"hi\": ZapiackCore.JSONValue.number(1.0)])"])
    }

    func testPublishResolvesOnAckAndRejectsOnRefusal() async throws {
        let rig = Rig()
        let rt = rig.client()
        try await rig.up(rt)

        let ok = Task { try await rt.publish("c", data: .object(["a": .number(1)]), persist: true) }
        await rig.until("the publish") { rig.last.sent.contains { $0["op"] as? String == "publish" } }
        var frame = rig.last.sent.last { $0["op"] as? String == "publish" }!
        XCTAssertEqual(frame["persist"] as? Bool, true)
        rig.last.receive(["op": "ack", "ackId": frame["ackId"] as! String, "msgId": "9-0", "delivered": 3])
        let result = try await ok.value
        XCTAssertEqual(result, PublishResult(msgId: "9-0", delivered: 3))

        let refused = Task { try await rt.publish("c", data: .number(1)) }
        await rig.until("the second publish") { rig.last.sent.filter { $0["op"] as? String == "publish" }.count == 2 }
        frame = rig.last.sent.last { $0["op"] as? String == "publish" }!
        rig.last.receive(["op": "error", "code": 403, "message": "Not allowed to publish to c.", "ref": frame["ackId"] as! String])
        do { _ = try await refused.value; XCTFail("should have been refused") } catch let e as RealtimeError { XCTAssertEqual(e.code, 403) }
    }

    func testPublishGivesUpWhenNothingConfirms() async throws {
        let rig = Rig()
        let rt = rig.client(ackTimeout: 0.1)
        try await rig.up(rt)
        do { _ = try await rt.publish("c", data: .null); XCTFail("should have timed out") } catch let e as RealtimeError { XCTAssertTrue(e.message.contains("did not confirm")) }
    }

    func testReconnectsWithANewTokenAndResumesFromTheLastPersistedMessage() async throws {
        let rig = Rig()
        let rt = rig.client()
        let got = Box<String>()
        await rt.subscribe("c") { got.add("\($0.data):\($0.replayed)") }
        try await rig.up(rt)
        rig.last.receive(["op": "message", "msgId": "10-0", "ts": 1, "channel": "c", "event": "message", "data": "a", "persisted": true])
        rig.last.receive(["op": "message", "msgId": "11-0", "ts": 1, "channel": "c", "event": "message", "data": "b", "persisted": true])
        await rig.until("two messages") { got.all.count == 2 }

        rig.last.drop()
        await rig.until("a second socket") { rig.sockets.count == 2 }
        XCTAssertTrue(rig.sockets[1].url.absoluteString.contains("token=tok-2"))
        rig.sockets[1].receive(["op": "hello", "connId": "cn_2"])
        await rig.until("the resume") { rig.sockets[1].sent.contains { $0["resumeFrom"] as? String == "11-0" } }
        // The server replays one already seen and one new.
        rig.sockets[1].receive(["op": "message", "msgId": "11-0", "ts": 1, "channel": "c", "event": "message", "data": "b", "persisted": true, "replayed": true])
        rig.sockets[1].receive(["op": "message", "msgId": "12-0", "ts": 1, "channel": "c", "event": "message", "data": "c", "persisted": true, "replayed": true])
        await rig.until("the new one") { got.all.count == 3 }
        XCTAssertEqual(got.all, ["string(\"a\"):false", "string(\"b\"):false", "string(\"c\"):true"])
    }

    func testStopsForGoodWhenTheServerMarksARefusalFatal() async throws {
        let rig = Rig()
        let rt = rig.client()
        let connecting = Task { try await rt.connect() }
        await rig.until("a socket") { !rig.sockets.isEmpty }
        rig.last.receive(["op": "error", "code": 403, "message": "Realtime is not enabled for this project.", "fatal": true])
        try? await Task.sleep(nanoseconds: 30_000_000)
        rig.last.drop()
        do { try await connecting.value; XCTFail("should have been refused") } catch let e as RealtimeError { XCTAssertEqual(e.code, 403) }
        let state = await rt.state
        XCTAssertEqual(state, .closed)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(rig.sockets.count, 1)
    }

    func testHoldsSendsWhileReconnectingAndSendsThemInOrder() async throws {
        let rig = Rig()
        let rt = rig.client()
        try await rig.up(rt)
        let states = Box<RealtimeState>()
        await rt.setOnState { states.add($0) }
        rig.last.drop()
        // Only once the client has noticed the line is gone: a write in the instant before would go to a dead socket.
        await rig.until("the client to notice") { states.all.contains(.reconnecting) }
        await rt.publishWithoutAck("c", data: .string("one"))
        await rt.publishWithoutAck("c", data: .string("two"))
        await rig.until("a second socket") { rig.sockets.count == 2 }
        rig.sockets[1].receive(["op": "hello", "connId": "cn_2"])
        await rig.until("both sends") { rig.sockets[1].sent.filter { $0["op"] as? String == "publish" }.count == 2 }
        XCTAssertEqual(rig.sockets[1].sent.filter { $0["op"] as? String == "publish" }.map { $0["data"] as? String }, ["one", "two"])
    }

    func testDisconnectRejectsWhatWasWaiting() async throws {
        let rig = Rig()
        let rt = rig.client()
        try await rig.up(rt)
        let waiting = Task { try await rt.publish("c", data: .null) }
        await rig.until("the publish") { rig.last.sent.contains { $0["op"] as? String == "publish" } }
        await rt.disconnect()
        do { _ = try await waiting.value; XCTFail("should have been rejected") } catch let e as RealtimeError { XCTAssertEqual(e.message, "Disconnected.") }
        let state = await rt.state
        XCTAssertEqual(state, .closed)
    }

    func testKeepsPresenceAndSignalsOneConnection() async throws {
        let rig = Rig()
        let rt = rig.client()
        try await rig.up(rt)
        await rt.subscribe("c") { _ in }
        let events = Box<String>()
        await rt.onPresence("c") { action, m in events.add("\(action):\(m.user ?? "-")") }
        rig.last.receive(["op": "presence.members", "channel": "c", "members": [["connId": "cn_a", "user": "ann", "data": NSNull(), "at": 1]]])
        rig.last.receive(["op": "message", "msgId": "2-0", "ts": 2, "channel": "c", "event": "presence.enter", "data": ["connId": "cn_b", "user": "bob", "data": 1], "from": "cn_b"])
        await rig.until("bob") { events.all.count == 1 }
        var users = await rt.presentMembers(in: "c").map { $0.user }
        XCTAssertEqual(users, ["ann", "bob"])
        rig.last.receive(["op": "message", "msgId": "3-0", "ts": 3, "channel": "c", "event": "presence.leave", "data": ["connId": "cn_a", "user": "ann", "data": NSNull()], "from": "cn_a"])
        await rig.until("ann leaves") { events.all.count == 2 }
        users = await rt.presentMembers(in: "c").map { $0.user }
        XCTAssertEqual(users, ["bob"])
        XCTAssertEqual(events.all, ["enter:bob", "leave:ann"])

        await rt.signal("c", to: "cn_x", event: "offer", data: .object(["sdp": .string("v=0")]))
        await rig.until("the signal") { rig.last.sent.contains { $0["op"] as? String == "signal" } }
        let signal = rig.last.sent.last { $0["op"] as? String == "signal" }!
        XCTAssertEqual(signal["to"] as? String, "cn_x")
    }

    func testGivesUpOnASilentLine() async throws {
        let rig = Rig()
        let rt = rig.client(heartbeat: 0.05)
        try await rig.up(rt)
        // Nothing is heard for more than two beats: the line is closed and a new one opened.
        await rig.until("a second socket", timeout: 3) { rig.sockets.count == 2 }
        XCTAssertTrue(rig.sockets[0].isClosed)
        XCTAssertTrue(rig.sockets[0].sent.contains { $0["op"] as? String == "ping" })
    }

    func testMessageIdsAreOrderedByTimeThenSequence() {
        XCTAssertTrue(ZapiackRealtime.isAfter("11-0", "10-5"))
        XCTAssertTrue(ZapiackRealtime.isAfter("10-2", "10-1"))
        XCTAssertFalse(ZapiackRealtime.isAfter("10-1", "10-1"))
        XCTAssertFalse(ZapiackRealtime.isAfter("9-9", "10-0"))
    }
}
