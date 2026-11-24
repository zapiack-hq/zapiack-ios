import XCTest
@testable import ZapiackCalls

// The Swift client against the JavaScript one. `mediasoup_golden.json` holds what the real mediasoup-client computed for the capabilities
// of a real mediasoup router and the SDP of a real Chrome (see tool/golden in the Flutter package). The same inputs go into this port and
// the answers must be identical. One thing differs on purpose: an `a=fmtp` line lists its parameters in the order the objects were built,
// and Swift reads JSON objects with their keys sorted, so those lines are compared parameter by parameter.

func golden() -> JObj {
    let url = Bundle.module.url(forResource: "mediasoup_golden", withExtension: "json")!
    return toJ(try! JSONSerialization.jsonObject(with: Data(contentsOf: url))) as! JObj
}

/// Compares two SDPs line by line, so a failure names the first line that differs.
func assertSdp(_ expected: Any?, _ actual: String, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    func norm(_ l: String) -> String {
        guard l.hasPrefix("a=fmtp:"), let space = l.firstIndex(of: " ") else { return l }
        return String(l[...space]) + l[l.index(after: space)...].split(separator: ";").sorted().joined(separator: ";")
    }
    let e = (expected as! String).components(separatedBy: "\r\n").map(norm)
    let a = actual.components(separatedBy: "\r\n").map(norm)
    for i in 0..<max(e.count, a.count) {
        XCTAssertEqual(i < e.count ? e[i] : nil, i < a.count ? a[i] : nil, "\(message): line \(i + 1)", file: file, line: line)
        if (i < e.count ? e[i] : nil) != (i < a.count ? a[i] : nil) { return }
    }
}

func assertSame(_ a: Any?, _ b: Any?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(sameJSON(a, b), "\(message)\nexpected: \(String(data: try! JSONSerialization.data(withJSONObject: fromJ(a), options: [.sortedKeys, .fragmentsAllowed]), encoding: .utf8)!)\n  actual: \(String(data: try! JSONSerialization.data(withJSONObject: fromJ(b), options: [.sortedKeys, .fragmentsAllowed]), encoding: .utf8)!)", file: file, line: line)
}

final class MediasoupGoldenTests: XCTestCase {
    let g = golden()
    func sdp(_ n: String) -> String { g.obj("sdps")!.str(n)! }

    func testReadsTheNativeCapabilitiesOutOfARealChromeOffer() throws {
        assertSame(g["nativeCaps"], try localRtpCapabilities(parseSdp(sdp("native"))))
    }

    func testMatchesThemAgainstTheRouterInTheRoutersOrder() {
        assertSame(g["extended"], getExtendedRtpCapabilities((g["nativeCaps"] as! JObj).deepCopy(), g.obj("routerRtpCapabilities")!.deepCopy()))
    }

    func testSaysWhatThisPhoneCanReceive() {
        let ext = getExtendedRtpCapabilities((g["nativeCaps"] as! JObj).deepCopy(), g.obj("routerRtpCapabilities")!.deepCopy())
        assertSame(g["recvCaps"], getRecvRtpCapabilities(ext))
    }

    private func sendHandler(_ link: FakeLink, connects: Box<[JObj]>) -> Handler {
        let tp = g.obj("send")!.obj("transportParams")!
        return Handler(direction: "send", iceParameters: tp.obj("iceParameters")!.deepCopy(), iceCandidates: tp.list("iceCandidates")!.deepCopy(), dtlsParameters: tp.obj("dtlsParameters")!.deepCopy(), link: link,
                       getSendExtendedRtpCapabilities: { [g] native in getExtendedRtpCapabilities(native, g.obj("routerRtpCapabilities")!.deepCopy()) },
                       onConnect: { connects.value.append($0) })
    }

    func testEverySendStepProducesTheSameParametersAndRemoteSdp() async throws {
        let steps = g.obj("send")!.objs("steps")
        let link = FakeLink(offers: steps.map { $0.str("offerSdp")! })
        let connects = Box<[JObj]>([])
        let h = sendHandler(link, connects: connects)
        for step in steps {
            let kind = step.str("kind")!
            let r = try await h.send(track: FakeTrack(kind), streamId: "stream-1", maxBitrate: nil, codecOptions: step.obj("codecOptions")?.deepCopy())
            assertSame(step["expectParams"], r.rtpParameters, "\(kind) parameters")
            assertSdp(step["expectRemoteSdp"], link.log.last { $0.op == "setRemote" && $0.type == "answer" }!.sdp, "\(kind) remote SDP")
        }
        assertSame(JList([g.obj("send")!["dtlsParameters"]!]), JList(connects.value), "the transport connects once, with the engine's DTLS parameters")
    }

    func testRestartingIceSwapsInTheNewCredentials() async throws {
        let steps = g.obj("send")!.objs("steps")
        let link = FakeLink(offers: steps.map { $0.str("offerSdp")! })
        let h = sendHandler(link, connects: Box([]))
        for step in steps { _ = try await h.send(track: FakeTrack(step.str("kind")!), streamId: "stream-1", maxBitrate: nil, codecOptions: step.obj("codecOptions")?.deepCopy()) }
        try await h.restartIce(g.obj("restart")!.obj("iceParameters")!.deepCopy())
        assertSdp(g.obj("restart")!["expectRemoteSdp"], link.log.last!.sdp, "after restarting ICE")
        XCTAssertEqual(link.log.last { $0.op == "createOffer" }!.type, "restart")
    }

    private func recvHandler(_ link: FakeLink, connects: Box<[JObj]>) -> Handler {
        let tp = g.obj("recv")!.obj("transportParams")!
        return Handler(direction: "recv", iceParameters: tp.obj("iceParameters")!.deepCopy(), iceCandidates: tp.list("iceCandidates")!.deepCopy(), dtlsParameters: tp.obj("dtlsParameters")!.deepCopy(), link: link,
                       getSendExtendedRtpCapabilities: { _ in fatalError("a receiving transport never sends") }, onConnect: { connects.value.append($0) })
    }

    func testDescribesEachTrackTheServerWillSend() async throws {
        let recv = g.obj("recv")!
        let link = FakeLink(answers: [recv.str("answerSdp")!])
        let h = recvHandler(link, connects: Box([]))
        let steps = recv.objs("steps")
        for (i, k) in recv.objs("consumers").enumerated() {
            let out = try await h.receive([ReceiveItem(trackId: k.str("id")!, kind: k.str("kind")!, rtpParameters: k.obj("rtpParameters")!.deepCopy())])
            XCTAssertEqual(out[0].localId, steps[i].str("mid"))
            assertSdp(steps[i]["expectRemoteOffer"], link.log.last { $0.op == "setRemote" && $0.type == "offer" }!.sdp, "offer for consumer \(i)")
        }
    }

    func testReadsTheDtlsParametersTheEnginePutInItsAnswer() async throws {
        let recv = g.obj("recv")!
        let link = FakeLink(answers: [recv.str("answerSdp")!])
        let connects = Box<[JObj]>([])
        _ = try await recvHandler(link, connects: connects).receive(recv.objs("consumers").map { ReceiveItem(trackId: $0.str("id")!, kind: $0.str("kind")!, rtpParameters: $0.obj("rtpParameters")!.deepCopy()) })
        assertSame(JList([recv["expectDtls"]!]), JList(connects.value))
    }

    func testKeepsWhatTheEngineAnsweredAndChangesOnlyTheOpusLines() async throws {
        let recv = g.obj("recv")!
        let link = FakeLink(answers: [recv.str("answerSdp")!])
        _ = try await recvHandler(link, connects: Box([])).receive(recv.objs("consumers").map { ReceiveItem(trackId: $0.str("id")!, kind: $0.str("kind")!, rtpParameters: $0.obj("rtpParameters")!.deepCopy()) })
        let sent = parseSdp(link.log.first { $0.op == "setLocal" }!.sdp)
        let expected = parseSdp(recv.str("expectAnswerAfterCodecParameters")!)
        for (i, b) in expected.objs("media").enumerated() {
            let a = sent.objs("media")[i]
            assertSame(b["mid"], a["mid"]); assertSame(b["rtp"], a["rtp"]); assertSame(b["fmtp"], a["fmtp"]); assertSame(b["rtcpFb"], a["rtcpFb"])
        }
    }
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
}
