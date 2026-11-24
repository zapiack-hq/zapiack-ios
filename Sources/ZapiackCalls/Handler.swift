import Foundation

// One WebRTC peer connection driven the way the mediasoup server expects: every track the phone sends is a section in an offer the phone
// makes and the "remote" answer is built from what the server said it will receive; every track it receives is a section in an offer
// built from what the server will send, answered by the engine.
//
// Derived from mediasoup-client's Chrome111 handler (ISC licence, Copyright (c) 2015, Iñaki Baz Castillo and contributors).

struct SendResult {
    let localId: String
    let rtpParameters: JObj
    let transceiver: LinkTransceiver
}

struct ReceiveItem {
    let trackId: String
    let kind: String
    let rtpParameters: JObj
}

struct ReceiveResult {
    let localId: String
    let track: MediaTrack
    let transceiver: LinkTransceiver
}

/// What an SDP says the engine can send or receive.
func extractRtpCapabilities(_ sdp: JObj) -> JObj {
    var codecs: [(Int, JObj)] = []
    var exts: [(Int, JObj)] = []
    func codec(_ pt: Int) -> JObj? { codecs.first { $0.0 == pt }?.1 }
    for m in sdp.objs("media") {
        guard let kind = m.str("type"), kind == "audio" || kind == "video" else { continue }
        for r in m.objs("rtp") {
            guard let pt = r.int("payload") else { continue }
            let c = JObj([("kind", kind), ("mimeType", "\(kind)/\(r.str("codec") ?? "")"), ("preferredPayloadType", pt), ("clockRate", r["rate"]), ("channels", r["encoding"])])
            c["parameters"] = JObj()
            c["rtcpFeedback"] = JList()
            if let i = codecs.firstIndex(where: { $0.0 == pt }) { codecs[i] = (pt, c) } else { codecs.append((pt, c)) }
        }
        for f in m.objs("fmtp") {
            guard let pt = f.int("payload"), let c = codec(pt) else { continue }
            let p = parseParams(f.str("config") ?? "")
            if p.has("profile-level-id") { p["profile-level-id"] = "\(p["profile-level-id"]!)" }
            c["parameters"] = p
        }
        for fb in m.objs("rtcpFb") {
            let feedback = JObj([("type", fb["type"])])
            if let sub = fb.str("subtype"), !sub.isEmpty { feedback["parameter"] = sub }
            if fb["payload"] as? String == "*" {
                for (_, c) in codecs where c.str("kind") == kind && !isRtxCodec(c) { c.list("rtcpFeedback")!.append(feedback.deepCopy()) }
            } else if let pt = fb.int("payload"), let c = codec(pt) {
                c.list("rtcpFeedback")!.append(feedback)
            }
        }
        for e in m.objs("ext") where e["encrypt-uri"] == nil {
            guard let id = e.int("value") else { continue }
            let x = JObj([("kind", kind), ("uri", e["uri"]), ("preferredId", id)])
            if let i = exts.firstIndex(where: { $0.0 == id }) { exts[i] = (id, x) } else { exts.append((id, x)) }
        }
    }
    let out = JObj()
    out["codecs"] = JList(codecs.map { $0.1 })
    out["headerExtensions"] = JList(exts.map { $0.1 })
    return out
}

/// Native capabilities of this engine, read from an SDP offer it made.
func localRtpCapabilities(_ sdp: JObj, extraHeaderExtensions: [JObj] = []) throws -> JObj {
    let caps = extractRtpCapabilities(sdp)
    try validateAndNormalizeRtpCapabilities(caps)
    addNackSupportForOpus(caps)
    for e in extraHeaderExtensions { addHeaderExtensionSupport(caps, e) }
    return caps
}

/// The DTLS role and fingerprint the engine put in its SDP.
func extractDtlsParameters(_ sdp: JObj) throws -> JObj {
    var setup = sdp.str("setup")
    var fingerprint = sdp.obj("fingerprint")
    if setup == nil || fingerprint == nil, let m = sdp.objs("media").first(where: { $0.int("port") != 0 }) {
        if setup == nil { setup = m.str("setup") }
        if fingerprint == nil { fingerprint = m.obj("fingerprint") }
    }
    guard let setup else { throw CallError("no a=setup found at SDP session or media level") }
    guard let fingerprint else { throw CallError("no a=fingerprint found at SDP session or media level") }
    let role: String
    switch setup {
    case "active": role = "client"
    case "passive": role = "server"
    default: role = "auto"
    }
    return JObj([("role", role), ("fingerprints", JList([JObj([("algorithm", fingerprint["type"]), ("value", fingerprint["hash"])])]))])
}

func getCname(_ offerMedia: JObj) -> String {
    offerMedia.objs("ssrcs").first { $0.str("attribute") == "cname" }.flatMap { $0["value"].map { "\($0)" } } ?? ""
}

/// One encoding per SSRC, with the RTX stream joined to the stream it repairs.
func getRtpEncodings(_ offerMedia: JObj) throws -> JList {
    var ssrcs: [Int] = []
    for l in offerMedia.objs("ssrcs") { if let id = l.int("id"), !ssrcs.contains(id) { ssrcs.append(id) } }
    if ssrcs.isEmpty { throw CallError("no a=ssrc lines found") }
    var toRtx: [(Int, Int?)] = []
    for l in offerMedia.objs("ssrcGroups") where l.str("semantics") == "FID" {
        let parts = (l.str("ssrcs") ?? "").split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
        guard parts.count >= 2, ssrcs.contains(parts[0]) else { continue }
        ssrcs.removeAll { $0 == parts[0] || $0 == parts[1] }
        toRtx.append((parts[0], parts[1]))
    }
    for s in ssrcs { toRtx.append((s, nil)) }
    return JList(toRtx.map { pair in
        let e = JObj([("ssrc", pair.0)])
        if let rtx = pair.1, rtx != 0 { e["rtx"] = JObj([("ssrc", rtx)]) }
        return e
    })
}

/// The Opus options the answer must repeat: stereo, as the sender said.
func applyCodecParameters(_ offerRtpParameters: JObj, _ answerMedia: JObj) {
    for codec in offerRtpParameters.objs("codecs") where (codec.str("mimeType") ?? "").lowercased() == "audio/opus" {
        guard answerMedia.objs("rtp").contains(where: { sameJSON($0["payload"], codec["payloadType"]) }) else { continue }
        let fmtps = answerMedia.ensureList("fmtp")
        var fmtp = fmtps.objs.first { sameJSON($0["payload"], codec["payloadType"]) }
        if fmtp == nil {
            fmtp = JObj([("payload", codec["payloadType"]), ("config", "")])
            fmtps.append(fmtp!)
        }
        let params = parseParams(fmtp!.str("config") ?? "")
        if let stereo = codec.obj("parameters")?["sprop-stereo"] {
            let on: Bool
            if let n = stereo as? Int { on = n != 0 } else { on = "\(stereo)" != "0" && "\(stereo)" != "" }
            params["stereo"] = on ? 1 : 0
        }
        fmtp!["config"] = params.entries.map { "\($0.key)=\($0.value)" }.joined(separator: ";")
    }
}

/// Sets one `a=fmtp` line inside the media section with `mid`, keeping every other line.
private func setFmtp(_ sdp: String, mid: String, payload: Int, config: String) -> String {
    var lines = sdp.components(separatedBy: "\r\n")
    var start = -1
    var end = lines.count
    for i in lines.indices where lines[i] == "a=mid:\(mid)" {
        for j in stride(from: i, through: 0, by: -1) where lines[j].hasPrefix("m=") { start = j; break }
        for j in (start + 1)..<lines.count where lines[j].hasPrefix("m=") { end = j; break }
        break
    }
    if start < 0 { return sdp }
    let line = "a=fmtp:\(payload) \(config)"
    for i in start..<end where lines[i].hasPrefix("a=fmtp:\(payload) ") { lines[i] = line; return lines.joined(separator: "\r\n") }
    // No line yet: it goes straight after the `a=rtpmap` of that payload.
    for i in start..<end where lines[i].hasPrefix("a=rtpmap:\(payload) ") { lines.insert(line, at: i + 1); return lines.joined(separator: "\r\n") }
    return sdp
}

final class Handler {
    let direction: String
    private let link: PeerLink
    private let remote: RemoteSdp
    private let getSendExtendedRtpCapabilities: (JObj) throws -> JObj
    private let onConnect: (JObj) async throws -> Void
    private let forcedLocalDtlsRole: String?
    private var byMid: [String: LinkTransceiver] = [:]
    private var ready = false
    private var closed = false

    init(direction: String, iceParameters: JObj, iceCandidates: JList, dtlsParameters: JObj, link: PeerLink, getSendExtendedRtpCapabilities: @escaping (JObj) throws -> JObj, onConnect: @escaping (JObj) async throws -> Void) {
        self.direction = direction
        self.link = link
        self.getSendExtendedRtpCapabilities = getSendExtendedRtpCapabilities
        self.onConnect = onConnect
        if let role = dtlsParameters.str("role"), role != "auto" { forcedLocalDtlsRole = role == "server" ? "client" : "server" } else { forcedLocalDtlsRole = nil }
        remote = RemoteSdp(iceParameters: iceParameters, iceCandidates: iceCandidates, dtlsParameters: dtlsParameters)
    }

    func close() async {
        if closed { return }
        closed = true
        await link.close()
    }

    private func setupTransport(_ local: JObj) async throws {
        let dtls = try extractDtlsParameters(local)
        let role = forcedLocalDtlsRole ?? "client"
        dtls["role"] = role
        remote.updateDtlsRole(role == "client" ? "server" : "client")
        try await onConnect(dtls)
        ready = true
    }

    func restartIce(_ iceParameters: JObj) async throws {
        remote.updateIceParameters(iceParameters)
        if !ready { return }
        if direction == "send" {
            try await link.setLocalDescription(type: "offer", sdp: try await link.createOffer(iceRestart: true))
            try await link.setRemoteDescription(type: "answer", sdp: remote.getSdp())
        } else {
            try await link.setRemoteDescription(type: "offer", sdp: remote.getSdp())
            try await link.setLocalDescription(type: "answer", sdp: try await link.createAnswer())
        }
    }

    func transportStats() async -> [[String: Any]] { await link.stats() }

    /// Starts sending `track`. `streamId` groups a person's tracks.
    func send(track: MediaTrack, streamId: String, maxBitrate: Int?, codecOptions: JObj?) async throws -> SendResult {
        guard direction == "send" else { throw CallError("not a sending transport") }
        let idx = remote.nextMediaSectionIdx()
        let transceiver = try await link.addSendTransceiver(track: track, streamId: streamId, maxBitrate: maxBitrate)
        let offer = try await link.createOffer(iceRestart: false)
        var local = parseSdp(offer)
        if local.has("extmapAllowMixed") { remote.setSessionExtmapAllowMixed() }
        let native = try localRtpCapabilities(local, extraHeaderExtensions: [JObj([("uri", "http://www.webrtc.org/experiments/rtp-hdrext/abs-capture-time"), ("kind", track.kind), ("direction", "sendonly")])])
        let ext = try getSendExtendedRtpCapabilities(native)
        let params = getSendingRtpParameters(track.kind, ext)
        params["codecs"] = try reduceCodecs(params.objs("codecs"))
        let remoteParams = getSendingRemoteRtpParameters(track.kind, ext)
        remoteParams["codecs"] = try reduceCodecs(remoteParams.objs("codecs"))
        if !ready { try await setupTransport(local) }
        try await link.setLocalDescription(type: "offer", sdp: offer)
        local = parseSdp(await link.localSdp() ?? offer)
        let media = local.objs("media")[idx.idx]
        let localId = media["mid"].map { "\($0)" } ?? ""
        params["mid"] = localId
        params.obj("rtcp")!["cname"] = getCname(media)
        params["msid"] = "\(streamId) \(track.id)"
        params["encodings"] = try getRtpEncodings(media)
        remote.send(offerMedia: media, reuseMid: idx.reuseMid, offerRtpParameters: params, answerRtpParameters: remoteParams, codecOptions: codecOptions)
        try await link.setRemoteDescription(type: "answer", sdp: remote.getSdp())
        byMid[localId] = transceiver
        return SendResult(localId: localId, rtpParameters: params, transceiver: transceiver)
    }

    func stopSending(_ localId: String) async throws {
        if closed { return }
        guard let t = byMid[localId] else { throw CallError("associated transceiver not found") }
        await t.replaceTrack(nil)
        if remote.closeMediaSection(localId) { await t.stop() }
        try await link.setLocalDescription(type: "offer", sdp: try await link.createOffer(iceRestart: false))
        try await link.setRemoteDescription(type: "answer", sdp: remote.getSdp())
        byMid[localId] = nil
    }

    func receive(_ items: [ReceiveItem]) async throws -> [ReceiveResult] {
        guard direction == "recv" else { throw CallError("not a receiving transport") }
        var localIds: [String: String] = [:]
        for it in items {
            let localId = it.rtpParameters.str("mid") ?? "\(byMid.count)"
            localIds[it.trackId] = localId
            let ms = msidParts(it.rtpParameters.str("msid"))
            remote.receive(mid: localId, kind: it.kind, offerRtpParameters: it.rtpParameters, streamId: ms.streamId ?? it.rtpParameters.obj("rtcp")?.str("cname") ?? "-", trackId: it.trackId)
        }
        try await link.setRemoteDescription(type: "offer", sdp: remote.getSdp())
        let answer = try await link.createAnswer()
        let local = parseSdp(answer)
        let fixed = withOpusParameters(answer, local, items, localIds)
        if !ready { try await setupTransport(local) }
        try await link.setLocalDescription(type: "answer", sdp: fixed)
        var out: [ReceiveResult] = []
        for it in items {
            let localId = localIds[it.trackId]!
            guard let t = await link.transceiver(mid: localId) else { throw CallError("new transceiver not found") }
            byMid[localId] = t
            guard let track = t.receiverTrack else { throw CallError("the received section has no track") }
            out.append(ReceiveResult(localId: localId, track: track, transceiver: t))
        }
        return out
    }

    /// The engine's answer with the Opus options the sender asked for. Only the lines that change are rewritten.
    private func withOpusParameters(_ answer: String, _ local: JObj, _ items: [ReceiveItem], _ localIds: [String: String]) -> String {
        var text = answer
        for it in items {
            guard let m = local.objs("media").first(where: { ($0["mid"].map { "\($0)" }) == localIds[it.trackId] }) else { continue }
            let before = m.objs("fmtp").map { ($0.int("payload"), $0.str("config")) }
            applyCodecParameters(it.rtpParameters, m)
            for f in m.objs("fmtp") {
                if let old = before.first(where: { $0.0 == f.int("payload") }), old.1 == f.str("config") { continue }
                text = setFmtp(text, mid: m["mid"].map { "\($0)" } ?? "", payload: f.int("payload") ?? 0, config: f.str("config") ?? "")
            }
        }
        return text
    }

    func stopReceiving(_ localIds: [String]) async throws {
        if closed { return }
        for id in localIds {
            guard byMid[id] != nil else { throw CallError("associated transceiver not found") }
            _ = remote.closeMediaSection(id)
        }
        try await link.setRemoteDescription(type: "offer", sdp: remote.getSdp())
        try await link.setLocalDescription(type: "answer", sdp: try await link.createAnswer())
        for id in localIds { byMid[id] = nil }
    }

    func receiverStats(_ localId: String) async throws -> [[String: Any]] {
        guard let t = byMid[localId] else { throw CallError("associated transceiver not found") }
        return await t.stats()
    }
}
