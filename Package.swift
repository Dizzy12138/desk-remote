// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeskRemote",
    // DeskCore also builds for iOS (the native mobile controller in mobile/ios links the DeskCore library);
    // the agent and the macOS controller import AppKit and are only built for macOS.
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "DeskCore", targets: ["DeskCore"]),
        .executable(name: "desk-agent", targets: ["DeskAgentCLI"]),
        .executable(name: "DeskController", targets: ["DeskController"]),
    ],
    targets: [
        .target(name: "DeskCore"),
        .target(name: "DeskAgent", dependencies: ["DeskCore"]),
        .executableTarget(name: "DeskAgentCLI", dependencies: ["DeskAgent"]),
        .executableTarget(name: "DeskController", dependencies: ["DeskCore"]),
        .testTarget(name: "DeskCoreTests", dependencies: ["DeskCore"]),
        .testTarget(name: "DeskAgentTests", dependencies: ["DeskAgent", "DeskCore"]),
    ]
)
