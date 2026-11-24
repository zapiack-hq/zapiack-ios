import XCTest
import ZapiackCore
import ZapiackRealtime
@testable import ZapiackCalls

// The call itself: joining, sending, receiving, muting, the room changing, the network changing. The negotiation underneath is the real
// one, fed the real SDP and router data from the golden file; only the network and the engine are faked.

final class FakeSignal: CallSignal, @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [(String, JObj)] = []
    var answers: [String: (JObj) throws -> JObj] = [:]
    private var roomHandler: (@Sendable (RealtimeMessage) -> Void)?
    private var stateHandler: (@Sendable (RealtimeState) -> Void)?
    private(set) var disconnected = false
    var asked: [(String, JObj)] { lock.lock(); defer { lock.unlock() }; return _asked }
    var methods: [String] { asked.map { $0.0 } }

    func connect() async throws {}
    func disconnect() async { disconnected = true }
    func request(_ method: String, _ data: JObj) async throws -> JObj {
        lock.lock(); _asked.append((method, data)); lock.unlock()
        return try answers[method]?(data) ?? JObj()
    }
    func subscribe(_ channel: String, _ handler: @escaping @Sendable (RealtimeMessage) -> Void) async -> RealtimeSubscription { roomHandler = handler; return RealtimeSubscription {} }
    func addStateListener(_ fn: @escaping @Sendable (RealtimeState) -> Void) async -> RealtimeSubscription { stateHandler = fn; return RealtimeSubscription {} }

    func room(_ event: String, _ data: [String: Any]) {
        let value = toJSONValue(toJ(data))
        roomHandler?(RealtimeMessage(msgId: "m", ts: 0, channel: "call:room-1", event: event, data: value, from: nil, replayed: false))
    }
    func line(_ s: RealtimeState) { stateHandler?(s) }
}

final class FakeMedia: CallMedia, @unchecked Sendable {
    var tracks: [FakeTrack] = []
    var calls: [String] = []
    func microphone() async throws -> MediaTrack { let t = FakeTrack("audio"); tracks.append(t); return t }
    func camera(front: Bool) async throws -> MediaTrack { calls.append("camera:\(front ? "front" : "back")"); let t = FakeTrack("video"); tracks.append(t); return t }
    func screen() async throws -> MediaTrack { let t = FakeTrack("video", id: "track-screen"); tracks.append(t); return t }
    func setSpeaker(_ on: Bool) { calls.append("speaker:\(on)") }
    func switchCamera(_ track: MediaTrack) { calls.append("switch:\(track.id)") }
}

final class Seen<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _v: [T] = []
    func add(_ x: T) { lock.lock(); _v.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return _v }
}

struct Rig {
    let signal = FakeSignal()
    let media = FakeMedia()
    let factory: FakeFactory
    let call: ZapiackCall

    init(join: [String: Any] = [:], grace: TimeInterval = 0.02, resync: TimeInterval = 0) {
        let g = golden()
        let recv = g.obj("recv")!, send = g.obj("send")!
        let signal = self.signal
        var n = 0
        let base: () -> JObj = {
            let j = toJ(["roomId": "room-1", "identity": "me", "iceServers": [Any](), "role": "speaker", "peers": [Any]()]) as! JObj
            j["routerRtpCapabilities"] = g["routerRtpCapabilities"]
            for (k, v) in join { j[k] = toJ(v) }
            return j
        }
        signal.answers["media.join"] = { _ in base() }
        signal.answers["media.createTransport"] = { d in
            n += 1
            let p = (d.str("direction") == "send" ? send : recv).obj("transportParams")!.deepCopy()
            p["id"] = "t\(n)"
            return p
        }
        signal.answers["media.produce"] = { _ in n += 1; let o = JObj(); o["id"] = "p\(n)"; return o }
        let consumers = recv.objs("consumers")
        signal.answers["media.consume"] = { d in
            let audio = (d.str("producerId") ?? "").contains("a")
            let c = consumers[audio ? 0 : 1]
            return JObj([("id", c["id"]), ("producerId", d["producerId"]), ("kind", c["kind"]), ("source", audio ? "audio" : "video"), ("identity", "ada"), ("rtpParameters", c["rtpParameters"])])
        }
        signal.answers["media.restartIce"] = { _ in JObj([("iceParameters", g.obj("restart")!["iceParameters"])]) }
        var by: [String: String] = [:]
        for k in ["a", "v", "av", "va", "avv", "vv", "ava"] { by[k] = g.obj("sdps")!.str(k)! }
        factory = FakeFactory(native: g.obj("sdps")!.str("native")!, answers: [recv.str("answerSdp")!], offerBySequence: by)
        call = ZapiackCall(signal: signal, factory: factory, media: media, disconnectedGrace: grace, resyncEvery: resync)
    }
}

func ada() -> [String: Any] {
    ["identity": "ada", "role": "host", "producers": [["id": "p-a", "kind": "audio", "paused": false], ["id": "p-v", "kind": "video", "paused": false]]]
}

func until(_ what: String, timeout: TimeInterval = 5, _ cond: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    let end = Date().addingTimeInterval(timeout)
    while !(await cond()) {
        if Date() > end { XCTFail("Timed out waiting for: \(what)", file: file, line: line); return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

final class ZapiackCallTests: XCTestCase {
    func testJoinsLoadsTheDeviceListensToTheRoomAndJoinsAgain() async throws {
        let r = Rig()
        let out = try await r.call.join()
        XCTAssertEqual(out.role, .speaker)
        XCTAssertEqual(out.roomId, "room-1")
        XCTAssertEqual(r.signal.methods, ["media.join", "media.join"])
        let s = await r.call.state
        XCTAssertEqual(s, .joined)
    }

    func testReceivesWhatOthersAreAlreadySending() async throws {
        let r = Rig(join: ["peers": [ada()]])
        let tracks = Seen<String>(), peers = Seen<String>()
        await r.call.onTrack { tracks.add("\($0.identity):\($0.source.rawValue)") }
        await r.call.onPeerJoined { peers.add($0.identity) }
        try await r.call.join()
        await until("two tracks") { tracks.all.count == 2 }
        XCTAssertEqual(peers.all, ["ada"])
        XCTAssertEqual(tracks.all.sorted(), ["ada:audio", "ada:video"])
        XCTAssertEqual(r.signal.methods.filter { $0 == "media.createTransport" }.count, 1)
        XCTAssertTrue(r.signal.methods.contains("media.resumeConsumer"))
    }

    func testAJoinThatIsRefusedClosesEverything() async {
        let r = Rig()
        r.signal.answers["media.join"] = { _ in throw CallError("This token is not for a call.", reason: "forbidden") }
        do { _ = try await r.call.join(); XCTFail("should have thrown") } catch let e as CallError { XCTAssertEqual(e.reason, "forbidden") } catch { XCTFail("\(error)") }
        let s = await r.call.state
        XCTAssertEqual(s, .closed)
        XCTAssertTrue(r.signal.disconnected)
    }

    func testTheMicrophoneMakesASendTransportConnectsItOnceAndTellsTheServer() async throws {
        let r = Rig()
        try await r.call.join()
        try await r.call.enableMicrophone()
        let sending = await r.call.sending
        XCTAssertEqual(sending, [.audio])
        let produce = r.signal.asked.first { $0.0 == "media.produce" }!.1
        XCTAssertEqual(produce.str("kind"), "audio")
        XCTAssertEqual(produce.obj("rtpParameters")?.str("mid"), "0")
        XCTAssertEqual(r.signal.methods.filter { $0 == "media.connectTransport" }.count, 1)
    }

    func testACameraAfterTheMicrophoneSharesTheTransport() async throws {
        let r = Rig()
        try await r.call.join()
        try await r.call.enableMicrophone()
        try await r.call.enableCamera()
        let sending = await r.call.sending
        XCTAssertEqual(Set(sending), [.audio, .video])
        XCTAssertEqual(r.signal.methods.filter { $0 == "media.createTransport" }.count, 1)
        XCTAssertEqual(r.signal.methods.filter { $0 == "media.connectTransport" }.count, 1)
    }

    func testAListenerMayReceiveButNeverSend() async throws {
        let r = Rig(join: ["role": "listener"])
        try await r.call.join()
        do { try await r.call.enableMicrophone(); XCTFail("should have thrown") } catch let e as CallError { XCTAssertEqual(e.reason, "forbidden") }
        let sending = await r.call.sending
        XCTAssertTrue(sending.isEmpty)
    }

    func testMutingSendsNothingAndTellsTheServer() async throws {
        let r = Rig()
        try await r.call.join()
        let t = try await r.call.enableMicrophone()
        try await r.call.setMuted(.audio, true)
        XCTAssertFalse(t.isEnabled)
        let muted = await r.call.isMuted(.audio)
        XCTAssertTrue(muted)
        XCTAssertTrue(r.signal.methods.contains("media.pauseProducer"))
        try await r.call.setMuted(.audio, false)
        XCTAssertTrue(t.isEnabled)
        XCTAssertTrue(r.signal.methods.contains("media.resumeProducer"))
    }

    func testStoppingATrackClosesItAndLetsGoOfTheDevice() async throws {
        let r = Rig()
        try await r.call.join()
        let t = try await r.call.enableCamera() as! FakeTrack
        try await r.call.stop(.video)
        XCTAssertTrue(t.stopped)
        XCTAssertTrue(r.signal.methods.contains("media.closeProducer"))
    }

    func testAPersonArrivingTheirTrackAndLeavingEverythingGoesWithThem() async throws {
        let r = Rig()
        let log = Seen<String>()
        await r.call.onPeerJoined { log.add("+\($0.identity)") }
        await r.call.onTrack { log.add("track:\($0.source.rawValue)") }
        await r.call.onTrackEnded { log.add("ended:\($0.source.rawValue)") }
        await r.call.onPeerLeft { log.add("-\($0)") }
        try await r.call.join()
        r.signal.room("peerJoined", ["identity": "ada", "role": "host"])
        r.signal.room("newProducer", ["identity": "ada", "producerId": "p-a", "kind": "audio"])
        await until("the track") { log.all.contains("track:audio") }
        r.signal.room("peerLeft", ["identity": "ada"])
        await until("the leaving") { log.all.contains("-ada") }
        XCTAssertEqual(log.all, ["+ada", "track:audio", "ended:audio", "-ada"])
    }

    func testTheRoomBeingEndedClosesTheCall() async throws {
        let r = Rig()
        let ended = Seen<String>()
        await r.call.onEnded { ended.add($0) }
        try await r.call.join()
        try await r.call.enableMicrophone()
        r.signal.room("roomEnded", ["reason": "ended_by_host"])
        await until("the end") { !ended.all.isEmpty }
        XCTAssertEqual(ended.all, ["ended_by_host"])
        XCTAssertTrue(r.signal.disconnected)
        XCTAssertTrue(r.media.tracks[0].stopped)
    }

    func testOpensTheFrontCameraAndSwitching() async throws {
        let r = Rig()
        try await r.call.join()
        try await r.call.enableCamera()
        XCTAssertEqual(r.media.calls, ["camera:front"])
        try await r.call.switchCamera()
        XCTAssertEqual(r.media.calls.last, "switch:track-video")
        try await r.call.stop(.video)
        try await r.call.enableCamera()
        XCTAssertEqual(r.media.calls.last, "camera:back")
    }

    func testAPathThatStaysDisconnectedIsRestartedAndOneThatComesBackIsLeftAlone() async throws {
        let r = Rig()
        try await r.call.join()
        try await r.call.enableMicrophone()
        let link = r.factory.links[0]
        link.onConnectionState?("disconnected")
        link.onConnectionState?("connected")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(r.signal.methods.contains("media.restartIce"))
        link.onConnectionState?("disconnected")
        await until("the restart") { r.signal.methods.contains("media.restartIce") }
        await until("the new offer") { link.log.contains { $0.op == "createOffer" && $0.type == "restart" } }
    }

    func testAfterAReconnectItTakesItsPlaceAgainAndSeesWhoIsHereNow() async throws {
        let r = Rig()
        let log = Seen<String>()
        await r.call.onPeerJoined { log.add("+\($0.identity)") }
        try await r.call.join()
        try await r.call.enableMicrophone()
        r.signal.line(.reconnecting)
        await until("reconnecting") { await r.call.state == .reconnecting }
        let g = golden()
        r.signal.answers["media.join"] = { _ in
            let j = toJ(["roomId": "room-1", "identity": "me", "iceServers": [Any](), "role": "speaker", "peers": [["identity": "bola", "role": "speaker", "producers": [Any]()]]]) as! JObj
            j["routerRtpCapabilities"] = g["routerRtpCapabilities"]
            return j
        }
        r.signal.line(.connected)
        await until("joined again") { await r.call.state == .joined && log.all.contains("+bola") }
        XCTAssertTrue(r.signal.methods.contains("media.restartIce"))
    }

    func testTheServerNoLongerHavingThisPersonEndsTheCall() async throws {
        let r = Rig()
        let ended = Seen<String>()
        await r.call.onEnded { ended.add($0) }
        try await r.call.join()
        r.signal.line(.reconnecting)
        await until("reconnecting") { await r.call.state == .reconnecting }
        r.signal.answers["media.join"] = { _ in throw CallError("gone", reason: "no_route") }
        r.signal.line(.connected)
        await until("the end") { !ended.all.isEmpty }
        XCTAssertEqual(ended.all, ["no_route"])
    }

    func testLeavingTellsTheServerAndReleasesEverythingAndTwiceDoesNothing() async throws {
        let r = Rig()
        await r.call.leave()
        try await r.call.join()
        let t = try await r.call.enableMicrophone() as! FakeTrack
        await r.call.leave()
        await r.call.leave()
        XCTAssertEqual(r.signal.methods.filter { $0 == "media.leave" }.count, 1)
        XCTAssertTrue(t.stopped)
        XCTAssertTrue(r.signal.disconnected)
        XCTAssertTrue(r.factory.links.allSatisfy { $0.closed })
    }

    func testStatsAddUpWhatIsArrivingPerTrack() async throws {
        let r = Rig(join: ["peers": [ada()]])
        try await r.call.join()
        await until("both tracks") { await r.call.stats().count == 2 }
        let stats = await r.call.stats()
        XCTAssertEqual(Set(stats.map { $0.source }), [.audio, .video])
        XCTAssertTrue(stats.allSatisfy { $0.bytesReceived == 5000 })
    }

    // MARK: catching up on events that never arrived

    private func joinWith(_ peers: [[String: Any]]) -> JObj {
        let g = golden()
        let j = toJ(["roomId": "room-1", "identity": "me", "iceServers": [Any](), "role": "speaker", "peers": peers]) as! JObj
        j["routerRtpCapabilities"] = g["routerRtpCapabilities"]
        return j
    }

    func testFindsAPersonAndTheirTrackThatTheRoomEventsNeverToldItAbout() async throws {
        let r = Rig(resync: 0.02)
        let log = Seen<String>()
        await r.call.onPeerJoined { log.add("+\($0.identity)") }
        await r.call.onTrack { log.add("track:\($0.source.rawValue)") }
        try await r.call.join()
        let joinWith = self.joinWith
        r.signal.answers["media.join"] = { _ in joinWith([["identity": "ada", "role": "host", "producers": [["id": "p-a", "kind": "audio", "paused": false]]]]) }
        await until("the catch-up") { log.all.count >= 2 }
        XCTAssertEqual(log.all, ["+ada", "track:audio"])
        await r.call.leave()
    }

    func testNoticesThatSomeoneHasGoneWithoutHearingAboutIt() async throws {
        let r = Rig(join: ["peers": [ada()]], resync: 0.02)
        let log = Seen<String>()
        await r.call.onPeerLeft { log.add("-\($0)") }
        await r.call.onTrackEnded { log.add("ended:\($0.source.rawValue)") }
        try await r.call.join()
        await until("the tracks") { await r.call.stats().count == 2 }
        let joinWith = self.joinWith
        r.signal.answers["media.join"] = { _ in joinWith([]) }
        await until("the catch-up") { log.all.count >= 3 }
        XCTAssertEqual(Set(log.all), ["-ada", "ended:audio", "ended:video"])
        await r.call.leave()
    }

    func testStopsAskingOnceLeftIsNotEndedByAFailedQuestionAndCanBeTurnedOff() async throws {
        let r = Rig(resync: 0.02)
        try await r.call.join()
        r.signal.answers["media.join"] = { _ in throw CallError("busy", reason: "internal") }
        try await Task.sleep(nanoseconds: 120_000_000)
        let s = await r.call.state
        XCTAssertEqual(s, .joined)
        await r.call.leave()
        let asked = r.signal.methods.filter { $0 == "media.join" }.count
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(r.signal.methods.filter { $0 == "media.join" }.count, asked)

        let off = Rig()
        try await off.call.join()
        let before = off.signal.methods.filter { $0 == "media.join" }.count
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(off.signal.methods.filter { $0 == "media.join" }.count, before)
        await off.call.leave()
    }
}
