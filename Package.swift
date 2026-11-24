// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Zapiack",
    platforms: [.iOS(.v13), .macOS(.v12)],
    products: [
        // Add this one. It brings in every Zapiack product for iOS.
        .library(name: "Zapiack", targets: ["Zapiack"]),
        .library(name: "ZapiackPush", targets: ["ZapiackPush"]),
        // Live messages over one WebSocket. Brought in by `Zapiack`; add it alone to use Realtime without push.
        .library(name: "ZapiackRealtime", targets: ["ZapiackRealtime"]),
        // The call protocol client (mediasoup, written for Zapiack) and the engine behind it. Brought in by `Zapiack`.
        .library(name: "ZapiackCalls", targets: ["ZapiackCalls", "ZapiackCallsEngine"]),
        .library(name: "ZapiackNotificationExtension", targets: ["ZapiackNotificationExtension"]),
        // Add this one to a widget extension to show Zapiack Live Activities (iOS 16.2+).
        .library(name: "ZapiackLiveActivity", targets: ["ZapiackLiveActivity"]),
        // Add this one to a Notification Content Extension to draw templates' grid layouts on long-press (iOS 16+).
        .library(name: "ZapiackNotificationContent", targets: ["ZapiackNotificationContent"]),
    ],
    dependencies: [
        // The phone's WebRTC engine (Google's libwebrtc, built for Apple platforms). The call protocol itself is Zapiack's own, in ZapiackCalls.
        .package(url: "https://github.com/stasel/WebRTC.git", from: "150.0.0"),
    ],
    targets: [
        .target(name: "ZapiackCore"),
        .target(name: "Zapiack", dependencies: ["ZapiackPush", "ZapiackRealtime", "ZapiackCalls", "ZapiackCallsEngine"]),
        .target(name: "ZapiackRealtime", dependencies: ["ZapiackCore"]),
        .target(name: "ZapiackCalls", dependencies: ["ZapiackCore", "ZapiackRealtime"]),
        // Voice and video on the phone's own WebRTC engine: camera, microphone, speaker, and the connection to the media server.
        .target(name: "ZapiackCallsEngine", dependencies: ["ZapiackCalls", "ZapiackRealtime", .product(name: "WebRTC", package: "WebRTC")]),
        .target(name: "ZapiackLayout"),
        .target(name: "ZapiackLiveActivity", dependencies: ["ZapiackLayout"]),
        .target(name: "ZapiackNotificationContent", dependencies: ["ZapiackLayout"]),
        .target(name: "ZapiackPush", dependencies: ["ZapiackCore", "ZapiackLiveActivity"]),
        .target(name: "ZapiackNotificationExtension", dependencies: ["ZapiackCore"]),
        .testTarget(name: "ZapiackCoreTests", dependencies: ["ZapiackCore"]),
        .testTarget(name: "ZapiackRealtimeTests", dependencies: ["ZapiackRealtime"]),
        .testTarget(name: "ZapiackCallsEngineTests", dependencies: ["ZapiackCallsEngine", "ZapiackCalls", "ZapiackRealtime", .product(name: "WebRTC", package: "WebRTC")]),
        .testTarget(name: "ZapiackCallsTests", dependencies: ["ZapiackCalls"], resources: [.copy("Resources/mediasoup_golden.json")]),
        .testTarget(name: "ZapiackLayoutTests", dependencies: ["ZapiackLayout"]),
    ]
)
