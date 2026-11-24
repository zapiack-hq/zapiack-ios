import Foundation

// The SDP the mediasoup protocol needs, read and written the way `sdp-transform` does: a session is an object, each media section is an
// object, and the keys are the same ones (`rtp`, `fmtp`, `rtcpFb`, `ext`, `ssrcs`, ...). That keeps this port line for line with the
// JavaScript client it must agree with, which the golden tests check.
//
// Only what an audio and video call uses is understood. Anything else in a local SDP is ignored.
//
// Derived from mediasoup-client (ISC licence, Copyright (c) 2015, Iñaki Baz Castillo and contributors) and sdp-transform (MIT).

/// A number when it reads back the same, as `sdp-transform` does: "111" is 111, "007" stays a string.
func toIntIfInt(_ v: String) -> Any {
    if let n = Int(v), String(n) == v { return n }
    if let d = Double(v), d.truncatingRemainder(dividingBy: 1) != 0, "\(d)" == v { return d }
    return v
}

/// `a=fmtp` configuration, `key=value;key=value`, as an object. Numbers stay numbers.
func parseParams(_ str: String) -> JObj {
    let out = JObj()
    for part in str.components(separatedBy: ";") {
        let expr = part.hasPrefix(" ") ? String(part.dropFirst()) : part
        if let eq = expr.firstIndex(of: "="), expr.index(after: eq) < expr.endIndex {
            out[String(expr[..<eq])] = toIntIfInt(String(expr[expr.index(after: eq)...]))
        } else if expr.count > 1 {
            out[expr] = ""
        }
    }
    return out
}

private func rx(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
private let rtpmapRx = rx("^rtpmap:(\\d+) ([\\w\\-.]*)(?:\\s*/(\\d*)(?:\\s*/(\\S*))?)?")
private let fmtpRx = rx("^fmtp:(\\d+) (.*)$")
private let rtcpFbRx = rx("^rtcp-fb:(\\*|\\d+) ([\\w\\-_]*)(?: ([\\w\\-_]*))?")
private let extmapRx = rx("^extmap:(\\d+)(?:/(\\w+))?(?: (urn:ietf:params:rtp-hdrext:encrypt))? (\\S*)(?: (\\S*))?")
private let ssrcRx = rx("^ssrc:(\\d+) ([\\w_\\-]*)(?::(.*))?")
private let ssrcGroupRx = rx("^ssrc-group:([\\x21\\x23\\x24\\x25\\x26\\x27\\x2A\\x2B\\x2D\\x2E\\w]*) (.*)")
private let fingerprintRx = rx("^fingerprint:(\\S*) (\\S*)")
private let groupRx = rx("^group:(\\S*)(?: (.*))?")
private let msidRx = rx("^msid:(\\S*) ?(\\S*)?")
private let connectionRx = rx("^IN IP(\\d) (\\S*)")
private let directions: Set<String> = ["sendrecv", "sendonly", "recvonly", "inactive"]

private func groups(_ r: NSRegularExpression, _ s: String) -> [String?]? {
    let ns = s as NSString
    guard let m = r.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
    return (0..<m.numberOfRanges).map { i in m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
}

/// Reads an SDP into the shape `sdp-transform` gives: session keys at the top, a `media` list below.
func parseSdp(_ sdp: String) -> JObj {
    let session = JObj()
    session["media"] = JList()
    var at = session
    for raw in sdp.components(separatedBy: CharacterSet(charactersIn: "\r\n")) where raw.count >= 3 {
        let chars = Array(raw)
        guard chars[1] == "=" else { continue }
        let type = chars[0]
        let content = String(raw.dropFirst(2))
        if type == "m" {
            let parts = content.components(separatedBy: " ")
            at = JObj()
            at["type"] = parts[0]
            at["port"] = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            at["protocol"] = parts.count > 2 ? parts[2] : ""
            at["payloads"] = parts.count > 3 ? parts[3...].joined(separator: " ") : ""
            session.list("media")!.append(at)
            continue
        }
        if type == "c" {
            if let g = groups(connectionRx, content) {
                let c = JObj(); c["version"] = Int(g[1]!)!; c["ip"] = g[2]!
                at["connection"] = c
            }
            continue
        }
        guard type == "a" else { continue }

        if let g = groups(rtpmapRx, content) {
            let r = JObj()
            r["payload"] = Int(g[1]!)!; r["codec"] = g[2]!
            if let rate = g[3] { r["rate"] = toIntIfInt(rate) }
            if let enc = g[4] { r["encoding"] = toIntIfInt(enc) }
            at.ensureList("rtp").append(r)
        } else if let g = groups(fmtpRx, content) {
            let f = JObj(); f["payload"] = Int(g[1]!)!; f["config"] = g[2]!
            at.ensureList("fmtp").append(f)
        } else if let g = groups(rtcpFbRx, content) {
            let f = JObj()
            f["payload"] = g[1] == "*" ? "*" : Int(g[1]!)!
            f["type"] = g[2]!
            if let sub = g[3] { f["subtype"] = sub }
            at.ensureList("rtcpFb").append(f)
        } else if let g = groups(extmapRx, content) {
            let e = JObj()
            e["value"] = Int(g[1]!)!
            if let d = g[2] { e["direction"] = d }
            if let enc = g[3] { e["encrypt-uri"] = enc }
            e["uri"] = g[4]!
            if let c = g[5] { e["config"] = c }
            at.ensureList("ext").append(e)
        } else if content == "extmap-allow-mixed" {
            at["extmapAllowMixed"] = "extmap-allow-mixed"
        } else if content.hasPrefix("setup:") {
            at["setup"] = String(content.dropFirst(6))
        } else if content.hasPrefix("mid:") {
            at["mid"] = String(content.dropFirst(4))
        } else if directions.contains(content) {
            at["direction"] = content
        } else if content.hasPrefix("ice-ufrag:") {
            at["iceUfrag"] = String(content.dropFirst(10))
        } else if content.hasPrefix("ice-pwd:") {
            at["icePwd"] = String(content.dropFirst(8))
        } else if let g = groups(msidRx, content) {
            let m = JObj(); m["id"] = g[1]!
            if let a = g[2], !a.isEmpty { m["appdata"] = a }
            at.ensureList("msid").append(m)
        } else if let g = groups(fingerprintRx, content) {
            let f = JObj(); f["type"] = g[1]!; f["hash"] = g[2]!
            at["fingerprint"] = f
        } else if let g = groups(ssrcGroupRx, content) {
            let s = JObj(); s["semantics"] = g[1]!; s["ssrcs"] = g[2]!
            at.ensureList("ssrcGroups").append(s)
        } else if let g = groups(ssrcRx, content) {
            let s = JObj(); s["id"] = Int(g[1]!)!; s["attribute"] = g[2]!
            if let v = g[3] { s["value"] = v }
            at.ensureList("ssrcs").append(s)
        } else if let g = groups(groupRx, content) {
            let x = JObj(); x["type"] = g[1]!; x["mids"] = g[2] ?? ""
            at.ensureList("groups").append(x)
        }
    }
    return session
}

private func s(_ v: Any?) -> String { v.map { "\($0)" } ?? "" }

/// Writes the session the way `sdp-transform` does, attribute for attribute in its order, with CRLF line ends.
func writeSdp(_ sdp: JObj) -> String {
    var out: [String] = ["v=\(s(sdp["version"] ?? 0))"]
    let o = sdp.obj("origin")!
    out.append("o=\(s(o["username"])) \(s(o["sessionId"])) \(s(o["sessionVersion"])) \(s(o["netType"])) IP\(s(o["ipVer"])) \(s(o["address"]))")
    out.append("s=\(s(sdp["name"]))")
    let t = sdp.obj("timing")!
    out.append("t=\(s(t["start"])) \(s(t["stop"]))")
    attributes(&out, sdp)
    for m in sdp.objs("media") {
        out.append("m=\(s(m["type"])) \(s(m["port"])) \(s(m["protocol"])) \(s(m["payloads"]))")
        if let c = m.obj("connection") { out.append("c=IN IP\(s(c["version"])) \(s(c["ip"]))") }
        attributes(&out, m)
    }
    return out.joined(separator: "\r\n") + "\r\n"
}

private func attributes(_ out: inout [String], _ m: JObj) {
    for r in m.objs("rtp") {
        out.append("a=rtpmap:\(s(r["payload"])) \(s(r["codec"]))/\(s(r["rate"]))" + (r["encoding"].map { "/\($0)" } ?? ""))
    }
    for f in m.objs("fmtp") { out.append("a=fmtp:\(s(f["payload"])) \(s(f["config"]))") }
    // A feedback with an empty parameter keeps its trailing space, as the JavaScript writer leaves it.
    for f in m.objs("rtcpFb") {
        out.append(f["subtype"] != nil ? "a=rtcp-fb:\(s(f["payload"])) \(s(f["type"])) \(s(f["subtype"]))" : "a=rtcp-fb:\(s(f["payload"])) \(s(f["type"]))")
    }
    for e in m.objs("ext") {
        out.append("a=extmap:\(s(e["value"]))" + (e["direction"].map { "/\($0)" } ?? "") + (e["encrypt-uri"].map { " \($0)" } ?? "") + " \(s(e["uri"]))" + (e["config"].map { " \($0)" } ?? ""))
    }
    if m["extmapAllowMixed"] != nil { out.append("a=extmap-allow-mixed") }
    if let v = m["setup"] { out.append("a=setup:\(v)") }
    if let v = m["mid"] { out.append("a=mid:\(v)") }
    for x in m.objs("msid") { out.append("a=msid:\(s(x["id"]))" + (x["appdata"].map { " \($0)" } ?? "")) }
    if let v = m["direction"] { out.append("a=\(v)") }
    if m["icelite"] != nil { out.append("a=ice-lite") }
    if let v = m["iceUfrag"] { out.append("a=ice-ufrag:\(v)") }
    if let v = m["icePwd"] { out.append("a=ice-pwd:\(v)") }
    if let fp = m.obj("fingerprint") { out.append("a=fingerprint:\(s(fp["type"])) \(s(fp["hash"]))") }
    for c in m.objs("candidates") {
        out.append("a=candidate:\(s(c["foundation"])) \(s(c["component"])) \(s(c["transport"])) \(s(c["priority"])) \(s(c["ip"])) \(s(c["port"])) typ \(s(c["type"]))" + (c["tcptype"].map { " tcptype \($0)" } ?? ""))
    }
    if m["endOfCandidates"] != nil { out.append("a=end-of-candidates") }
    if let v = m["iceOptions"] { out.append("a=ice-options:\(v)") }
    for x in m.objs("ssrcs") { out.append("a=ssrc:\(s(x["id"])) \(s(x["attribute"]))" + (x["value"].map { ":\($0)" } ?? "")) }
    for x in m.objs("ssrcGroups") { out.append("a=ssrc-group:\(s(x["semantics"])) \(s(x["ssrcs"]))") }
    for g in m.objs("groups") { out.append("a=group:\(s(g["type"])) \(s(g["mids"]))") }
    if m["rtcpMux"] != nil { out.append("a=rtcp-mux") }
    if m["rtcpRsize"] != nil { out.append("a=rtcp-rsize") }
}
