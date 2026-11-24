import Foundation
import WebRTC
import ZapiackCalls

// The one place that talks to the iOS WebRTC library. Everything else is written against `Link.swift` in ZapiackCalls.

final class WebRtcTrack: MediaTrack, @unchecked Sendable {
    let track: RTCMediaStreamTrack
    private let release: () -> Void
    var onEnded: (() -> Void)?

    init(_ track: RTCMediaStreamTrack, release: @escaping () -> Void = {}) {
        self.track = track
        self.release = release
    }

    var id: String { track.trackId }
    var kind: String { track.kind == kRTCMediaStreamTrackKindAudio ? "audio" : "video" }
    var isEnabled: Bool {
        get { track.isEnabled }
        set { track.isEnabled = newValue }
    }
    var native: AnyObject { track }

    func stop() {
        track.isEnabled = false
        release()
    }
}

private func flatten(_ report: RTCStatisticsReport) -> [[String: Any]] {
    report.statistics.values.map { s in
        var m: [String: Any] = [:]
        for (k, v) in s.values { m[k] = v }
        m["id"] = s.id
        m["type"] = s.type
        return m
    }
}

private func stateName(_ s: RTCPeerConnectionState) -> String {
    switch s {
    case .new: return "new"
    case .connecting: return "connecting"
    case .connected: return "connected"
    case .disconnected: return "disconnected"
    case .failed: return "failed"
    case .closed: return "closed"
    @unknown default: return "new"
    }
}

final class WebRtcTransceiver: LinkTransceiver, @unchecked Sendable {
    private var t: RTCRtpTransceiver
    private let pc: RTCPeerConnection

    init(_ t: RTCRtpTransceiver, _ pc: RTCPeerConnection) { self.t = t; self.pc = pc }

    /// The engine replaces its transceiver objects as negotiation goes on, so the current one is found by its `mid` each time.
    private func current() -> RTCRtpTransceiver {
        if !t.mid.isEmpty, let found = pc.transceivers.first(where: { $0.mid == t.mid }) { t = found }
        return t
    }

    var mid: String { current().mid }
    func stop() async { current().stopInternal() }
    func replaceTrack(_ track: MediaTrack?) async { current().sender.track = (track?.native as? RTCMediaStreamTrack) }
    var receiverTrack: MediaTrack? { current().receiver.track.map { WebRtcTrack($0) } }

    func stats() async -> [[String: Any]] {
        let receiver = current().receiver
        let kind = receiver.track?.kind
        let own: [[String: Any]] = await withCheckedContinuation { c in pc.statistics(for: receiver) { c.resume(returning: flatten($0)) } }
        if !own.isEmpty { return own }
        let all: [[String: Any]] = await withCheckedContinuation { c in pc.statistics { c.resume(returning: flatten($0)) } }
        let want = kind == kRTCMediaStreamTrackKindAudio ? "audio" : "video"
        return all.filter { $0["type"] as? String == "inbound-rtp" && (($0["kind"] ?? $0["mediaType"]) as? String) == want }
    }
}

final class WebRtcLink: NSObject, PeerLink, RTCPeerConnectionDelegate, @unchecked Sendable {
    private var pc: RTCPeerConnection!
    var onConnectionState: ((String) -> Void)?
    private var closed = false

    init(factory: RTCPeerConnectionFactory, iceServers: [[String: Any]], policy: String) {
        super.init()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.iceTransportPolicy = policy == "relay" ? .relay : .all
        config.iceServers = iceServers.map { s in
            let urls = (s["urls"] as? [String]) ?? [(s["urls"] as? String) ?? ""]
            return RTCIceServer(urlStrings: urls, username: s["username"] as? String, credential: s["credential"] as? String)
        }
        pc = factory.peerConnection(with: config, constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: self)
    }

    func createOffer(iceRestart: Bool) async throws -> String {
        let constraints = RTCMediaConstraints(mandatoryConstraints: iceRestart ? ["IceRestart": "true"] : nil, optionalConstraints: nil)
        return try await withCheckedThrowingContinuation { c in
            pc.offer(for: constraints) { sdp, error in
                if let sdp { c.resume(returning: sdp.sdp) } else { c.resume(throwing: error ?? CallError("The engine could not make an offer.")) }
            }
        }
    }

    func createAnswer() async throws -> String {
        try await withCheckedThrowingContinuation { c in
            pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, error in
                if let sdp { c.resume(returning: sdp.sdp) } else { c.resume(throwing: error ?? CallError("The engine could not make an answer.")) }
            }
        }
    }

    private func description(_ type: String, _ sdp: String) -> RTCSessionDescription { RTCSessionDescription(type: RTCSessionDescription.type(for: type), sdp: sdp) }

    func setLocalDescription(type: String, sdp: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(description(type, sdp)) { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
    }

    func setRemoteDescription(type: String, sdp: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(description(type, sdp)) { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
    }

    func localSdp() async -> String? { pc.localDescription?.sdp }

    func addSendTransceiver(track: MediaTrack, streamId: String, maxBitrate: Int?) async throws -> LinkTransceiver {
        let initial = RTCRtpTransceiverInit()
        initial.direction = .sendOnly
        initial.streamIds = [streamId]
        if let maxBitrate {
            let e = RTCRtpEncodingParameters()
            e.maxBitrateBps = NSNumber(value: maxBitrate)
            initial.sendEncodings = [e]
        }
        guard let t = pc.addTransceiver(with: track.native as! RTCMediaStreamTrack, init: initial) else { throw CallError("The engine could not add the track.") }
        return WebRtcTransceiver(t, pc)
    }

    func transceiver(mid: String) async -> LinkTransceiver? { pc.transceivers.first { $0.mid == mid }.map { WebRtcTransceiver($0, pc) } }

    func stats() async -> [[String: Any]] { await withCheckedContinuation { c in pc.statistics { c.resume(returning: flatten($0)) } } }

    /// An audio and a video section that only receive: what an offer needs to say what the engine can do.
    func addReceiveOnly() {
        let recv = RTCRtpTransceiverInit()
        recv.direction = .recvOnly
        pc.addTransceiver(of: .audio, init: recv)
        pc.addTransceiver(of: .video, init: recv)
    }

    func close() async {
        if closed { return }
        closed = true
        pc.close()
    }

    // MARK: RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) { onConnectionState?(stateName(newState)) }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

final class WebRtcLinkFactory: LinkFactory, @unchecked Sendable {
    let factory: RTCPeerConnectionFactory
    init(_ factory: RTCPeerConnectionFactory) { self.factory = factory }

    func makeLink(iceServers: [[String: Any]], iceTransportPolicy: String) -> PeerLink { WebRtcLink(factory: factory, iceServers: iceServers, policy: iceTransportPolicy) }

    func nativeOffer() async throws -> String {
        let link = WebRtcLink(factory: factory, iceServers: [], policy: "all")
        link.addReceiveOnly()
        defer { Task { await link.close() } }
        return try await link.createOffer(iceRestart: false)
    }
}
