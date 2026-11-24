import Foundation

// What the phone can send and receive, matched against what the server's router offers, and the RTP parameters that follow from it.
// This is the part of the mediasoup protocol that decides which codec and which header extensions two sides will speak, so it follows
// the JavaScript client exactly.
//
// Differences, on purpose: no simulcast or SVC (a call sends one encoding), no data channels, and H.264 is matched on its profile and
// packetisation mode only. The server offers Opus and VP8.
//
// Derived from mediasoup-client (ISC licence, Copyright (c) 2015, Iñaki Baz Castillo and contributors).

private let mimeRx = try! NSRegularExpression(pattern: "^(audio|video)/(.+)", options: .caseInsensitive)

private func kindOf(_ mime: String) -> String? {
    guard let m = mimeRx.firstMatch(in: mime, range: NSRange(location: 0, length: (mime as NSString).length)) else { return nil }
    return (mime as NSString).substring(with: m.range(at: 1)).lowercased()
}

/// Fills in what the capabilities leave out, as the JavaScript client does, and throws on what cannot be used.
func validateAndNormalizeRtpCapabilities(_ caps: JObj) throws {
    _ = caps.ensureList("codecs")
    for c in caps.objs("codecs") {
        guard let kind = kindOf(c.str("mimeType") ?? "") else { throw CallError("invalid codec.mimeType") }
        c["kind"] = kind
        guard c["preferredPayloadType"] is Int else { throw CallError("missing codec.preferredPayloadType") }
        guard c["clockRate"] is Int else { throw CallError("missing codec.clockRate") }
        try normalizeCodec(c, audio: kind == "audio")
    }
    _ = caps.ensureList("headerExtensions")
    for e in caps.objs("headerExtensions") {
        guard e.str("kind") == "audio" || e.str("kind") == "video" else { throw CallError("invalid ext.kind") }
        if falsy(e["uri"]) { throw CallError("missing ext.uri") }
        guard e["preferredId"] is Int else { throw CallError("missing ext.preferredId") }
        if falsy(e["preferredEncrypt"]) { e["preferredEncrypt"] = false }
        if falsy(e["direction"]) { e["direction"] = "sendrecv" }
    }
}

private func normalizeCodec(_ c: JObj, audio: Bool) throws {
    if audio {
        if !(c["channels"] is Int) { c["channels"] = 1 }
    } else {
        c.remove("channels")
    }
    if c.obj("parameters") == nil { c["parameters"] = JObj() }
    let p = c.obj("parameters")!
    for k in p.keys {
        if k == "apt", !(p[k] is Int) { throw CallError("invalid codec apt parameter") }
    }
    if c.list("rtcpFeedback") == nil { c["rtcpFeedback"] = JList() }
    for fb in c.objs("rtcpFeedback") {
        if falsy(fb["type"]) { throw CallError("missing fb.type") }
        if !(fb["parameter"] is String) { fb["parameter"] = "" }
    }
}

/// A codec in RTP parameters (payloadType, not preferredPayloadType): the same fill-in.
func validateAndNormalizeRtpParameters(_ params: JObj) throws {
    guard params.list("codecs") != nil else { throw CallError("missing params.codecs") }
    for c in params.objs("codecs") {
        guard let kind = kindOf(c.str("mimeType") ?? "") else { throw CallError("invalid codec.mimeType") }
        guard c["payloadType"] is Int else { throw CallError("missing codec.payloadType") }
        guard c["clockRate"] is Int else { throw CallError("missing codec.clockRate") }
        try normalizeCodec(c, audio: kind == "audio")
    }
    _ = params.ensureList("headerExtensions")
    for e in params.objs("headerExtensions") {
        if falsy(e["uri"]) { throw CallError("missing ext.uri") }
        guard e["id"] is Int else { throw CallError("missing ext.id") }
        if falsy(e["encrypt"]) { e["encrypt"] = false }
        if e.obj("parameters") == nil { e["parameters"] = JObj() }
    }
    _ = params.ensureList("encodings")
    for e in params.objs("encodings") where e.bool("dtx") != true { e["dtx"] = false }
    if params.obj("rtcp") == nil { params["rtcp"] = JObj() }
    if params.obj("rtcp")!.bool("reducedSize") != true { params.obj("rtcp")!["reducedSize"] = true }
}

func isRtxCodec(_ c: JObj?) -> Bool {
    guard let m = c?.str("mimeType") else { return false }
    return m.lowercased().hasSuffix("/rtx") && m.count > 4
}

private func level(_ id: Any?) -> Int {
    let s = id.map { "\($0)" } ?? ""
    return s.count == 6 ? Int(s.suffix(2), radix: 16) ?? 0 : 0
}

private func equalValue(_ a: Any?, _ b: Any?) -> Bool { sameJSON(a, b) }

private func matchCodecs(_ a: JObj, _ b: JObj, strict: Bool = false, modify: Bool = false) -> Bool {
    let am = (a.str("mimeType") ?? "").lowercased()
    if am != (b.str("mimeType") ?? "").lowercased() { return false }
    if !equalValue(a["clockRate"], b["clockRate"]) { return false }
    if !equalValue(a["channels"], b["channels"]) { return false }
    let ap = a.obj("parameters") ?? JObj()
    let bp = b.obj("parameters") ?? JObj()
    switch am {
    case "video/h264":
        if strict {
            if !equalValue(ap["packetization-mode"] ?? 0, bp["packetization-mode"] ?? 0) { return false }
            if let pa = ap["profile-level-id"].map({ "\($0)" }), let pb = bp["profile-level-id"].map({ "\($0)" }) {
                if pa.count != 6 || pb.count != 6 || pa.prefix(4).lowercased() != pb.prefix(4).lowercased() { return false }
                if modify {
                    let lvl = String(min(level(pa), level(pb)), radix: 16)
                    let id = String(pa.prefix(4)) + (lvl.count < 2 ? "0" + lvl : lvl)
                    ap["profile-level-id"] = id
                    bp["profile-level-id"] = id
                }
            }
        }
    case "video/vp9":
        if strict, !equalValue(ap["profile-id"] ?? 0, bp["profile-id"] ?? 0) { return false }
    default: break
    }
    return true
}

private func matchHeaderExtensions(_ a: JObj, _ b: JObj) -> Bool {
    if a["kind"] != nil, b["kind"] != nil, a.str("kind") != b.str("kind") { return false }
    return a.str("uri") == b.str("uri")
}

private func reduceRtcpFeedback(_ a: JObj, _ b: JObj) -> JList {
    let out = JList()
    for afb in a.objs("rtcpFeedback") {
        if let match = b.objs("rtcpFeedback").first(where: { bfb in
            bfb.str("type") == afb.str("type") && (equalValue(bfb["parameter"], afb["parameter"]) || (falsy(bfb["parameter"]) && falsy(afb["parameter"])))
        }) { out.append(match) }
    }
    return out
}

/// The codecs and header extensions both sides share, with the payload types each side uses for them. `local` is this phone, `remote`
/// is the router; the router's order of preference wins.
func getExtendedRtpCapabilities(_ local: JObj, _ remote: JObj, preferLocalCodecsOrder: Bool = false) -> JObj {
    let codecs = JList()
    let headerExtensions = JList()
    let localCodecs = local.objs("codecs")
    let remoteCodecs = remote.objs("codecs")

    func extended(_ l: JObj, _ r: JObj) -> JObj {
        JObj([
            ("kind", l["kind"]), ("mimeType", l["mimeType"]), ("clockRate", l["clockRate"]), ("channels", l["channels"]),
            ("localPayloadType", l["preferredPayloadType"]), ("remotePayloadType", r["preferredPayloadType"]),
            ("localParameters", l["parameters"] ?? JObj()), ("remoteParameters", r["parameters"] ?? JObj()),
            ("rtcpFeedback", reduceRtcpFeedback(l, r)),
        ])
    }

    if preferLocalCodecsOrder {
        for l in localCodecs where !isRtxCodec(l) {
            if let r = remoteCodecs.first(where: { matchCodecs($0, l, strict: true, modify: true) }) { codecs.append(extended(l, r)) }
        }
    } else {
        for r in remoteCodecs where !isRtxCodec(r) {
            if let l = localCodecs.first(where: { matchCodecs($0, r, strict: true, modify: true) }) { codecs.append(extended(l, r)) }
        }
    }

    for c in codecs.objs {
        let lrtx = localCodecs.first { isRtxCodec($0) && equalValue($0.obj("parameters")?["apt"], c["localPayloadType"]) }
        let rrtx = remoteCodecs.first { isRtxCodec($0) && equalValue($0.obj("parameters")?["apt"], c["remotePayloadType"]) }
        if let lrtx, let rrtx {
            c["localRtxPayloadType"] = lrtx["preferredPayloadType"]
            c["remoteRtxPayloadType"] = rrtx["preferredPayloadType"]
        }
    }

    for re in remote.objs("headerExtensions") {
        guard let le = local.objs("headerExtensions").first(where: { matchHeaderExtensions($0, re) }) else { continue }
        let direction: String
        switch re.str("direction") {
        case "sendrecv": direction = "sendrecv"
        case "recvonly": direction = "sendonly"
        case "sendonly": direction = "recvonly"
        case "inactive": direction = "inactive"
        default: direction = "sendrecv"
        }
        headerExtensions.append(JObj([("kind", re["kind"]), ("uri", re["uri"]), ("sendId", le["preferredId"]), ("recvId", re["preferredId"]), ("encrypt", le["preferredEncrypt"] ?? false), ("direction", direction)]))
    }
    let out = JObj()
    out["codecs"] = codecs
    out["headerExtensions"] = headerExtensions
    return out
}

/// What this phone tells the server it can receive: the shared codecs, under the payload types the router uses.
func getRecvRtpCapabilities(_ ext: JObj) -> JObj {
    let codecs = JList()
    let headerExtensions = JList()
    for c in ext.objs("codecs") {
        codecs.append(JObj([("kind", c["kind"]), ("mimeType", c["mimeType"]), ("preferredPayloadType", c["remotePayloadType"]), ("clockRate", c["clockRate"]), ("channels", c["channels"]), ("parameters", c["localParameters"]), ("rtcpFeedback", c["rtcpFeedback"])]))
        if falsy(c["remoteRtxPayloadType"]) { continue }
        codecs.append(JObj([("kind", c["kind"]), ("mimeType", "\(c.str("kind") ?? "")/rtx"), ("preferredPayloadType", c["remoteRtxPayloadType"]), ("clockRate", c["clockRate"]), ("parameters", JObj([("apt", c["remotePayloadType"])])), ("rtcpFeedback", JList())]))
    }
    for e in ext.objs("headerExtensions") where e.str("direction") == "sendrecv" || e.str("direction") == "recvonly" {
        headerExtensions.append(JObj([("kind", e["kind"]), ("uri", e["uri"]), ("preferredId", e["recvId"]), ("preferredEncrypt", e["encrypt"] ?? false), ("direction", e["direction"])]))
    }
    let out = JObj()
    out["codecs"] = codecs
    out["headerExtensions"] = headerExtensions
    return out
}

private func rtxOf(_ c: JObj) -> JObj {
    JObj([("mimeType", "\(c.str("kind") ?? "")/rtx"), ("payloadType", c["localRtxPayloadType"]), ("clockRate", c["clockRate"]), ("parameters", JObj([("apt", c["localPayloadType"])])), ("rtcpFeedback", JList())])
}

private func emptyParams() -> JObj {
    let p = JObj()
    p["codecs"] = JList(); p["headerExtensions"] = JList(); p["encodings"] = JList(); p["rtcp"] = JObj()
    return p
}

/// The RTP parameters of a track this phone sends. `mid`, `encodings` and `rtcp` are filled in once the offer exists.
func getSendingRtpParameters(_ kind: String, _ ext: JObj) -> JObj {
    let params = emptyParams()
    for c in ext.objs("codecs") where c.str("kind") == kind {
        params.list("codecs")!.append(JObj([("mimeType", c["mimeType"]), ("payloadType", c["localPayloadType"]), ("clockRate", c["clockRate"]), ("channels", c["channels"]), ("parameters", c["localParameters"]), ("rtcpFeedback", c["rtcpFeedback"])]))
        if !falsy(c["localRtxPayloadType"]) { params.list("codecs")!.append(rtxOf(c)) }
    }
    for e in ext.objs("headerExtensions") {
        if (e["kind"] != nil && e.str("kind") != kind) || (e.str("direction") != "sendrecv" && e.str("direction") != "sendonly") { continue }
        params.list("headerExtensions")!.append(JObj([("uri", e["uri"]), ("id", e["sendId"]), ("encrypt", e["encrypt"]), ("parameters", JObj())]))
    }
    return params
}

/// The same, as they belong in the answer the phone is told: the router's own parameters, with feedback reduced to what it supports.
func getSendingRemoteRtpParameters(_ kind: String, _ ext: JObj) -> JObj {
    let params = emptyParams()
    for c in ext.objs("codecs") where c.str("kind") == kind {
        params.list("codecs")!.append(JObj([("mimeType", c["mimeType"]), ("payloadType", c["localPayloadType"]), ("clockRate", c["clockRate"]), ("channels", c["channels"]), ("parameters", c["remoteParameters"]), ("rtcpFeedback", c["rtcpFeedback"])]))
        if !falsy(c["localRtxPayloadType"]) { params.list("codecs")!.append(rtxOf(c)) }
    }
    for e in ext.objs("headerExtensions") {
        if (e["kind"] != nil && e.str("kind") != kind) || (e.str("direction") != "sendrecv" && e.str("direction") != "sendonly") { continue }
        params.list("headerExtensions")!.append(JObj([("uri", e["uri"]), ("id", e["sendId"]), ("encrypt", e["encrypt"]), ("parameters", JObj())]))
    }
    let uris = Set(params.objs("headerExtensions").compactMap { $0.str("uri") })
    let drop: Set<String>
    if uris.contains("http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01") { drop = ["goog-remb"] }
    else if uris.contains("http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time") { drop = ["transport-cc"] }
    else { drop = ["transport-cc", "goog-remb"] }
    for c in params.objs("codecs") {
        c["rtcpFeedback"] = JList(c.objs("rtcpFeedback").filter { !drop.contains($0.str("type") ?? "") })
    }
    return params
}

/// The first codec (and its RTX), or the one matching `wanted` when given. Needs codecs from `getSendingRtpParameters`.
func reduceCodecs(_ codecs: [JObj], wanted: JObj? = nil) throws -> JList {
    let out = JList()
    if let wanted {
        for i in codecs.indices where matchCodecs(codecs[i], wanted, strict: true) {
            out.append(codecs[i])
            if i + 1 < codecs.count, isRtxCodec(codecs[i + 1]) { out.append(codecs[i + 1]) }
            break
        }
        if out.count == 0 { throw CallError("no matching codec found") }
    } else {
        out.append(codecs[0])
        if codecs.count > 1, isRtxCodec(codecs[1]) { out.append(codecs[1]) }
    }
    return out
}

/// Opus works with NACK in libwebrtc without saying so.
func addNackSupportForOpus(_ caps: JObj) {
    for c in caps.objs("codecs") {
        let mt = (c.str("mimeType") ?? "").lowercased()
        if (mt == "audio/opus" || mt == "audio/multiopus"), !c.objs("rtcpFeedback").contains(where: { $0.str("type") == "nack" && falsy($0["parameter"]) }) {
            c.ensureList("rtcpFeedback").append(JObj([("type", "nack")]))
        }
    }
}

/// Lists a header extension the phone supports but does not announce, under the first free id.
func addHeaderExtensionSupport(_ caps: JObj, _ ext: JObj) {
    let list = caps.ensureList("headerExtensions")
    if list.objs.contains(where: { $0.str("kind") == ext.str("kind") && $0.str("uri") == ext.str("uri") }) { return }
    let taken = Set(list.objs.filter { $0.str("uri") != ext.str("uri") }.compactMap { $0.int("preferredId") })
    var id = 1
    while taken.contains(id) { id += 1 }
    list.append(JObj([("kind", ext["kind"]), ("uri", ext["uri"]), ("preferredId", id), ("preferredEncrypt", false), ("direction", ext["direction"])]))
}

/// `msid` is "<streamId> <trackId>".
func msidParts(_ msid: String?) -> (streamId: String?, trackId: String?) {
    guard let msid, !msid.isEmpty else { return (nil, nil) }
    let parts = msid.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard let first = parts.first else { return (nil, nil) }
    return (first, parts.count > 1 ? parts[1] : nil)
}

/// Whether this phone can receive what the server describes: its first codec is one the phone said it can take.
func canReceive(_ rtpParameters: JObj, _ rtpCapabilities: JObj) throws -> Bool {
    try validateAndNormalizeRtpParameters(rtpParameters)
    guard let first = rtpParameters.objs("codecs").first else { return false }
    return rtpCapabilities.objs("codecs").contains { sameJSON($0["preferredPayloadType"], first["payloadType"]) }
}
