import Foundation

// The small surface of a WebRTC engine this client needs. The mediasoup logic is written against these, not against an engine, so it
// runs (and is tested) without a phone; `ZapiackCallsEngine` has the one that talks to the iOS WebRTC library.

/// A camera, microphone or screen track, or one that arrives from the server.
public protocol MediaTrack: AnyObject {
    var id: String { get }
    /// `audio` or `video`.
    var kind: String { get }
    var isEnabled: Bool { get set }
    /// Stops it for good and lets go of the device (the camera light goes off).
    func stop()
    /// The engine's own object, handed back to the app to show or play.
    var native: AnyObject { get }
    /// Called when the track ends by itself: a screen share stopped from the system, or a camera taken by another app.
    var onEnded: (() -> Void)? { get set }
}

public protocol LinkTransceiver: AnyObject {
    var mid: String { get }
    func stop() async
    func replaceTrack(_ track: MediaTrack?) async
    /// The track a received section brings.
    var receiverTrack: MediaTrack? { get }
    func stats() async -> [[String: Any]]
}

public protocol PeerLink: AnyObject {
    func createOffer(iceRestart: Bool) async throws -> String
    func createAnswer() async throws -> String
    func setLocalDescription(type: String, sdp: String) async throws
    func setRemoteDescription(type: String, sdp: String) async throws
    func localSdp() async -> String?
    /// Adds a section that sends `track`, in the stream `streamId`, capped at `maxBitrate` bits per second.
    func addSendTransceiver(track: MediaTrack, streamId: String, maxBitrate: Int?) async throws -> LinkTransceiver
    /// The section with this mid, once it exists.
    func transceiver(mid: String) async -> LinkTransceiver?
    func stats() async -> [[String: Any]]
    func close() async
    /// `new`, `connecting`, `connected`, `disconnected`, `failed` or `closed`.
    var onConnectionState: ((String) -> Void)? { get set }
}

/// Makes peer connections. `iceServers` are `{urls, username, credential}`.
public protocol LinkFactory: AnyObject {
    func makeLink(iceServers: [[String: Any]], iceTransportPolicy: String) -> PeerLink
    /// An offer with an audio and a video section and no tracks, from which the engine's own codecs are read.
    func nativeOffer() async throws -> String
}

/// Runs one thing at a time, in the order asked: negotiation steps on one connection must not overlap.
final class Serial: @unchecked Sendable {
    private var tail: Task<Void, Never> = Task {}

    func run<T>(_ op: @escaping () async throws -> T) async throws -> T {
        let previous = tail
        let work = Task<T, Error> {
            await previous.value
            return try await op()
        }
        tail = Task { _ = try? await work.value }
        return try await work.value
    }
}
