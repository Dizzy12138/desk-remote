// swift-tools-version: 5.10
import PackageDescription
let package = Package(name: "DeskRTC", platforms: [.macOS(.v14)], targets: [
    .binaryTarget(name: "WebRTC", path: "Vendor/WebRTC.xcframework"),
    .target(name: "TransportPolicy"),
    .target(name: "Egress"),
    .executableTarget(name: "DeskRTC", dependencies: ["WebRTC", "TransportPolicy", "Egress"]),
    .testTarget(name: "TransportPolicyTests", dependencies: ["TransportPolicy"])
])
