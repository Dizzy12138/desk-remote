// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeskRemote",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "desk-agent", targets: ["DeskAgent"]),
        .executable(name: "DeskController", targets: ["DeskController"]),
    ],
    targets: [
        .target(name: "DeskCore"),
        .executableTarget(name: "DeskAgent", dependencies: ["DeskCore"]),
        .executableTarget(name: "DeskController", dependencies: ["DeskCore"]),
        .testTarget(name: "DeskCoreTests", dependencies: ["DeskCore"]),
    ]
)
