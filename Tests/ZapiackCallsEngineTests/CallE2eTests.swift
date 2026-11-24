import CoreVideo
import XCTest
import WebRTC
import ZapiackCalls
import ZapiackCallsEngine

/// A real phone engine talking to the real servers: this device's libwebrtc, our gateway and our mediasoup media server, with a Chrome on
/// the other side. It receives Chrome's microphone and camera, sends its own, mutes, and leaves. Run from `media.native.spec.ts` in the
/// backend, which starts the servers and Chrome and passes WS_URL and TOKEN (as TEST_RUNNER_WS_URL and TEST_RUNNER_TOKEN).
///
/// The simulator has no camera, so the picture it sends is generated: frames fed through `ZapiackCalls.makeVideoTrack()`.
final class CallE2eTests: XCTestCase {
    private func until(_ what: String, seconds: Double = 40, _ ok: () async -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !(await ok()) {
            if Date() > end { XCTFail("Timed out waiting for: \(what)"); return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    final class Seen<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var v: [T] = []
        func add(_ x: T) { lock.lock(); v.append(x); lock.unlock() }
        var all: [T] { lock.lock(); defer { lock.unlock() }; return v }
    }

    /// A moving picture: a solid colour that changes every frame.
    private func feed(_ capturer: RTCVideoCapturer, stop: @escaping @Sendable () -> Bool) {
        Task.detached {
            var n = 0
            while !stop() {
                var pb: CVPixelBuffer?
                CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
                if let pb {
                    CVPixelBufferLockBaseAddress(pb, [])
                    if let base = CVPixelBufferGetBaseAddress(pb) {
                        let value = UInt8((n * 7) % 255)
                        memset(base, Int32(value), CVPixelBufferGetBytesPerRow(pb) * CVPixelBufferGetHeight(pb))
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])
                    let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb), rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
                    capturer.delegate?.capturer(capturer, didCapture: frame)
                }
                n += 1
                try? await Task.sleep(nanoseconds: 66_000_000)
            }
        }
    }

    func testJoinsReceivesSendsMutesAndLeavesAgainstTheRealMediaServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let ws = env["WS_URL"], let token = env["TOKEN"] else { throw XCTSkip("WS_URL and TOKEN are passed by the backend's media.native.spec.ts") }

        let call = ZapiackCalls.makeCall(url: URL(string: ws)!) { token }
        let received = Seen<String>(), errors = Seen<String>()
        await call.onTrack { received.add("\($0.identity):\($0.source.rawValue)") }
        await call.onError { errors.add($0.message) }

        let joined = try await call.join()
        await until("ada's microphone and camera") { received.all.count >= 2 }

        // Media can take a few seconds to start: wait for it. The simulator's microphone may be silent and the client sends Opus with DTX,
        // which sends almost nothing in silence, so audio only has to have arrived.
        func flowing(_ s: [CallStats]) -> Bool { !s.isEmpty && s.allSatisfy { $0.bytesReceived > ($0.source == .audio ? 0 : 2000) } }
        var stats = await call.stats()
        var i = 0
        while i < 15, !flowing(stats) { try await Task.sleep(nanoseconds: 2_000_000_000); stats = await call.stats(); i += 1 }
        let arrived = flowing(stats)

        var micOn = true
        do { try await call.enableMicrophone() } catch { micOn = false; errors.add("microphone: \(error)") }
        let video = ZapiackCalls.makeVideoTrack()
        let running = Seen<Bool>()
        feed(video.capturer) { !running.all.isEmpty }
        try await call.enableCamera(video.track)
        let sending = await call.sending.map { $0.rawValue }.sorted()
        // Chrome measures what arrives from here while this holds.
        try await Task.sleep(nanoseconds: 12_000_000_000)
        if micOn { try await call.setMuted(.audio, true) }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let muted = await call.isMuted(.audio)
        if micOn { try await call.setMuted(.audio, false) }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try await call.stop(.video)
        running.add(true)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        await call.leave()

        print("E2E RESULT role=\(joined.role) members=\(joined.members.map { $0.identity }) received=\(received.all.sorted()) flowing=\(stats.map { "\($0.source.rawValue)=\($0.bytesReceived)" }) sending=\(sending) errors=\(errors.all)")
        XCTAssertEqual(joined.role, .host)
        XCTAssertEqual(received.all.sorted(), ["ada:audio", "ada:video"])
        XCTAssertTrue(arrived, "media is really arriving: \(stats)")
        XCTAssertEqual(sending, micOn ? ["audio", "video"] : ["video"])
        if micOn { XCTAssertTrue(muted) }
        XCTAssertTrue(errors.all.isEmpty, "errors: \(errors.all)")
        let state = await call.state
        XCTAssertEqual(state, .closed)
    }
}
