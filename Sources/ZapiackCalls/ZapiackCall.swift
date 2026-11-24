import Foundation
import ZapiackCore
import ZapiackRealtime

// A call: join a room, send the microphone, camera and screen, and receive everyone else's.
//
// Your server makes the room and a token for each person (POST /v1/calls/rooms, POST /v1/calls/tokens, or POST /v1/calls to ring someone)
// and gives the token to the app, so the API key never reaches the phone.
//
//     let call = ZapiackCalls.makeCall { try await myServer.callToken() }
//     await call.onTrack { track in show(track) }
//     try await call.join()
//     try await call.enableMicrophone()
//     try await call.enableCamera()
//
// What a person may send comes from their token: a listener can only receive. The same signalling and the same server requests as the
// web, React Native, Flutter and Android clients.

/// What a track is: a microphone, a camera, or a shared screen.
public enum TrackSource: String, Sendable { case audio, video, screen }

public enum CallRole: String, Sendable { case host, speaker, listener }

public enum CallState: Sendable { case idle, joining, joined, reconnecting, closed }

public struct CallPeer: Equatable, Sendable {
    public let identity: String
    public let role: CallRole
}

/// Someone else's audio, video or screen. `track.native` is the engine's own track: give it to a video view; audio plays by itself.
public struct RemoteTrack {
    public let identity: String
    public let source: TrackSource
    public let track: MediaTrack
    public let producerId: String
}

public struct TrackEnded: Equatable, Sendable {
    public let identity: String
    public let source: TrackSource
    public let producerId: String
}

public struct TrackPaused: Equatable, Sendable {
    public let identity: String
    public let source: TrackSource
    public let producerId: String
    public let paused: Bool
}

public struct CallStats: Equatable, Sendable {
    public let identity: String
    public let source: TrackSource
    public let bytesReceived: Int
    public let packetsReceived: Int
    public let packetsLost: Int
    public let jitter: Double
}

/// What a call needs from the phone besides the connection: the microphone, the camera, the screen and the speaker.
public protocol CallMedia: AnyObject {
    func microphone() async throws -> MediaTrack
    /// The front camera when `front` is true, otherwise the back one.
    func camera(front: Bool) async throws -> MediaTrack
    /// Asks the person to share their screen.
    func screen() async throws -> MediaTrack
    func setSpeaker(_ on: Bool)
    func switchCamera(_ track: MediaTrack)
}

/// The signalling line, as a call uses it. `RealtimeSignal` is the real one; tests give a fake.
protocol CallSignal: AnyObject, Sendable {
    func connect() async throws
    func disconnect() async
    func request(_ method: String, _ data: JObj) async throws -> JObj
    func subscribe(_ channel: String, _ handler: @escaping @Sendable (RealtimeMessage) -> Void) async -> RealtimeSubscription
    func addStateListener(_ fn: @escaping @Sendable (RealtimeState) -> Void) async -> RealtimeSubscription
}

final class RealtimeSignal: CallSignal, @unchecked Sendable {
    private let rt: ZapiackRealtime
    init(_ rt: ZapiackRealtime) { self.rt = rt }

    func connect() async throws { try await rt.connect() }
    func disconnect() async { await rt.disconnect() }

    func request(_ method: String, _ data: JObj) async throws -> JObj {
        do {
            let r = try await rt.request(method, data: toJSONValue(data))
            return (toJ(r) as? JObj) ?? JObj()
        } catch let e as RealtimeError {
            throw CallError(e.message, reason: e.reason)
        }
    }

    func subscribe(_ channel: String, _ handler: @escaping @Sendable (RealtimeMessage) -> Void) async -> RealtimeSubscription { await rt.subscribe(channel, handler: handler) }
    func addStateListener(_ fn: @escaping @Sendable (RealtimeState) -> Void) async -> RealtimeSubscription { await rt.addStateListener(fn) }
}

private func roleOf(_ v: Any?) -> CallRole { CallRole(rawValue: (v as? String) ?? "") ?? .speaker }
private func sourceOf(_ v: Any?) -> TrackSource { TrackSource(rawValue: (v as? String) ?? "") ?? .video }

/// What the engine and the signalling line tell the call, in the order it happened: handled one at a time, so "disconnected, then connected"
/// is never read the other way round.
private enum CallEvent: @unchecked Sendable {
    case room(RealtimeMessage)
    case line(RealtimeState)
    case transport(Transport, String)
}

public actor ZapiackCall {
    private let events: AsyncStream<CallEvent>.Continuation
    private let eventStream: AsyncStream<CallEvent>
    private var pump: Task<Void, Never>?
    private let signal: CallSignal
    private let media: CallMedia
    private let device: Device
    private let forceTcp: Bool
    private var frontCamera: Bool
    private let disconnectedGrace: TimeInterval
    private let resyncEvery: TimeInterval
    private var resyncTask: Task<Void, Never>?

    private var sendT: Transport?
    private var recvT: Transport?
    private var producers: [TrackSource: Producer] = [:]
    private var producerOrder: [TrackSource] = []
    private var consumers: [String: (consumer: Consumer, identity: String, source: TrackSource)] = [:]
    private var peers: [String: CallPeer] = [:]
    private var fetching: Set<String> = []
    private var lapse: [String: Task<Void, Never>] = [:]
    private var joined: JObj?
    private var roomSub: RealtimeSubscription?
    private var stateSub: RealtimeSubscription?
    private var wasConnected = false
    private var resyncing = false
    private var speaker = false

    public private(set) var state: CallState = .idle

    private var trackHandler: (@Sendable (RemoteTrack) -> Void)?
    private var endedTrackHandler: (@Sendable (TrackEnded) -> Void)?
    private var pausedHandler: (@Sendable (TrackPaused) -> Void)?
    private var peerJoinedHandler: (@Sendable (CallPeer) -> Void)?
    private var peerLeftHandler: (@Sendable (String) -> Void)?
    private var endedHandler: (@Sendable (String) -> Void)?
    private var errorHandler: (@Sendable (CallError) -> Void)?
    private var stateHandler: (@Sendable (CallState) -> Void)?

    /// A call over the Zapiack connection `realtime`, on the engine `factory`.
    public init(realtime: ZapiackRealtime, factory: LinkFactory, media: CallMedia, forceTcp: Bool = false, frontCamera: Bool = true) {
        self.init(signal: RealtimeSignal(realtime), factory: factory, media: media, forceTcp: forceTcp, frontCamera: frontCamera, disconnectedGrace: 4, resyncEvery: 30)
    }

    init(signal: CallSignal, factory: LinkFactory, media: CallMedia, forceTcp: Bool = false, frontCamera: Bool = true, disconnectedGrace: TimeInterval = 4, resyncEvery: TimeInterval = 30) {
        self.signal = signal
        self.media = media
        self.device = Device(factory)
        self.forceTcp = forceTcp
        self.frontCamera = frontCamera
        self.disconnectedGrace = disconnectedGrace
        self.resyncEvery = resyncEvery
        let (stream, continuation) = AsyncStream<CallEvent>.makeStream()
        eventStream = stream
        events = continuation
    }

    private func startPump() {
        guard pump == nil else { return }
        let stream = eventStream
        pump = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handle(event)
            }
        }
    }

    private func handle(_ event: CallEvent) async {
        switch event {
        case .room(let m): await onRoomEvent(m)
        case .line(let s): await onLine(s)
        case .transport(let t, let s): onTransportState(t, s)
        }
    }

    // MARK: handlers

    /// Someone's track arrived.
    public func onTrack(_ fn: (@Sendable (RemoteTrack) -> Void)?) { trackHandler = fn }
    /// Someone stopped sending a track, or left.
    public func onTrackEnded(_ fn: (@Sendable (TrackEnded) -> Void)?) { endedTrackHandler = fn }
    /// Someone muted or unmuted a track. The track stays; what it carries is silence or a frozen picture.
    public func onPaused(_ fn: (@Sendable (TrackPaused) -> Void)?) { pausedHandler = fn }
    public func onPeerJoined(_ fn: (@Sendable (CallPeer) -> Void)?) { peerJoinedHandler = fn }
    public func onPeerLeft(_ fn: (@Sendable (String) -> Void)?) { peerLeftHandler = fn }
    /// The room was ended, or the line was lost for good. The call is already closed when this fires.
    public func onEnded(_ fn: (@Sendable (String) -> Void)?) { endedHandler = fn }
    /// A problem worth showing: a track that could not be played, or a refused request.
    public func onError(_ fn: (@Sendable (CallError) -> Void)?) { errorHandler = fn }
    public func onStateChange(_ fn: (@Sendable (CallState) -> Void)?) { stateHandler = fn }

    public var role: CallRole? { joined.map { roleOf($0["role"]) } }
    public var roomId: String? { joined?.str("roomId") }
    /// Who else is in the room now.
    public var members: [CallPeer] { peers.values.sorted { $0.identity < $1.identity } }
    /// What is being sent now.
    public var sending: [TrackSource] { producerOrder }

    private func set(_ s: CallState) {
        state = s
        stateHandler?(s)
    }

    // MARK: joining

    /// Connects, joins the room the token is for, and starts receiving what the others are sending.
    @discardableResult
    public func join() async throws -> (role: CallRole, roomId: String, members: [CallPeer]) {
        if state == .joined { return (role!, roomId!, members) }
        set(.joining)
        do {
            try await signal.connect()
            let reply = try await signal.request("media.join", JObj())
            joined = reply
            if !device.loaded, let caps = reply.obj("routerRtpCapabilities") { try await device.load(caps) }
            startPump()
            let events = self.events
            roomSub = await signal.subscribe("call:\(reply.str("roomId") ?? "")") { m in events.yield(.room(m)) }
            stateSub = await signal.addStateListener { s in events.yield(.line(s)) }
            wasConnected = true
            if speaker { media.setSpeaker(true) }
            // Someone may have started sending between the answer and the subscribe. Joining again is harmless and returns who is here now.
            let fresh = try await signal.request("media.join", JObj())
            try await reconcile(fresh.objs("peers"))
            set(.joined)
            startResync()
            return (role!, roomId!, members)
        } catch {
            await teardown()
            set(.closed)
            throw error
        }
    }

    // MARK: sending

    /// Turns the microphone on and sends it.
    @discardableResult
    public func enableMicrophone(_ track: MediaTrack? = nil) async throws -> MediaTrack {
        let t: MediaTrack
        if let track { t = track } else { t = try await media.microphone() }
        try await send(.audio, t)
        return t
    }

    /// Turns the camera on and sends it. The front one, unless the call was made with `frontCamera: false`.
    @discardableResult
    public func enableCamera(_ track: MediaTrack? = nil) async throws -> MediaTrack {
        let t: MediaTrack
        if let track { t = track } else { t = try await media.camera(front: frontCamera) }
        try await send(.video, t)
        return t
    }

    /// Shares the phone's screen. iOS needs a broadcast extension for this: see the README.
    @discardableResult
    public func shareScreen(_ track: MediaTrack? = nil) async throws -> MediaTrack {
        let t: MediaTrack
        if let track { t = track } else { t = try await media.screen() }
        t.onEnded = { [weak self] in Task { try? await self?.stop(.screen) } }
        try await send(.screen, t)
        return t
    }

    /// Mutes or unmutes what is being sent. Nothing is sent while muted, and the others are told.
    public func setMuted(_ source: TrackSource, _ muted: Bool) async throws {
        guard let p = producers[source] else { return }
        if muted { p.pause() } else { p.resume() }
        let d = JObj(); d["producerId"] = p.id
        _ = try await signal.request(muted ? "media.pauseProducer" : "media.resumeProducer", d)
    }

    public func isMuted(_ source: TrackSource) -> Bool { producers[source]?.paused ?? false }

    /// Flips between the front and back camera while the camera is on, without interrupting what is being sent.
    public func switchCamera() throws {
        guard let p = producers[.video] else { throw CallError("The camera is not on.") }
        media.switchCamera(p.track)
        frontCamera.toggle()
    }

    /// Plays sound through the loudspeaker (true) or the earpiece (false). Remembered across a reconnect.
    public func setSpeaker(_ on: Bool) {
        speaker = on
        media.setSpeaker(on)
    }

    /// Stops sending a track and lets go of the device (the camera light goes off).
    public func stop(_ source: TrackSource) async throws {
        guard let p = producers.removeValue(forKey: source) else { return }
        producerOrder.removeAll { $0 == source }
        await p.close()
        let d = JObj(); d["producerId"] = p.id
        _ = try? await signal.request("media.closeProducer", d)
    }

    /// What is arriving now, one entry per track: bytes, packets, losses and jitter. For a quality indicator, or to see that media is really flowing.
    public func stats() async -> [CallStats] {
        var out: [CallStats] = []
        for c in consumers.values {
            var bytes = 0, packets = 0, lost = 0
            var jitter = 0.0
            for r in (try? await c.consumer.stats()) ?? [] where r["type"] as? String == "inbound-rtp" {
                bytes += (r["bytesReceived"] as? NSNumber)?.intValue ?? 0
                packets += (r["packetsReceived"] as? NSNumber)?.intValue ?? 0
                lost += (r["packetsLost"] as? NSNumber)?.intValue ?? 0
                jitter = max(jitter, (r["jitter"] as? NSNumber)?.doubleValue ?? 0)
            }
            out.append(CallStats(identity: c.identity, source: c.source, bytesReceived: bytes, packetsReceived: packets, packetsLost: lost, jitter: jitter))
        }
        return out
    }

    /// Everything the engine reports about the connection that receives (or sends): candidate pairs, transport, streams. For diagnosing.
    public func connectionStats(receiving: Bool = true) async -> [[String: Any]] { await (receiving ? recvT : sendT)?.stats() ?? [] }

    /// Leaves the room and lets go of the camera, the microphone and the connection.
    public func leave() async {
        if state == .closed || state == .idle { return }
        _ = try? await signal.request("media.leave", JObj())
        await teardown()
        set(.closed)
    }

    // MARK: transports

    private func transport(_ direction: String) async throws -> Transport {
        if let held = direction == "send" ? sendT : recvT, !held.closed { return held }
        let info = try await signal.request("media.createTransport", { let d = JObj(); d["direction"] = direction; return d }())
        var options = TransportOptions(id: info.str("id") ?? "", iceParameters: info.obj("iceParameters") ?? JObj(), iceCandidates: info.list("iceCandidates") ?? JList(), dtlsParameters: info.obj("dtlsParameters") ?? JObj())
        options.iceServers = (joined?.objs("iceServers") ?? []).map { fromJ($0) as? [String: Any] ?? [:] }
        options.iceTransportPolicy = forceTcp ? "relay" : "all"
        let t = device.makeTransport(direction: direction, options)
        let signal = self.signal
        t.onConnect = { dtls in
            let d = JObj(); d["transportId"] = t.id; d["dtlsParameters"] = dtls
            _ = try await signal.request("media.connectTransport", d)
        }
        if direction == "send" {
            t.onProduce = { kind, rtpParameters, appData in
                let d = JObj(); d["transportId"] = t.id; d["kind"] = appData.str("source") ?? kind; d["rtpParameters"] = rtpParameters
                return try await signal.request("media.produce", d).str("id") ?? ""
            }
        }
        let events = self.events
        t.onConnectionStateChange = { s in events.yield(.transport(t, s)) }
        if direction == "send" { sendT = t } else { recvT = t }
        return t
    }

    /// A path that failed is restarted with fresh ICE parameters from the server. One that is only `disconnected` (a phone moving from
    /// Wi-Fi to mobile data) gets a few seconds to recover by itself first.
    private func onTransportState(_ t: Transport, _ s: String) {
        lapse[t.id]?.cancel()
        lapse[t.id] = nil
        switch s {
        case "failed":
            Task { await self.restartIce(t) }
        case "disconnected":
            let grace = disconnectedGrace
            lapse[t.id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.restartIceAfterGrace(t)
            }
        default: break
        }
    }

    private func restartIceAfterGrace(_ t: Transport) async {
        lapse[t.id] = nil
        if !t.closed { await restartIce(t) }
    }

    private func restartIce(_ t: Transport) async {
        do {
            let d = JObj(); d["transportId"] = t.id
            let r = try await signal.request("media.restartIce", d)
            try await t.restartIce(r.obj("iceParameters") ?? JObj())
        } catch {
            errorHandler?(error as? CallError ?? CallError("\(error)"))
        }
    }

    private func send(_ source: TrackSource, _ track: MediaTrack) async throws {
        guard state == .joined else { throw CallError("Join the call first.") }
        if role == .listener { throw CallError("Your role in this call can only listen.", reason: "forbidden") }
        // Sending the same thing again replaces it: the old track is closed first.
        if producers[source] != nil { try await stop(source) }
        let t = try await transport("send")
        let options = JObj()
        if source == .audio { options["opusDtx"] = true; options["opusFec"] = true }
        let app = JObj(); app["source"] = source.rawValue
        let producer = try await t.produce(track: track, appData: app, maxBitrate: source == .audio ? 64_000 : source == .screen ? 2_500_000 : 1_200_000, codecOptions: source == .audio ? options : nil)
        track.onEnded = { [weak self] in Task { try? await self?.stop(source) } }
        producers[source] = producer
        producerOrder.append(source)
    }

    // MARK: receiving

    private func reconcile(_ list: [JObj]) async throws {
        let here = Set(list.compactMap { $0.str("identity") })
        for p in list {
            guard let id = p.str("identity"), peers[id] == nil else { continue }
            let peer = CallPeer(identity: id, role: roleOf(p["role"]))
            peers[id] = peer
            peerJoinedHandler?(peer)
        }
        for id in Array(peers.keys) where !here.contains(id) {
            peers[id] = nil
            await dropFrom(id)
            peerLeftHandler?(id)
        }
        let live = Set(list.flatMap { $0.objs("producers").compactMap { $0.str("id") } })
        for (producerId, c) in consumers where !live.contains(producerId) { await endTrack(producerId, c.identity, c.source) }
        for p in list {
            for pr in p.objs("producers") {
                await consume(pr.str("id") ?? "", p.str("identity") ?? "", sourceOf(pr["kind"]), paused: pr.bool("paused") == true)
            }
        }
    }

    private func consume(_ producerId: String, _ identity: String, _ kind: TrackSource, paused: Bool = false) async {
        if consumers[producerId] != nil || fetching.contains(producerId) { return }
        fetching.insert(producerId)
        defer { fetching.remove(producerId) }
        do {
            let t = try await transport("recv")
            let ask = JObj(); ask["producerId"] = producerId; ask["rtpCapabilities"] = device.rtpCapabilities
            let r = try await signal.request("media.consume", ask)
            let source = sourceOf(r["source"])
            let who = r.str("identity") ?? identity
            let app = JObj(); app["source"] = source.rawValue
            let consumer = try await t.consume(id: r.str("id") ?? "", producerId: r.str("producerId") ?? producerId, kind: r.str("kind") ?? "", rtpParameters: r.obj("rtpParameters") ?? JObj(), appData: app)
            consumers[producerId] = (consumer, who, source)
            // The server made it paused so nothing is lost before the player is ready; it starts now.
            let resume = JObj(); resume["consumerId"] = consumer.id
            _ = try await signal.request("media.resumeConsumer", resume)
            trackHandler?(RemoteTrack(identity: who, source: source, track: consumer.track, producerId: producerId))
            if paused { pausedHandler?(TrackPaused(identity: who, source: source, producerId: producerId, paused: true)) }
            consumer.onTransportClose = { [weak self] in Task { await self?.endTrack(producerId, who, source) } }
        } catch {
            errorHandler?(error as? CallError ?? CallError("Could not play \(identity)'s \(kind.rawValue): \(error)"))
        }
    }

    private func endTrack(_ producerId: String, _ identity: String, _ source: TrackSource) async {
        guard let c = consumers.removeValue(forKey: producerId) else { return }
        await c.consumer.close()
        endedTrackHandler?(TrackEnded(identity: identity, source: source, producerId: producerId))
    }

    private func dropFrom(_ identity: String) async {
        for (id, c) in consumers where c.identity == identity { await endTrack(id, c.identity, c.source) }
    }

    private func onRoomEvent(_ m: RealtimeMessage) async {
        let d = (toJ(m.data) as? JObj) ?? JObj()
        let me = joined?.str("identity")
        switch m.event {
        case "peerJoined":
            if let id = d.str("identity"), id != me, peers[id] == nil {
                let peer = CallPeer(identity: id, role: roleOf(d["role"]))
                peers[id] = peer
                peerJoinedHandler?(peer)
            }
        case "peerLeft":
            if let id = d.str("identity"), peers.removeValue(forKey: id) != nil {
                await dropFrom(id)
                peerLeftHandler?(id)
            }
        case "newProducer":
            if d.str("identity") != me { await consume(d.str("producerId") ?? "", d.str("identity") ?? "", sourceOf(d["kind"])) }
        case "producerClosed":
            if let id = d.str("producerId"), let c = consumers[id] { await endTrack(id, c.identity, c.source) }
        case "producerPaused":
            if let id = d.str("producerId"), let c = consumers[id] { pausedHandler?(TrackPaused(identity: c.identity, source: c.source, producerId: id, paused: d.bool("paused") == true)) }
        case "roomEnded", "roomEnding":
            let reason = d.str("reason") ?? "ended"
            await teardown()
            set(.closed)
            endedHandler?(reason)
        default: break
        }
    }

    // MARK: catching up

    /// Room events travel over best-effort publish and subscribe, so a call does not rely on every one arriving: now and then it asks the
    /// server who is in the room and what they are sending, and catches up on anything it missed.
    private func startResync() {
        guard resyncTask == nil, resyncEvery > 0 else { return }
        let every = resyncEvery
        resyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.resync()
            }
        }
    }

    private func resync() async {
        guard state == .joined, !resyncing else { return }
        resyncing = true
        defer { resyncing = false }
        // A failed question is asked again next time; a line that is really gone is handled by `onLine`.
        guard let fresh = try? await signal.request("media.join", JObj()), state == .joined else { return }
        try? await reconcile(fresh.objs("peers"))
    }

    // MARK: the line coming and going

    /// The socket dropped and came back: take the place in the room again and see what changed while away.
    private func onLine(_ s: RealtimeState) async {
        if s == .reconnecting, state == .joined { set(.reconnecting) }
        if s == .closed, state != .closed, state != .idle {
            await teardown()
            set(.closed)
            endedHandler?("disconnected")
            return
        }
        guard s == .connected, wasConnected, state == .reconnecting, !resyncing else { return }
        resyncing = true
        defer { resyncing = false }
        do {
            let fresh = try await signal.request("media.join", JObj())
            set(.joined)
            for t in [sendT, recvT] { if let t, !t.closed { await restartIce(t) } }
            try await reconcile(fresh.objs("peers"))
        } catch {
            // The server no longer has this person (they were away too long): the call is over for them.
            await teardown()
            set(.closed)
            endedHandler?((error as? CallError)?.reason ?? "rejoin_failed")
        }
    }

    private func teardown() async {
        resyncTask?.cancel()
        resyncTask = nil
        roomSub?.cancel(); stateSub?.cancel()
        roomSub = nil; stateSub = nil
        for t in lapse.values { t.cancel() }
        lapse = [:]
        for p in producers.values { await p.close() }
        producers = [:]
        producerOrder = []
        for c in consumers.values { await c.consumer.close() }
        consumers = [:]
        await sendT?.close(); await recvT?.close()
        sendT = nil; recvT = nil
        peers = [:]
        await signal.disconnect()
    }
}
