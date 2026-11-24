import Foundation

// The server's side of the conversation, written as SDP. A phone's WebRTC engine only knows SDP, so everything the mediasoup server says
// about a transport (ICE, DTLS) and about each track (codecs, SSRCs) is turned into the SDP the engine would have received from a real
// peer: an answer for each track the phone sends, an offer for each it receives.
//
// Derived from mediasoup-client (ISC licence, Copyright (c) 2015, Iñaki Baz Castillo and contributors).

final class MediaSection {
    let object: JObj
    /// A section that describes what the server sends is an offer, and an offer always leaves the DTLS role open (`actpass`).
    private let isOffer: Bool

    init(_ object: JObj, isOffer: Bool = false) {
        self.object = object
        self.isOffer = isOffer
    }

    var mid: String { object["mid"].map { "\($0)" } ?? "" }
    var closed: Bool { object.int("port") == 0 }

    func setIceParameters(_ ice: JObj) {
        object["iceUfrag"] = ice["usernameFragment"]
        object["icePwd"] = ice["password"]
    }

    func setDtlsRole(_ role: String) {
        if isOffer { object["setup"] = "actpass"; return }
        switch role {
        case "client": object["setup"] = "active"
        case "server": object["setup"] = "passive"
        default: object["setup"] = "actpass"
        }
    }

    func pause() { object["direction"] = "inactive" }

    func disable() {
        pause()
        for k in ["ext", "ssrcs", "ssrcGroups", "simulcast", "simulcast_03", "rids", "extmapAllowMixed"] { object.remove(k) }
    }

    func close() {
        disable()
        object["port"] = 0
    }

    /// The ICE and DTLS part every section starts with.
    static func base(ice: JObj?, candidates: JList?, dtls: JObj?, offer: Bool = false) -> JObj {
        let o = JObj()
        o["type"] = ""; o["port"] = 0; o["protocol"] = ""; o["payloads"] = ""; o["rtp"] = JList(); o["fmtp"] = JList()
        let s = MediaSection(o, isOffer: offer)
        if let ice { s.setIceParameters(ice) }
        if let candidates {
            let list = JList()
            for c in candidates.objs {
                list.append(JObj([
                    ("foundation", c["foundation"]), ("component", 1), ("ip", c["address"] ?? c["ip"]), ("port", c["port"]), ("priority", c["priority"]),
                    ("transport", c["protocol"]), ("type", c["type"]), ("tcptype", falsy(c["tcpType"]) ? nil : c["tcpType"]),
                ]))
            }
            o["candidates"] = list
            o["endOfCandidates"] = "end-of-candidates"
            o["iceOptions"] = "renomination"
        }
        if let role = dtls?.str("role") { s.setDtlsRole(role) }
        return o
    }
}

private func config(_ params: JObj) -> String { params.entries.map { "\($0.key)=\($0.value)" }.joined(separator: ";") }

private func codecName(_ codec: JObj) -> String {
    let mime = codec.str("mimeType") ?? ""
    if let slash = mime.firstIndex(of: "/") { return String(mime[mime.index(after: slash)...]) }
    return mime
}

/// The answer to a track the phone sends: the server saying what it will receive.
func answerMediaSection(ice: JObj?, candidates: JList?, dtls: JObj?, offerMedia: JObj, offerRtpParameters: JObj, answerRtpParameters: JObj, codecOptions: JObj?) -> MediaSection {
    let o = MediaSection.base(ice: ice, candidates: candidates, dtls: dtls)
    o["mid"] = offerMedia["mid"].map { "\($0)" }
    o["type"] = offerMedia["type"]
    o["protocol"] = offerMedia["protocol"]
    o["connection"] = JObj([("ip", "127.0.0.1"), ("version", 4)])
    o["port"] = 7
    o["direction"] = "recvonly"
    let rtp = JList(), rtcpFb = JList(), fmtp = JList()
    o["rtp"] = rtp; o["rtcpFb"] = rtcpFb; o["fmtp"] = fmtp
    let answerCodecs = answerRtpParameters.objs("codecs")
    for codec in answerCodecs {
        let r = JObj([("payload", codec["payloadType"]), ("codec", codecName(codec)), ("rate", codec["clockRate"])])
        if (codec.int("channels") ?? 0) > 1 { r["encoding"] = codec["channels"] }
        rtp.append(r)
        let codecParameters = (codec.obj("parameters") ?? JObj()).deepCopy()
        var feedback = (codec.list("rtcpFeedback") ?? JList()).deepCopy().objs
        if let codecOptions, let offerCodec = offerRtpParameters.objs("codecs").first(where: { sameJSON($0["payloadType"], codec["payloadType"]) }) {
            switch (codec.str("mimeType") ?? "").lowercased() {
            case "audio/opus", "audio/multiopus":
                let op = offerCodec.obj("parameters")!
                if codecOptions["opusStereo"] != nil { let v = codecOptions.bool("opusStereo") == true ? 1 : 0; op["sprop-stereo"] = v; codecParameters["stereo"] = v }
                if codecOptions["opusFec"] != nil { let v = codecOptions.bool("opusFec") == true ? 1 : 0; op["useinbandfec"] = v; codecParameters["useinbandfec"] = v }
                if codecOptions["opusDtx"] != nil { let v = codecOptions.bool("opusDtx") == true ? 1 : 0; op["usedtx"] = v; codecParameters["usedtx"] = v }
                if let v = codecOptions["opusMaxPlaybackRate"] { codecParameters["maxplaybackrate"] = v }
                if let v = codecOptions["opusMaxAverageBitrate"] { codecParameters["maxaveragebitrate"] = v }
                if let v = codecOptions["opusPtime"] { op["ptime"] = v; codecParameters["ptime"] = v }
                if codecOptions.bool("opusNack") != true {
                    offerCodec["rtcpFeedback"] = JList(offerCodec.objs("rtcpFeedback").filter { $0.str("type") != "nack" || !falsy($0["parameter"]) })
                    feedback = feedback.filter { $0.str("type") != "nack" || !falsy($0["parameter"]) }
                }
            case "video/vp8", "video/vp9", "video/h264", "video/h265", "video/av1":
                if let v = codecOptions["videoGoogleStartBitrate"] { codecParameters["x-google-start-bitrate"] = v }
                if let v = codecOptions["videoGoogleMaxBitrate"] { codecParameters["x-google-max-bitrate"] = v }
                if let v = codecOptions["videoGoogleMinBitrate"] { codecParameters["x-google-min-bitrate"] = v }
            default: break
            }
        }
        let cfg = config(codecParameters)
        if !cfg.isEmpty { fmtp.append(JObj([("payload", codec["payloadType"]), ("config", cfg)])) }
        for fb in feedback { rtcpFb.append(JObj([("payload", codec["payloadType"]), ("type", fb["type"]), ("subtype", fb["parameter"])])) }
    }
    o["payloads"] = answerCodecs.map { "\($0["payloadType"] ?? "")" }.joined(separator: " ")
    let ext = JList()
    o["ext"] = ext
    for e in answerRtpParameters.objs("headerExtensions") where offerMedia.objs("ext").contains(where: { $0.str("uri") == e.str("uri") }) {
        ext.append(JObj([("uri", e["uri"]), ("value", e["id"])]))
    }
    if offerMedia.str("extmapAllowMixed") == "extmap-allow-mixed" { o["extmapAllowMixed"] = "extmap-allow-mixed" }
    o["rtcpMux"] = "rtcp-mux"
    o["rtcpRsize"] = "rtcp-rsize"
    return MediaSection(o)
}

/// The offer for a track the phone receives: the server describing what it will send.
func offerMediaSection(ice: JObj?, candidates: JList?, dtls: JObj?, mid: String, kind: String, offerRtpParameters: JObj, streamId: String, trackId: String) -> MediaSection {
    let o = MediaSection.base(ice: ice, candidates: candidates, dtls: dtls, offer: true)
    o["mid"] = mid
    o["type"] = kind
    o["connection"] = JObj([("ip", "127.0.0.1"), ("version", 4)])
    o["protocol"] = "UDP/TLS/RTP/SAVPF"
    o["port"] = 7
    o["extmapAllowMixed"] = "extmap-allow-mixed"
    o["direction"] = "sendonly"
    let rtp = JList(), rtcpFb = JList(), fmtp = JList()
    o["rtp"] = rtp; o["rtcpFb"] = rtcpFb; o["fmtp"] = fmtp
    o["msid"] = JList([JObj([("id", streamId), ("appdata", trackId)])])
    let codecs = offerRtpParameters.objs("codecs")
    for codec in codecs {
        let r = JObj([("payload", codec["payloadType"]), ("codec", codecName(codec)), ("rate", codec["clockRate"])])
        if (codec.int("channels") ?? 0) > 1 { r["encoding"] = codec["channels"] }
        rtp.append(r)
        let cfg = config(codec.obj("parameters") ?? JObj())
        if !cfg.isEmpty { fmtp.append(JObj([("payload", codec["payloadType"]), ("config", cfg)])) }
        for fb in codec.objs("rtcpFeedback") { rtcpFb.append(JObj([("payload", codec["payloadType"]), ("type", fb["type"]), ("subtype", fb["parameter"])])) }
    }
    o["payloads"] = codecs.map { "\($0["payloadType"] ?? "")" }.joined(separator: " ")
    o["ext"] = JList(offerRtpParameters.objs("headerExtensions").map { JObj([("uri", $0["uri"]), ("value", $0["id"])]) })
    o["rtcpMux"] = "rtcp-mux"
    o["rtcpRsize"] = "rtcp-rsize"
    let enc = offerRtpParameters.objs("encodings").first ?? JObj()
    let ssrc = enc["ssrc"]
    let rtxSsrc = enc.obj("rtx")?["ssrc"]
    let cname = offerRtpParameters.obj("rtcp")?["cname"]
    let ssrcs = JList(), groups = JList()
    o["ssrcs"] = ssrcs; o["ssrcGroups"] = groups
    if ssrc != nil, !falsy(cname) { ssrcs.append(JObj([("id", ssrc), ("attribute", "cname"), ("value", cname)])) }
    if let rtxSsrc {
        if !falsy(cname) { ssrcs.append(JObj([("id", rtxSsrc), ("attribute", "cname"), ("value", cname)])) }
        if let ssrc { groups.append(JObj([("semantics", "FID"), ("ssrcs", "\(ssrc) \(rtxSsrc)")])) }
    }
    return MediaSection(o, isOffer: true)
}

/// The whole remote SDP for one transport. Sections are only ever added, paused, resumed or closed (a closed one is reused by the next
/// track), so the `m=` lines keep their order, as WebRTC requires.
final class RemoteSdp {
    private var ice: JObj
    private let candidates: JList
    private let dtls: JObj
    private let sdp = JObj()
    private var sections: [MediaSection] = []
    private var midToIndex: [String: Int] = [:]
    private var firstMid: String?

    init(iceParameters: JObj, iceCandidates: JList, dtlsParameters: JObj) {
        ice = iceParameters
        candidates = iceCandidates
        dtls = dtlsParameters
        let fp = dtlsParameters.objs("fingerprints").last!
        sdp["version"] = 0
        sdp["origin"] = JObj([("address", "0.0.0.0"), ("ipVer", 4), ("netType", "IN"), ("sessionId", "10000"), ("sessionVersion", 0), ("username", "mediasoup-client")])
        sdp["name"] = "-"
        sdp["timing"] = JObj([("start", 0), ("stop", 0)])
        sdp["media"] = JList()
        sdp["iceOptions"] = "ice2"
        if iceParameters.bool("iceLite") == true { sdp["icelite"] = "ice-lite" }
        sdp["fingerprint"] = JObj([("type", fp["algorithm"]), ("hash", fp["value"])])
        sdp["groups"] = JList([JObj([("type", "BUNDLE"), ("mids", "")])])
    }

    func updateIceParameters(_ p: JObj) {
        ice = p
        if p.bool("iceLite") == true { sdp["icelite"] = "ice-lite" } else { sdp.remove("icelite") }
        for s in sections { s.setIceParameters(p) }
    }

    func updateDtlsRole(_ role: String) {
        dtls["role"] = role
        for s in sections { s.setDtlsRole(role) }
    }

    func setSessionExtmapAllowMixed() { sdp["extmapAllowMixed"] = "extmap-allow-mixed" }

    /// Where the next sent track goes: in a closed section's place if there is one.
    func nextMediaSectionIdx() -> (idx: Int, reuseMid: String?) {
        for i in sections.indices where sections[i].closed { return (i, sections[i].mid) }
        return (sections.count, nil)
    }

    func send(offerMedia: JObj, reuseMid: String?, offerRtpParameters: JObj, answerRtpParameters: JObj, codecOptions: JObj?) {
        let s = answerMediaSection(ice: ice, candidates: candidates, dtls: dtls, offerMedia: offerMedia, offerRtpParameters: offerRtpParameters, answerRtpParameters: answerRtpParameters, codecOptions: codecOptions)
        // The dependency descriptor only works with codecs that carry it. This server offers neither, so it is never advertised.
        let hasDd = s.object.objs("rtp").contains { ["av1", "h264"].contains(($0.str("codec") ?? "").lowercased()) }
        if !hasDd { s.object["ext"] = JList(s.object.objs("ext").filter { $0.str("uri") != "https://aomediacodec.github.io/av1-rtp-spec/#dependency-descriptor-rtp-header-extension" }) }
        if let reuseMid { replace(s, reuseMid: reuseMid) }
        else if midToIndex[s.mid] == nil { add(s) }
        else { replace(s, reuseMid: nil) }
    }

    func receive(mid: String, kind: String, offerRtpParameters: JObj, streamId: String, trackId: String) {
        setSessionExtmapAllowMixed()
        let s = offerMediaSection(ice: ice, candidates: candidates, dtls: dtls, mid: mid, kind: kind, offerRtpParameters: offerRtpParameters, streamId: streamId, trackId: trackId)
        if let old = sections.first(where: { $0.closed }) { replace(s, reuseMid: old.mid) } else { add(s) }
    }

    private func find(_ mid: String) -> MediaSection? { midToIndex[mid].map { sections[$0] } }

    func pauseMediaSection(_ mid: String) { find(mid)?.pause() }
    func resumeSendingMediaSection(_ mid: String) { find(mid)?.object["direction"] = "recvonly" }
    func resumeReceivingMediaSection(_ mid: String) { find(mid)?.object["direction"] = "sendonly" }

    /// Closes a section. The first one cannot go (the bundle hangs on it), so it is disabled instead: false then.
    func closeMediaSection(_ mid: String) -> Bool {
        guard let s = find(mid) else { return false }
        if mid == firstMid {
            s.disable()
            return false
        }
        s.close()
        bundleMids()
        return true
    }

    func getSdp() -> String {
        let origin = sdp.obj("origin")!
        origin["sessionVersion"] = (origin.int("sessionVersion") ?? 0) + 1
        return writeSdp(sdp)
    }

    private func add(_ s: MediaSection) {
        if firstMid == nil { firstMid = s.mid }
        sections.append(s)
        midToIndex[s.mid] = sections.count - 1
        sdp.list("media")!.append(s.object)
        bundleMids()
    }

    private func replace(_ s: MediaSection, reuseMid: String?) {
        if let reuseMid, let i = midToIndex[reuseMid] {
            let old = sections[i]
            sections[i] = s
            midToIndex[old.mid] = nil
            midToIndex[s.mid] = i
            sdp.list("media")![i] = s.object
            bundleMids()
        } else if let i = midToIndex[s.mid] {
            sections[i] = s
            sdp.list("media")![i] = s.object
        }
    }

    private func bundleMids() {
        sdp.objs("groups")[0]["mids"] = sections.filter { !$0.closed }.map { $0.mid }.joined(separator: " ")
    }
}
