// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Ferry",
    platforms: [.macOS(.v14)],
    targets: [
        // Talks to the phone over USB using MTP ("File transfer" mode).
        .target(name: "MTPKit"),
        // Small web server the phone's browser uses over Wi-Fi.
        .target(name: "WebShare"),
        // The Mac app.
        .executableTarget(name: "Ferry", dependencies: ["MTPKit", "WebShare"]),
        .testTarget(name: "MTPKitTests", dependencies: ["MTPKit"]),
        .testTarget(name: "WebShareTests", dependencies: ["WebShare"]),
    ],
    swiftLanguageModes: [.v5]
)
