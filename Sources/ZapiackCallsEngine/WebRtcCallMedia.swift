import AVFoundation
import Foundation
import WebRTC
import ZapiackCalls

/// Camera, microphone, speaker and (when the app provides it) screen, through the iOS WebRTC library.
final class WebRtcCallMedia: CallMedia, @unchecked Sendable {
    private let factory: RTCPeerConnectionFactory
    private let screenTrack: (() async throws -> MediaTrack)?
    private var capturers: [String: RTCCameraVideoCapturer] = [:]
    private var usingFront: [String: Bool] = [:]

    init(factory: RTCPeerConnectionFactory, screenTrack: (() async throws -> MediaTrack)?) {
        self.factory = factory
        self.screenTrack = screenTrack
    }

    func microphone() async throws -> MediaTrack {
        #if os(iOS)
        prepareAudioSession()
        #endif
        let source = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["googEchoCancellation": "true", "googNoiseSuppression": "true", "googAutoGainControl": "true"]))
        let track = factory.audioTrack(with: source, trackId: UUID().uuidString)
        return WebRtcTrack(track)
    }

    func camera(front: Bool) async throws -> MediaTrack {
        let source = factory.videoSource()
        let capturer = RTCCameraVideoCapturer(delegate: source)
        try await start(capturer, front: front)
        let track = factory.videoTrack(with: source, trackId: UUID().uuidString)
        capturers[track.trackId] = capturer
        usingFront[track.trackId] = front
        return WebRtcTrack(track) { [weak self] in
            capturer.stopCapture()
            self?.capturers[track.trackId] = nil
        }
    }

    private func start(_ capturer: RTCCameraVideoCapturer, front: Bool) async throws {
        let devices = RTCCameraVideoCapturer.captureDevices()
        let wanted: AVCaptureDevice.Position = front ? .front : .back
        guard let device = devices.first(where: { $0.position == wanted }) ?? devices.first else { throw CallError("No camera was found.") }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        // The format closest to 1280x720.
        guard let format = formats.min(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription), db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return abs(Int(da.width) - 1280) + abs(Int(da.height) - 720) < abs(Int(db.width) - 1280) + abs(Int(db.height) - 720)
        }) else { throw CallError("The camera has no usable format.") }
        let fps = Int(min(30, format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30))
        try await capturer.startCapture(with: device, format: format, fps: fps)
    }

    func screen() async throws -> MediaTrack {
        guard let screenTrack else { throw CallError("Screen sharing on iOS needs a broadcast extension: pass `screenTrack` when making the call.") }
        return try await screenTrack()
    }

    func setSpeaker(_ on: Bool) {
        #if os(iOS)
        prepareAudioSession()
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try? session.overrideOutputAudioPort(on ? .speaker : .none)
        #endif
    }

    func switchCamera(_ track: MediaTrack) {
        guard let capturer = capturers[track.id] else { return }
        let front = !(usingFront[track.id] ?? true)
        usingFront[track.id] = front
        Task { try? await start(capturer, front: front) }
    }

    #if os(iOS)
    private func prepareAudioSession() {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try? session.setCategory(AVAudioSession.Category.playAndRecord, with: [.allowBluetooth, .defaultToSpeaker])
        try? session.setMode(AVAudioSession.Mode.voiceChat)
        try? session.setActive(true)
    }
    #endif
}
