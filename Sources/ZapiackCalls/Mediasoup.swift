import Foundation

// The mediasoup client's public pieces: a Device that knows what this phone can do, Transports that carry media, and the Producers and
// Consumers on them. Written for Zapiack against the mediasoup protocol, with no mediasoup library behind it.
//
// Derived from mediasoup-client (ISC licence, Copyright (c) 2015, Iñaki Baz Castillo and contributors).

/// What the phone and the router can both do.
final class Device {
    private let factory: LinkFactory
    private var router: JObj?
    private var recvCaps: JObj?

    init(_ factory: LinkFactory) { self.factory = factory }

    var loaded: Bool { recvCaps != nil }

    /// What this phone can receive, to hand to the server when asking for a track.
    var rtpCapabilities: JObj { recvCaps! }

    /// Learns what the engine can do and matches it with the router's capabilities (from `media.join`).
    func load(_ routerRtpCapabilities: JObj) async throws {
        if loaded { throw CallError("The device is already loaded.") }
        let r = routerRtpCapabilities.deepCopy()
        try validateAndNormalizeRtpCapabilities(r)
        let native = try localRtpCapabilities(parseSdp(try await factory.nativeOffer()))
        let ext = getExtendedRtpCapabilities(native.deepCopy(), r.deepCopy())
        let recv = getRecvRtpCapabilities(ext)
        try validateAndNormalizeRtpCapabilities(recv)
        router = r
        recvCaps = recv
    }

    /// Whether the router has a codec for `kind` that this phone can send.
    func canProduce(_ kind: String) -> Bool { router?.objs("codecs").contains { $0.str("kind") == kind } ?? false }

    func routerCapabilities() -> JObj { router!.deepCopy() }

    func makeTransport(direction: String, _ o: TransportOptions) -> Transport {
        Transport(device: self, link: factory.makeLink(iceServers: o.iceServers, iceTransportPolicy: o.iceTransportPolicy), direction: direction, options: o)
    }
}

/// Everything the server said about a transport, plus where to connect through.
struct TransportOptions {
    let id: String
    let iceParameters: JObj
    let iceCandidates: JList
    let dtlsParameters: JObj
    var iceServers: [[String: Any]] = []
    var iceTransportPolicy = "all"
}

final class Transport {
    let id: String
    let direction: String
    private let device: Device
    private let link: PeerLink
    private var handler: Handler!
    private let serial = Serial()
    private var producers: [String: Producer] = [:]
    private var consumers: [String: Consumer] = [:]

    private(set) var closed = false
    /// `new`, `connecting`, `connected`, `disconnected`, `failed` or `closed`.
    private(set) var connectionState = "new"

    /// Tell the server to connect this transport with these DTLS parameters. Called once, the first time anything uses it.
    var onConnect: ((JObj) async throws -> Void)?
    /// Tell the server a track is being sent; it answers with the id it gave it. Only on a sending transport.
    var onProduce: ((_ kind: String, _ rtpParameters: JObj, _ appData: JObj) async throws -> String)?
    var onConnectionStateChange: ((String) -> Void)?

    init(device: Device, link: PeerLink, direction: String, options o: TransportOptions) {
        self.device = device
        self.link = link
        self.direction = direction
        id = o.id
        handler = Handler(
            direction: direction,
            iceParameters: o.iceParameters.deepCopy(),
            iceCandidates: o.iceCandidates.deepCopy(),
            dtlsParameters: o.dtlsParameters.deepCopy(),
            link: link,
            getSendExtendedRtpCapabilities: { [weak device] native in getExtendedRtpCapabilities(native, device!.routerCapabilities()) },
            onConnect: { [weak self] dtls in
                guard let fn = self?.onConnect else { throw CallError("onConnect is not set: the transport cannot be connected.") }
                try await fn(dtls)
            }
        )
        link.onConnectionState = { [weak self] s in
            guard let self, !self.closed else { return }
            self.connectionState = s
            self.onConnectionStateChange?(s)
        }
    }

    /// Sends `track`. `appData` travels to the server with it (the app says what the track is: microphone, camera or screen).
    func produce(track: MediaTrack, appData: JObj = JObj(), maxBitrate: Int? = nil, codecOptions: JObj? = nil, streamId: String = "zapiack") async throws -> Producer {
        if closed { throw CallError("The transport is closed.") }
        guard direction == "send" else { throw CallError("Not a sending transport.") }
        guard let onProduce else { throw CallError("onProduce is not set.") }
        guard track.kind == "audio" || track.kind == "video" else { throw CallError("The track must be audio or video.") }
        guard device.canProduce(track.kind) else { throw CallError("Cannot send \(track.kind): the server has no codec for it.") }
        return try await serial.run { [self] in
            let r = try await handler.send(track: track, streamId: streamId, maxBitrate: maxBitrate, codecOptions: codecOptions)
            do {
                let id = try await onProduce(track.kind, r.rtpParameters, appData.deepCopy())
                let p = Producer(transport: self, id: id, localId: r.localId, track: track, appData: appData)
                producers[id] = p
                return p
            } catch {
                // The server refused it: take the section back out so the connection is as it was.
                try? await handler.stopSending(r.localId)
                throw error
            }
        }
    }

    /// Receives a track the server describes: the answer to `media.consume`.
    func consume(id: String, producerId: String, kind: String, rtpParameters: JObj, appData: JObj = JObj()) async throws -> Consumer {
        if closed { throw CallError("The transport is closed.") }
        guard direction == "recv" else { throw CallError("Not a receiving transport.") }
        let params = rtpParameters.deepCopy()
        guard try canReceive(params, device.rtpCapabilities) else { throw CallError("Cannot receive this track: the codec is not one this phone can take.") }
        return try await serial.run { [self] in
            let out = try await handler.receive([ReceiveItem(trackId: id, kind: kind, rtpParameters: params)])[0]
            let c = Consumer(transport: self, id: id, localId: out.localId, producerId: producerId, kind: kind, track: out.track, appData: appData)
            consumers[id] = c
            return c
        }
    }

    /// Negotiates again with fresh ICE parameters from the server: the way back after the network changed.
    func restartIce(_ iceParameters: JObj) async throws {
        if closed { throw CallError("The transport is closed.") }
        try await serial.run { [self] in try await handler.restartIce(iceParameters.deepCopy()) }
    }

    func stats() async -> [[String: Any]] { await handler.transportStats() }

    func close() async {
        if closed { return }
        closed = true
        connectionState = "closed"
        for p in Array(producers.values) { p.transportClosed() }
        for c in Array(consumers.values) { c.transportClosed() }
        producers = [:]
        consumers = [:]
        await handler.close()
    }

    fileprivate func dropProducer(_ id: String) { producers[id] = nil }
    fileprivate func dropConsumer(_ id: String) { consumers[id] = nil }
    fileprivate func stopSending(_ localId: String) async { _ = try? await serial.run { [self] in try await handler.stopSending(localId) } }
    fileprivate func stopReceiving(_ localId: String) async { _ = try? await serial.run { [self] in try await handler.stopReceiving([localId]) } }
    fileprivate func receiverStats(_ localId: String) async throws -> [[String: Any]] { try await handler.receiverStats(localId) }
}

final class Producer {
    private let transport: Transport
    let id: String
    private let localId: String
    let track: MediaTrack
    let appData: JObj
    private(set) var closed = false
    private(set) var paused = false
    var kind: String { track.kind }
    /// Called when the transport it was on has closed.
    var onTransportClose: (() -> Void)?

    init(transport: Transport, id: String, localId: String, track: MediaTrack, appData: JObj) {
        self.transport = transport; self.id = id; self.localId = localId; self.track = track; self.appData = appData
    }

    /// Sends nothing while paused (silence, or a frozen picture), without renegotiating.
    func pause() {
        if closed { return }
        paused = true
        track.isEnabled = false
    }

    func resume() {
        if closed { return }
        paused = false
        track.isEnabled = true
    }

    /// Stops sending and releases the track and the device behind it.
    func close() async {
        if closed { return }
        closed = true
        transport.dropProducer(id)
        track.stop()
        if !transport.closed { await transport.stopSending(localId) }
    }

    fileprivate func transportClosed() {
        if closed { return }
        closed = true
        track.stop()
        onTransportClose?()
    }
}

final class Consumer {
    private let transport: Transport
    let id: String
    private let localId: String
    let producerId: String
    let kind: String
    let track: MediaTrack
    let appData: JObj
    private(set) var closed = false
    var onTransportClose: (() -> Void)?

    init(transport: Transport, id: String, localId: String, producerId: String, kind: String, track: MediaTrack, appData: JObj) {
        self.transport = transport; self.id = id; self.localId = localId; self.producerId = producerId; self.kind = kind; self.track = track; self.appData = appData
    }

    /// Per-stream numbers from the engine: the report entries for this track.
    func stats() async throws -> [[String: Any]] { try await transport.receiverStats(localId) }

    func close() async {
        if closed { return }
        closed = true
        transport.dropConsumer(id)
        if !transport.closed { await transport.stopReceiving(localId) }
    }

    fileprivate func transportClosed() {
        if closed { return }
        closed = true
        onTransportClose?()
    }
}
