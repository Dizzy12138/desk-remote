// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The native player (preview) links the Rust stream core as a binary XCFramework built by stream/build-apple.sh.
// Without that framework the package builds exactly as before (Moonlight only). CI sets
// DESK_REQUIRE_NATIVE_PLAYER=1 so a missing framework fails the build instead of silently dropping the player.
let streamFramework = "stream/build/DeskStream.xcframework"
let requireNativePlayer = Context.environment["DESK_REQUIRE_NATIVE_PLAYER"] == "1"
let nativePlayer = requireNativePlayer || Context.environment["DESK_RTC2"] != "1" && FileManager.default.fileExists(
    atPath: URL(fileURLWithPath: Context.packageDirectory).appendingPathComponent(streamFramework).path)

var products: [Product] = [
    .library(name: "DeskCore", targets: ["DeskCore"]),
    .executable(name: "desk-agent", targets: ["DeskAgentCLI"]),
    .executable(name: "DeskController", targets: ["DeskController"]),
]

var targets: [Target] = [
    .target(name: "DeskCore"),
    .target(name: "DeskAgent", dependencies: ["DeskCore"]),
    .executableTarget(name: "DeskAgentCLI", dependencies: ["DeskAgent"]),
    .executableTarget(
        name: "DeskController",
        dependencies: ["DeskCore", "DeskAgent"] + (nativePlayer ? ["DeskStream"] : []),
        swiftSettings: nativePlayer ? [.define("DESK_NATIVE_PLAYER")] : []
    ),
    .testTarget(name: "DeskCoreTests", dependencies: ["DeskCore"]),
    .testTarget(name: "DeskAgentTests", dependencies: ["DeskAgent", "DeskCore"]),
]

if nativePlayer {
    products.append(.library(name: "DeskStream", targets: ["DeskStream"]))
    targets += [
        // C ABI of the Rust core (module DeskStreamC: desk_stream.h + a static library per platform).
        .binaryTarget(name: "DeskStreamC", path: streamFramework),
        // Swift wrapper: identity, pairing, session events, video AU bridge, AVSampleBufferDisplayLayer renderer.
        .target(name: "DeskStream", dependencies: ["DeskStreamC", "DeskCore"]),
        .testTarget(name: "DeskStreamTests", dependencies: ["DeskStream", "DeskCore"]),
    ]
}

let package = Package(
    name: "DeskRemote",
    // DeskCore also builds for iOS (the native mobile controller in mobile/ios links the DeskCore library);
    // the agent and the macOS controller import AppKit and are only built for macOS.
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: products,
    targets: targets
)
