import Foundation
@testable import ZapiackCalls

final class FakeTrack: MediaTrack, @unchecked Sendable {
    let id: String
    let kind: String
    var isEnabled = true
    var stopped = false
    var onEnded: (() -> Void)?
    var native: AnyObject { self }
    init(_ kind: String, id: String? = nil) { self.kind = kind; self.id = id ?? "track-\(kind)" }
    func stop() { stopped = true }
}

final class FakeTransceiver: LinkTransceiver, @unchecked Sendable {
    let mid: String
    let receiverTrack: MediaTrack?
    init(_ mid: String, receiverTrack: MediaTrack? = nil) { self.mid = mid; self.receiverTrack = receiverTrack }
    func stop() async {}
    func replaceTrack(_ track: MediaTrack?) async {}
    func stats() async -> [[String: Any]] { [["type": "inbound-rtp", "bytesReceived": 5000, "packetsReceived": 50, "packetsLost": 1, "jitter": 0.01]] }
}

struct LinkLog { let op: String; let type: String; let sdp: String }

/// A peer connection that answers from a script: the offers and answers a real engine made, recorded in the golden file.
final class FakeLink: PeerLink, @unchecked Sendable {
    private let offers: [String]
    private let answers: [String]
    private let offerBySequence: [String: String]?
    private var o = 0, a = 0
    private var sequence = ""
    var log: [LinkLog] = []
    private var local: String?
    var closed = false
    var onConnectionState: ((String) -> Void)?

    init(offers: [String] = [], answers: [String] = [], offerBySequence: [String: String]? = nil) {
        self.offers = offers; self.answers = answers; self.offerBySequence = offerBySequence
    }

    func createOffer(iceRestart: Bool) async throws -> String {
        log.append(LinkLog(op: "createOffer", type: iceRestart ? "restart" : "", sdp: ""))
        if let by = offerBySequence { return by[sequence] ?? by.values.first! }
        defer { if o < offers.count - 1 { o += 1 } }
        return offers[o]
    }

    func createAnswer() async throws -> String { defer { if a < answers.count - 1 { a += 1 } }; return answers[a] }
    func setLocalDescription(type: String, sdp: String) async throws { log.append(LinkLog(op: "setLocal", type: type, sdp: sdp)); local = sdp }
    func setRemoteDescription(type: String, sdp: String) async throws { log.append(LinkLog(op: "setRemote", type: type, sdp: sdp)) }
    func localSdp() async -> String? { local }
    func addSendTransceiver(track: MediaTrack, streamId: String, maxBitrate: Int?) async throws -> LinkTransceiver {
        sequence += track.kind == "audio" ? "a" : "v"
        return FakeTransceiver("\(sequence.count - 1)")
    }
    func transceiver(mid: String) async -> LinkTransceiver? { FakeTransceiver(mid, receiverTrack: FakeTrack("audio", id: "rx-\(mid)")) }
    func stats() async -> [[String: Any]] { [] }
    func close() async { closed = true }
}

final class FakeFactory: LinkFactory, @unchecked Sendable {
    let native: String
    let offers: [String]
    let answers: [String]
    let offerBySequence: [String: String]?
    var links: [FakeLink] = []
    init(native: String, offers: [String] = [], answers: [String] = [], offerBySequence: [String: String]? = nil) {
        self.native = native; self.offers = offers; self.answers = answers; self.offerBySequence = offerBySequence
    }
    func makeLink(iceServers: [[String: Any]], iceTransportPolicy: String) -> PeerLink {
        let l = FakeLink(offers: offers, answers: answers, offerBySequence: offerBySequence)
        links.append(l)
        return l
    }
    func nativeOffer() async throws -> String { native }
}
