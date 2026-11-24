import Foundation
import ZapiackCore

// Zapiack Realtime: live messages over one WebSocket.
//
// Your server mints a short-lived token with its API key (POST /v1/realtime/tokens) and hands it to the app, so the API key never reaches
// the device. The client asks for a token every time it connects, so one that expires is simply replaced.
//
// It reconnects by itself with a growing, jittered pause, re-joins every channel and asks for what it missed since the last persisted
// message it saw, so a lost signal costs no messages.

public enum RealtimeState: Equatable, Sendable { case idle, connecting, connected, reconnecting, closed }

public struct RealtimeMessage: Equatable, Sendable {
    public var msgId: String
    public var ts: Double
    public var channel: String
    public var event: String
    public var data: JSONValue
    /// The user id (or connection id) of the sender.
    public var from: String?
    /// True when it was sent while this client was away and is being replayed.
    public var replayed: Bool

    public init(msgId: String, ts: Double, channel: String, event: String, data: JSONValue, from: String?, replayed: Bool) {
        self.msgId = msgId; self.ts = ts; self.channel = channel; self.event = event; self.data = data; self.from = from; self.replayed = replayed
    }
}

public struct PresenceMember: Equatable, Sendable {
    public var connId: String
    public var user: String?
    public var data: JSONValue
}

public struct PublishResult: Equatable, Sendable {
    public var msgId: String
    /// How many connections were subscribed when it was sent.
    public var delivered: Int
}

public struct RealtimeError: Error, Equatable, LocalizedError, Sendable {
    /// The server's code: 401 token, 403 not allowed, 410 could not replay, 413 too large, 429 slow down, 503 try again. 0 for a problem on this side.
    public var code: Int
    public var message: String
    /// For a failed `request`: the service's own word for it: `forbidden`, `invalid`, `no_route`, `timeout`, `rate_limited` or `internal`.
    public var reason: String? = nil
    public var errorDescription: String? { message }
}

/// One open line to the server. The default is a URLSession WebSocket; tests give a fake.
public protocol RealtimeSocket: AnyObject, Sendable {
    func send(_ text: String) async throws
    /// The next text frame; throws when the line has closed.
    func receive() async throws -> String
    func close()
}

public final class URLSessionSocket: RealtimeSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    public init(url: URL, session: URLSession = .shared) {
        task = session.webSocketTask(with: url)
        task.resume()
    }

    public func send(_ text: String) async throws { try await task.send(.string(text)) }

    public func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let s): return s
        case .data(let d): return String(decoding: d, as: UTF8.self)
        @unknown default: return ""
        }
    }

    public func close() { task.cancel(with: .normalClosure, reason: nil) }
}

public let defaultRealtimeURL = URL(string: "wss://rt.zapiack.com")!

public actor ZapiackRealtime {
    public typealias Handler = @Sendable (RealtimeMessage) -> Void

    private let getToken: @Sendable () async throws -> String
    private let url: URL
    private let heartbeat: TimeInterval
    private let backoff: ClosedRange<TimeInterval>
    private let ackTimeout: TimeInterval
    private let makeSocket: @Sendable (URL) -> RealtimeSocket
    private let maxOutbox = 100

    public private(set) var state: RealtimeState = .idle
    /// This connection's id, once connected. Other members use it to signal you.
    public private(set) var connectionId: String?

    private var socket: RealtimeSocket?
    /// Everything written to the line goes through here, one at a time, in the order it was asked for.
    private var writer: AsyncStream<String>.Continuation?
    private var generation = 0
    private var wanted = false
    private var attempt = 0
    private var refused = false
    private var heard = Date()
    private var nextId = 0
    private var ackSeq = 0
    private var outbox: [String] = []
    private var subs: [String: Sub] = [:]
    private var waiting: [String: CheckedContinuation<PublishResult, Error>] = [:]
    private var requests: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var rpcSeq = 0
    private var stateListeners: [Int: @Sendable (RealtimeState) -> Void] = [:]
    private var first: [CheckedContinuation<Void, Error>] = []
    private var members: [String: [String: PresenceMember]] = [:]
    private var presenceHandlers: [String: [Int: @Sendable (String, PresenceMember) -> Void]] = [:]
    private var onState: (@Sendable (RealtimeState) -> Void)?
    private var onError: (@Sendable (RealtimeError) -> Void)?
    private var tasks: [Task<Void, Never>] = []

    private struct Sub {
        var handlers: [Int: Handler] = [:]
        var cursor: String?
    }

    public init(
        url: URL = defaultRealtimeURL,
        heartbeat: TimeInterval = 25,
        backoff: ClosedRange<TimeInterval> = 1...30,
        ackTimeout: TimeInterval = 10,
        socketFactory: @escaping @Sendable (URL) -> RealtimeSocket = { URLSessionSocket(url: $0) },
        getToken: @escaping @Sendable () async throws -> String
    ) {
        self.url = url
        self.heartbeat = heartbeat
        self.backoff = backoff
        self.ackTimeout = ackTimeout
        self.makeSocket = socketFactory
        self.getToken = getToken
    }

    public func setOnState(_ fn: (@Sendable (RealtimeState) -> Void)?) { onState = fn }
    public func setOnError(_ fn: (@Sendable (RealtimeError) -> Void)?) { onError = fn }

    /// Another listener for state changes, for code that must not take `setOnState` from the app (a call uses this).
    @discardableResult
    public func addStateListener(_ fn: @escaping @Sendable (RealtimeState) -> Void) -> RealtimeSubscription {
        nextId += 1
        let id = nextId
        stateListeners[id] = fn
        return RealtimeSubscription { [weak self] in
            guard let self else { return }
            Task { await self.removeStateListener(id) }
        }
    }
    private func removeStateListener(_ id: Int) { stateListeners[id] = nil }

    // MARK: connecting

    /// Connects and returns once the server has said hello. It keeps itself connected afterwards until `disconnect()`.
    public func connect() async throws {
        if state == .connected { return }
        wanted = true
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            first.append(c)
            if first.count == 1 { startOpen() }
        }
    }

    /// Leaves for good: closes the line and drops what was waiting. Subscriptions stay, for a later `connect()`.
    public func disconnect() {
        wanted = false
        generation += 1
        tasks.forEach { $0.cancel() }
        tasks = []
        socket?.close()
        socket = nil
        writer?.finish()
        writer = nil
        connectionId = nil
        failAll(RealtimeError(code: 0, message: "Disconnected."))
        outbox = []
        set(.closed)
    }

    // MARK: channels

    /// Calls `handler` for every message on the channel, now and after reconnects. Cancel the returned subscription to stop.
    @discardableResult
    public func subscribe(_ channel: String, resumeFrom: String? = nil, handler: @escaping Handler) -> RealtimeSubscription {
        nextId += 1
        let id = nextId
        let fresh = subs[channel] == nil
        var sub = subs[channel] ?? Sub(handlers: [:], cursor: resumeFrom)
        sub.handlers[id] = handler
        subs[channel] = sub
        if fresh { enqueue(Self.subscribeFrame(channel, sub.cursor)) }
        return RealtimeSubscription { [weak self] in
            guard let self else { return }
            Task { await self.unsubscribe(channel, id: id) }
        }
    }

    private func unsubscribe(_ channel: String, id: Int) {
        guard var sub = subs[channel] else { return }
        sub.handlers[id] = nil
        if sub.handlers.isEmpty {
            subs[channel] = nil
            presenceHandlers[channel] = nil
            members[channel] = nil
            enqueue(["op": "unsubscribe", "channel": channel])
        } else {
            subs[channel] = sub
        }
    }

    /// Sends a message and waits for the server to confirm.
    @discardableResult
    public func publish(_ channel: String, data: JSONValue, event: String = "message", persist: Bool = false) async throws -> PublishResult {
        ackSeq += 1
        let ackId = "a\(ackSeq)"
        let frame: [String: Any] = ["op": "publish", "channel": channel, "event": event, "data": Self.any(data), "persist": persist, "ackId": ackId]
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<PublishResult, Error>) in
            waiting[ackId] = c
            if !enqueue(frame) {
                waiting[ackId] = nil
                c.resume(throwing: RealtimeError(code: 429, message: "Could not send: too many messages waiting for a connection."))
                return
            }
            let timeout = ackTimeout
            tasks.append(Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.settle(ackId, with: .failure(RealtimeError(code: 0, message: "The server did not confirm in time.")))
            })
        }
    }

    /// Sends without waiting for a confirmation.
    public func publishWithoutAck(_ channel: String, data: JSONValue, event: String = "message", persist: Bool = false) {
        enqueue(["op": "publish", "channel": channel, "event": event, "data": Self.any(data), "persist": persist])
    }

    /// Asks a Zapiack service something over this connection and returns the answer: the way a call client talks to the media server.
    /// Needs a token minted for a call. It is never queued for later: if the line is down it fails at once, because an answer to an old
    /// question is worse than none. A refusal carries the service's word for it in `RealtimeError.reason`.
    public func request(_ method: String, data: JSONValue = .object([:])) async throws -> JSONValue {
        guard state == .connected, writer != nil else { throw RealtimeError(code: 0, message: "Not connected.", reason: "no_route") }
        rpcSeq += 1
        let id = "r\(rpcSeq)"
        let timeout = ackTimeout + 2
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, Error>) in
            requests[id] = c
            writeNow(["op": "rpc", "method": method, "correlationId": id, "data": Self.any(data)])
            tasks.append(Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.settleRequest(id, .failure(RealtimeError(code: 0, message: "The server did not answer in time.", reason: "timeout")))
            })
        }
    }

    private func settleRequest(_ id: String, _ result: Result<JSONValue, Error>) {
        guard let c = requests.removeValue(forKey: id) else { return }
        c.resume(with: result)
    }

    private func failRequests(_ error: RealtimeError) {
        for id in Array(requests.keys) { settleRequest(id, .failure(error)) }
    }

    /// Sends to one connection in a channel you are subscribed to. Used for peer-to-peer setup such as WebRTC.
    public func signal(_ channel: String, to connectionId: String, event: String, data: JSONValue) {
        enqueue(["op": "signal", "channel": channel, "to": connectionId, "event": event, "data": Self.any(data)])
    }

    public func enterPresence(_ channel: String, data: JSONValue = .null) { enqueue(["op": "presence.enter", "channel": channel, "data": Self.any(data)]) }
    public func updatePresence(_ channel: String, data: JSONValue) { enqueue(["op": "presence.update", "channel": channel, "data": Self.any(data)]) }
    public func leavePresence(_ channel: String) { enqueue(["op": "presence.leave", "channel": channel]) }
    /// Who is in the channel now, as last told.
    public func presentMembers(in channel: String) -> [PresenceMember] { (members[channel] ?? [:]).values.sorted { $0.connId < $1.connId } }

    /// Called with ("enter" | "update" | "leave", member) when presence in the channel changes.
    @discardableResult
    public func onPresence(_ channel: String, _ fn: @escaping @Sendable (String, PresenceMember) -> Void) -> RealtimeSubscription {
        nextId += 1
        let id = nextId
        presenceHandlers[channel, default: [:]][id] = fn
        return RealtimeSubscription { [weak self] in
            guard let self else { return }
            Task { await self.removePresence(channel, id) }
        }
    }
    private func removePresence(_ channel: String, _ id: Int) { presenceHandlers[channel]?[id] = nil }

    // MARK: internals

    private func set(_ s: RealtimeState) {
        guard state != s else { return }
        state = s
        onState?(s)
        for l in stateListeners.values { l(s) }
    }

    private func settle(_ ackId: String, with result: Result<PublishResult, Error>) {
        guard let c = waiting.removeValue(forKey: ackId) else { return }
        c.resume(with: result)
    }

    private func failAll(_ error: RealtimeError) {
        for id in Array(waiting.keys) { settle(id, with: .failure(error)) }
        failRequests(error)
    }

    /// Writes now if the line is open, otherwise keeps it (a short while) for when it is. False when there is no room.
    @discardableResult
    private func enqueue(_ frame: [String: Any]) -> Bool {
        guard let text = Self.encode(frame) else { return true }
        if state == .connected, writer != nil {
            writer?.yield(text)
            return true
        }
        // A subscribe is re-sent from `subs` when the line opens, so queueing it too would only say it twice.
        if let op = frame["op"] as? String, op == "subscribe" || op == "unsubscribe" { return true }
        if outbox.count >= maxOutbox { return false }
        outbox.append(text)
        return true
    }

    private func startOpen() {
        generation += 1
        let gen = generation
        tasks.append(Task { [weak self] in await self?.open(gen) })
    }

    private func open(_ gen: Int) async {
        guard wanted, gen == generation else { return }
        set(attempt == 0 && state != .reconnecting ? .connecting : .reconnecting)
        let token: String
        do {
            token = try await getToken()
            if token.isEmpty { throw RealtimeError(code: 0, message: "getToken returned no token.") }
        } catch {
            onError?(RealtimeError(code: 0, message: "Could not get a token: \(error.localizedDescription)"))
            return await later(gen)
        }
        guard wanted, gen == generation else { return }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        comps.path = "/"
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let full = comps.url else { return await later(gen) }
        let s = makeSocket(full)
        socket = s
        heard = Date()
        let (stream, continuation) = AsyncStream<String>.makeStream()
        writer = continuation
        tasks.append(Task {
            for await text in stream { try? await s.send(text) }
        })
        // The reader runs until the line closes, then decides whether to try again.
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let text = try await s.receive()
                    await self?.onFrame(text, gen)
                } catch {
                    break
                }
            }
            await self?.onClose(gen)
        })
    }

    private func onFrame(_ text: String, _ gen: Int) {
        guard gen == generation,
              let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let op = obj["op"] as? String else { return }
        heard = Date()
        switch op {
        case "hello":
            connectionId = obj["connId"] as? String
            attempt = 0
            set(.connected)
            for (channel, sub) in subs { writeNow(Self.subscribeFrame(channel, sub.cursor)) }
            for text in outbox { writer?.yield(text) }
            outbox = []
            startBeat(gen)
            let waiters = first
            first = []
            waiters.forEach { $0.resume() }
        case "message":
            onMessage(obj)
        case "ack":
            if let id = obj["ackId"] as? String {
                settle(id, with: .success(PublishResult(msgId: obj["msgId"] as? String ?? "", delivered: obj["delivered"] as? Int ?? 0)))
            }
        case "error":
            if obj["fatal"] as? Bool == true { refused = true }
            let err = RealtimeError(code: obj["code"] as? Int ?? 0, message: obj["message"] as? String ?? "Error")
            if let ref = obj["ref"] as? String, waiting[ref] != nil { settle(ref, with: .failure(err)) } else { onError?(err) }
        case "rpc.result":
            if let id = obj["correlationId"] as? String { settleRequest(id, .success(Self.value(obj["data"]))) }
        case "rpc.error":
            if let id = obj["correlationId"] as? String {
                settleRequest(id, .failure(RealtimeError(code: 0, message: obj["message"] as? String ?? "The request failed.", reason: (obj["code"].map { "\($0)" }) ?? "internal")))
            }
        case "presence.members":
            if let channel = obj["channel"] as? String, let list = obj["members"] as? [[String: Any]] {
                members[channel] = Dictionary(uniqueKeysWithValues: list.compactMap { m in Self.member(m).map { ($0.connId, $0) } })
            }
        case "resume.failed":
            // Too long away to replay: the app should reload what it needs over REST. Say so rather than hide the gap.
            onError?(RealtimeError(code: 410, message: "Missed messages on \(obj["channel"] as? String ?? "a channel") could not be replayed. Reload its history."))
        default:
            break
        }
    }

    private func onMessage(_ f: [String: Any]) {
        guard let channel = f["channel"] as? String, let msgId = f["msgId"] as? String, let event = f["event"] as? String else { return }
        if event.hasPrefix("presence.") { return onPresenceMessage(channel, event, f) }
        guard var sub = subs[channel] else { return }
        if f["persisted"] as? Bool == true {
            // Seen already (a replay overlapping a live message): once is enough.
            if let cursor = sub.cursor, !Self.isAfter(msgId, cursor) { return }
            sub.cursor = msgId
            subs[channel] = sub
        }
        let message = RealtimeMessage(msgId: msgId, ts: f["ts"] as? Double ?? 0, channel: channel, event: event, data: Self.value(f["data"]), from: f["from"] as? String, replayed: f["replayed"] as? Bool ?? false)
        for h in sub.handlers.values { h(message) }
    }

    private func onPresenceMessage(_ channel: String, _ event: String, _ f: [String: Any]) {
        guard let d = f["data"] as? [String: Any], let member = Self.member(d) else { return }
        let action = String(event.dropFirst("presence.".count))
        if action == "leave" { members[channel]?[member.connId] = nil } else { members[channel, default: [:]][member.connId] = member }
        for h in presenceHandlers[channel]?.values ?? [:].values { h(action, member) }
    }

    private func writeNow(_ frame: [String: Any]) {
        guard let text = Self.encode(frame) else { return }
        writer?.yield(text)
    }

    private func startBeat(_ gen: Int) {
        let every = heartbeat
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                if await !self.beat(gen, every) { return }
            }
        })
    }

    /// Returns false when this line is over. Nothing heard for two beats means it is dead even if the socket says otherwise.
    private func beat(_ gen: Int, _ every: TimeInterval) -> Bool {
        guard gen == generation, let s = socket else { return false }
        if Date().timeIntervalSince(heard) > every * 2 {
            s.close()
            return false
        }
        writeNow(["op": "ping"])
        return true
    }

    private func onClose(_ gen: Int) async {
        guard gen == generation else { return }
        failRequests(RealtimeError(code: 0, message: "The connection dropped.", reason: "no_route"))
        socket = nil
        writer?.finish()
        writer = nil
        connectionId = nil
        guard wanted else { return }
        // The server marked its last error fatal (the project switched this client off): trying again would only be refused again.
        if refused {
            refused = false
            wanted = false
            let err = RealtimeError(code: 403, message: "The project does not allow this connection.")
            failAll(err)
            let waiters = first
            first = []
            waiters.forEach { $0.resume(throwing: err) }
            set(.closed)
            return
        }
        set(.reconnecting)
        await later(gen)
    }

    private func later(_ gen: Int) async {
        guard wanted, gen == generation else { return }
        attempt += 1
        let ceiling = min(backoff.upperBound, backoff.lowerBound * pow(2, Double(attempt - 1)))
        // Full jitter, so a node that restarts is not met by every client at the same moment.
        let wait = backoff.lowerBound + Double.random(in: 0...1) * (ceiling - backoff.lowerBound)
        set(.reconnecting)
        generation += 1
        let next = generation
        tasks.append(Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            await self?.open(next)
        })
    }

    // MARK: JSON

    private static func subscribeFrame(_ channel: String, _ cursor: String?) -> [String: Any] {
        var f: [String: Any] = ["op": "subscribe", "channel": channel]
        if let cursor { f["resumeFrom"] = cursor }
        return f
    }

    private static func encode(_ frame: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(frame), let d = try? JSONSerialization.data(withJSONObject: frame) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    private static func any(_ v: JSONValue) -> Any {
        switch v {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let a): return a.map(any)
        case .object(let o): return o.mapValues(any)
        }
    }

    private static func value(_ a: Any?) -> JSONValue {
        switch a {
        case let s as String: return .string(s)
        // Booleans arrive as NSNumber too: check them first so true is not read as 1.
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): return .bool(n.boolValue)
        case let n as NSNumber: return .number(n.doubleValue)
        case let arr as [Any]: return .array(arr.map(value))
        case let obj as [String: Any]: return .object(obj.mapValues(value))
        default: return .null
        }
    }

    private static func member(_ d: [String: Any]) -> PresenceMember? {
        guard let id = d["connId"] as? String else { return nil }
        return PresenceMember(connId: id, user: d["user"] as? String, data: value(d["data"]))
    }

    /// Message ids are "milliseconds-sequence"; this orders them.
    static func isAfter(_ a: String, _ b: String) -> Bool {
        func parts(_ s: String) -> (Int, Int) {
            let p = s.split(separator: "-").map { Int($0) ?? 0 }
            return (p.first ?? 0, p.count > 1 ? p[1] : 0)
        }
        let (am, aseq) = parts(a), (bm, bseq) = parts(b)
        return am > bm || (am == bm && aseq > bseq)
    }
}

/// What `subscribe` gives back: `cancel()` stops that listener, and leaves the channel when it was the last.
public struct RealtimeSubscription: Sendable {
    private let stop: @Sendable () -> Void
    public init(_ stop: @escaping @Sendable () -> Void) { self.stop = stop }
    public func cancel() { stop() }
}
