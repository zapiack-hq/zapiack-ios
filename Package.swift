// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Zapiack",
    platforms: [.iOS(.v13), .macOS(.v12)],
    products: [
        // Add this one. It brings in every Zapiack product for iOS.
        .library(name: "Zapiack", targets: ["Zapiack"]),
        .library(name: "ZapiackPush", targets: ["ZapiackPush"]),
        .library(name: "ZapiackNotificationExtension", targets: ["ZapiackNotificationExtension"]),
    ],
    targets: [
        .target(name: "ZapiackCore"),
        .target(name: "Zapiack", dependencies: ["ZapiackPush"]),
        .target(name: "ZapiackPush", dependencies: ["ZapiackCore"]),
        .target(name: "ZapiackNotificationExtension", dependencies: ["ZapiackCore"]),
        .testTarget(name: "ZapiackCoreTests", dependencies: ["ZapiackCore"]),
    ]
)
