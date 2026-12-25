#if os(macOS)
import DeskCore
import Darwin
import Foundation
import Testing

/// Test the built command, including its launchd exit convention. Every process has a unique state
/// path, a synthetic account and an isolated home. The real application and services are never used.
struct AgentIdentityTests {
    private final class TestBundleLocator {}
    private let server = "http://127.0.0.1:1"
    private let identity = UUID().uuidString.lowercased()
    private let directory = FileManager.default.temporaryDirectory.appending(path: "desk-test-\(UUID().uuidString)")
    private var file: URL { directory.appending(path: "agent.json") }

    private func makeProcess(_ arguments: [String]) throws -> Process {
        let bundle = Bundle(for: TestBundleLocator.self).bundleURL
        let binary = bundle.deletingLastPathComponent().appending(path: "desk-agent")
        // Refuse to start an obsolete test binary that could access the real login keychain.
        let image = try Data(contentsOf: binary, options: .mappedIfSafe)
        for forbidden in ["_SecItemCopyMatching", "_SecItemUpdate", "_SecItemAdd", "_SecItemDelete",
                          "DESK_AGENT_USE_KEYCHAIN", "com.deskremote.agent"] {
            try #require(image.range(of: Data(forbidden.utf8)) == nil)
        }
        let process = Process()
        process.executableURL = binary
        process.currentDirectoryURL = directory
        process.environment = [
            "HOME": directory.path, "TMPDIR": directory.path, "DESK_AGENT_STATE": file.path,
            "DESK_AGENT_USE_KEYCHAIN": "1", "DESK_SERVER": server,
            "DESK_INVITATION": String(repeating: "z", count: 40)
        ]
        process.arguments = arguments
        return process
    }

    @Test func terminationOfPausedAgentExitsCleanly() throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Hold the first network request open. A connection to a closed port
        // would exit before SIGTERM and never exercise the dispatch handler.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(addr.sin_len)
        try withUnsafeMutablePointer(to: &addr) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(Darwin.bind(fd, $0, length) == 0)
                try #require(getsockname(fd, $0, &length) == 0)
            }
        }
        try #require(listen(fd, 1) == 0)
        let endpoint = "http://127.0.0.1:\(UInt16(bigEndian: addr.sin_port))"
        try Data("""
            {"server":"\(endpoint)","name":"Test","id":"\(identity)","credential":"test-device-key",
             "deploymentRegistered":true,"hostOnlyDeployment":true}
            """.utf8).write(to: file)
        try DeskReception(directory: directory).pause()
        let process = try makeProcess(["run"])
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        // Lab must reject loopback before opening a socket. The regular build
        // exercises SIGTERM while the local listener is holding a request.
        if RTCBuild.lab {
            for _ in 0..<250 where process.isRunning { Thread.sleep(forTimeInterval: 0.02) }
            try #require(!process.isRunning)
            #expect(poll(&event, 1, 0) == 0)
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 0)
            #expect(!DeskReception(directory: directory).enabled)
            return
        }
        try #require(poll(&event, 1, 5000) == 1)
        try #require(process.isRunning)
        process.terminate()
        for _ in 0..<250 where process.isRunning { Thread.sleep(forTimeInterval: 0.02) }
        try #require(!process.isRunning)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
    }

    private func command(_ arguments: [String]) throws -> (status: Int32, output: String, error: String) {
        let process = try makeProcess(arguments)
        let output = Pipe(), error = Pipe()
        process.standardOutput = output
        process.standardError = error
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    @Test func offlinePauseSurvivesFailedResumeAndRebind() throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = Data("""
            {"server":"\(server)","name":"Test","id":"\(identity)","credential":"test-device-key",
             "deploymentRegistered":true,"hostOnlyDeployment":true}
            """.utf8)
        try original.write(to: file)
        // A deliberately unreachable origin keeps both builds offline.
        let link = "deskremote://enroll?server=http%3A%2F%2F127.0.0.1%3A1&ticket=" + String(repeating: "y", count: 40) + "&mode=deploy"
        let preference = DeskReception(directory: directory)
        #expect(preference.enabled)
        for arguments in [["pause-reception"], ["resume-reception"], ["setup-url", "--rebind", link]] {
            let response = try command(arguments)
            #expect(response.status != 0)
            #expect(!preference.enabled)
            #expect(try Data(contentsOf: file) == original)
            #expect(!response.error.contains("test-device-key"))
        }
    }

    @Test func legacyOverrideCannotMigrateAnExistingFile() throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = Data("""
            {"server":"\(server)","name":"Test","id":"\(identity)","credential":"test-device-key",
             "deploymentRegistered":true,"hostOnlyDeployment":true}
            """.utf8)
        try original.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let result = try command(["local-identity"])
        #expect(result.status == 0)
        #expect(result.output.contains(identity))
        #expect(!result.output.contains("test-device-key"))
        #expect(try Data(contentsOf: file) == original)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
    }

    @Test func keychainOnlyIdentityIsPreservedAcrossEveryEnrollmentPath() throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = Data(#"{"id":"\#(identity)","hostOnlyDeployment":true}"#.utf8)
        try original.write(to: file)
        let link = try DeskEnrollmentLink(server: RTCBuild.lab ? DeskAPI.defaultServer : server, ticket: String(repeating: "y", count: 40), mode: .deploy)
        for arguments in [["registered-server"], ["local-identity"], ["enroll"], ["request-registration", link.server],
                          ["setup-url", link.url.absoluteString], ["setup-url", "--rebind", link.url.absoluteString],
                          ["once"], ["run"]] {
            let result = try command(arguments)
            #expect(result.status == (arguments == ["run"] ? 0 : 78))
            #expect(result.output.isEmpty)
            #expect(result.error.contains("缺少凭据"))
            #expect(try Data(contentsOf: file) == original)
        }
    }

    @Test func onlyAbsentStateMeansFreshInstall() throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: directory) }
        let absent = try command(["registered-server"])
        #expect(absent.status == 0 && absent.output.isEmpty && absent.error.isEmpty)
        for json in ["{", #"{"credential":" ","name":"Test","server":"\#(server)"}"#,
                     #"{"credential":"test","name":"Test","server":"\#(server)","deploymentRegistered":true,"hostOnlyDeployment":false}"#] {
            try Data(json.utf8).write(to: file)
            let result = try command(["registered-server"])
            #expect(result.status == 78)
            #expect(try Data(contentsOf: file) == Data(json.utf8))
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: directory.appending(path: "missing"))
        let linked = try command(["enroll"])
        #expect(linked.status == 78)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path).hasSuffix("missing"))
    }
}
#endif
