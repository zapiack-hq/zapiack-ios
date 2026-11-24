import XCTest
import ZapiackCore
@testable import ZapiackRealtime

/// Asking a service something over the line: the way a call client talks to the media server.
final class RequestTests: XCTestCase {
    func testSendsAnRpcFrameAndCompletesWithTheAnswer() async throws {
        let rig = Rig(); let rt = rig.client(); try await rig.up(rt)
        let answer = Task { try await rt.request("media.join", data: .object(["a": .number(1)])) }
        await rig.until("the frame") { rig.last.sent.contains { $0["op"] as? String == "rpc" } }
        let frame = rig.last.sent.first { $0["op"] as? String == "rpc" }!
        XCTAssertEqual(frame["method"] as? String, "media.join")
        rig.last.receive(["op": "rpc.result", "correlationId": frame["correlationId"]!, "data": ["roomId": "r1"]])
        let value = try await answer.value
        XCTAssertEqual(value, .object(["roomId": .string("r1")]))
        await rt.disconnect()
    }

    func testARefusalThrowsWithTheServicesWordForIt() async throws {
        let rig = Rig(); let rt = rig.client(); try await rig.up(rt)
        let answer = Task { try await rt.request("media.produce") }
        await rig.until("the frame") { rig.last.sent.contains { $0["op"] as? String == "rpc" } }
        let frame = rig.last.sent.first { $0["op"] as? String == "rpc" }!
        rig.last.receive(["op": "rpc.error", "correlationId": frame["correlationId"]!, "code": "forbidden", "message": "You can only listen."])
        do { _ = try await answer.value; XCTFail("should have thrown") } catch let e as RealtimeError {
            XCTAssertEqual(e.reason, "forbidden")
            XCTAssertEqual(e.message, "You can only listen.")
        }
        await rt.disconnect()
    }

    func testIsNeverQueuedSoWithNoLineItFailsAtOnce() async {
        let rt = Rig().client()
        do { _ = try await rt.request("media.join"); XCTFail("should have thrown") } catch let e as RealtimeError { XCTAssertEqual(e.reason, "no_route") } catch { XCTFail("\(error)") }
    }

    func testTwoAnswersThatCrossAreMatchedToTheRightAsker() async throws {
        let rig = Rig(); let rt = rig.client(); try await rig.up(rt)
        let a = Task { try await rt.request("one") }
        await rig.until("the first frame") { rig.last.sent.filter { $0["op"] as? String == "rpc" }.count == 1 }
        let b = Task { try await rt.request("two") }
        await rig.until("both frames") { rig.last.sent.filter { $0["op"] as? String == "rpc" }.count == 2 }
        let frames = rig.last.sent.filter { $0["op"] as? String == "rpc" }
        rig.last.receive(["op": "rpc.result", "correlationId": frames[1]["correlationId"]!, "data": ["n": 2]])
        rig.last.receive(["op": "rpc.result", "correlationId": frames[0]["correlationId"]!, "data": ["n": 1]])
        let av = try await a.value, bv = try await b.value
        XCTAssertEqual(av, .object(["n": .number(1)]))
        XCTAssertEqual(bv, .object(["n": .number(2)]))
        await rt.disconnect()
    }

    func testTheLineDroppingFailsWhatIsWaiting() async throws {
        let rig = Rig(); let rt = rig.client(); try await rig.up(rt)
        let answer = Task { try await rt.request("media.join") }
        await rig.until("the frame") { rig.last.sent.contains { $0["op"] as? String == "rpc" } }
        rig.last.drop()
        do { _ = try await answer.value; XCTFail("should have thrown") } catch let e as RealtimeError { XCTAssertEqual(e.reason, "no_route") }
        await rt.disconnect()
    }

    func testGivesUpWhenTheServerNeverAnswers() async throws {
        let rig = Rig(); let rt = rig.client(ackTimeout: 0.05); try await rig.up(rt)
        do { _ = try await rt.request("media.join"); XCTFail("should have thrown") } catch let e as RealtimeError { XCTAssertEqual(e.reason, "timeout") }
        await rt.disconnect()
    }

    func testAStateListenerHearsStateChanges() async throws {
        let rig = Rig(); let rt = rig.client()
        let seen = Box<RealtimeState>()
        _ = await rt.addStateListener { seen.add($0) }
        try await rig.up(rt)
        await rig.until("connected") { seen.all.contains(.connected) }
        await rt.disconnect()
    }
}
