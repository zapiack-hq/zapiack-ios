import Foundation
import WebRTC
import ZapiackCalls
import ZapiackRealtime

/// Voice and video calls on the phone's own WebRTC engine.
///
///     let call = ZapiackCalls.makeCall { try await myServer.callToken() }
///     await call.onTrack { remote in (remote.track.native as? RTCVideoTrack)?.add(renderer) }
///     try await call.join()
///     try await call.enableMicrophone()
///     try await call.enableCamera()
///
/// Your server makes the room and a token for each person; the app never holds your API key.
public enum ZapiackCalls {
    private static let shared: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    /// A call. `getToken` asks your server for a call token (called on every connect, so an expired one is replaced). `screenTrack` makes
    /// the screen's track when the app has a broadcast extension for it.
    public static func makeCall(
        url: URL = defaultRealtimeURL,
        forceTcp: Bool = false,
        frontCamera: Bool = true,
        screenTrack: (() async throws -> MediaTrack)? = nil,
        getToken: @escaping @Sendable () async throws -> String
    ) -> ZapiackCall {
        ZapiackCall(
            realtime: ZapiackRealtime(url: url, getToken: getToken),
            factory: WebRtcLinkFactory(shared),
            media: WebRtcCallMedia(factory: shared, screenTrack: screenTrack),
            forceTcp: forceTcp,
            frontCamera: frontCamera
        )
    }

    /// A video track you feed yourself, for pictures that do not come from a camera (a filter, an overlay, a game). Send frames with
    /// `capturer.delegate?.capturer(capturer, didCapture: frame)`, then give the track to `enableCamera(_:)`.
    public static func makeVideoTrack() -> (track: MediaTrack, capturer: RTCVideoCapturer) {
        let source = shared.videoSource()
        let capturer = RTCVideoCapturer(delegate: source)
        return (WebRtcTrack(shared.videoTrack(with: source, trackId: UUID().uuidString)), capturer)
    }

    /// The engine's video track behind a received or sent track, to give to a video view with `add`.
    public static func videoTrack(_ track: MediaTrack) -> RTCVideoTrack? { track.native as? RTCVideoTrack }
}
