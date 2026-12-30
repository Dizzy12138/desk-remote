// swift-tools-version: 5.10
import PackageDescription
let package = Package(name: "DeskRTC", platforms: [.macOS(.v14)], targets: [
    .binaryTarget(name: "WebRTC", path: "Vendor/WebRTC.xcframework"),
    .target(name: "TransportPolicy"),
    .executableTarget(name: "DeskRTC", dependencies: ["WebRTC", "TransportPolicy"]),
    .testTarget(name: "TransportPolicyTests", dependencies: ["TransportPolicy"])
])
