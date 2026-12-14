// Test-only fixture for HTTP interoperability. No connection to the installed network service.
// The real client validates a fictional mesh peer. Only its transport URL points at the local test port.
import Foundation

enum ManagedNetwork {
    static let fixturePeer = "100.64.1.2"
    static func probePath(to address: String) async -> DeskNetworkPath {
        let pong = "pong from fixture (100.64.1.2) via 127.0.0.1:41641 in 1ms"
        return DeskNetworkPath.parse(address == fixturePeer ? pong : "", target: address)
    }
}

struct Fixture: Decodable {
    let port: UInt16
    let token: String
    let offer: String
    let sha256: String
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

extension DeskPeerClient {
    init(fixture: Fixture, token: String) throws {
        let testEndpoint = DeskPeerEndpoint(address: ManagedNetwork.fixturePeer, port: DeskPeerTransferPlan.port, token: token)
        guard let verified = DeskPeerClient(endpoint: testEndpoint), fixture.port > 0,
              let loopback = URL(string: "http://127.0.0.1:\(fixture.port)") else { throw DeskPeerError.invalidEndpoint }
        endpoint = verified.endpoint
        baseURL = loopback
    }
}

final class FirstProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Int?
    func record(_ done: Int) { lock.withLock { if first == nil { first = done } } }
    var bytes: Int? { lock.withLock { first } }
}

@main struct Probe {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let config = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: dir.appending(path: "settings.json")))
        let client = try DeskPeerClient(fixture: config, token: config.token)
        guard await client.ping() else { throw Failure("GET /ping failed") }
        let wrong = try DeskPeerClient(fixture: config, token: "invalid-test-token")
        let fileId = UUID().uuidString.lowercased()
        do {
            _ = try await wrong.uploadedOffset(fileId: fileId)
            throw Failure("Incorrect token accepted")
        } catch DeskPeerError.status(401) { print("PASS wrong token rejected (401)") }

        let name = "测试 + file.bin"
        let upload = dir.appending(path: name)
        let incoming = dir.appending(path: "received").appending(path: name)
        let body = Data((0..<1_080_013).map { UInt8(truncatingIfNeeded: $0) })
        try body.write(to: upload)
        let digest = try DeskAPI.sha256Hex(of: upload)
        guard try await client.uploadedOffset(fileId: fileId) == 0 else { throw Failure("Unexpected initial offset") }
        do {
            try await client.upload(fileURL: upload, fileId: UUID().uuidString, name: "invalid.bin",
                                    size: body.count, sha256: String(repeating: "0", count: 64))
            throw Failure("Incorrect upload digest accepted")
        } catch DeskPeerError.status(422) {
            guard !FileManager.default.fileExists(atPath: dir.appending(path: "received/invalid.bin").path)
            else { throw Failure("Invalid file published") }
            print("PASS invalid SHA-256 rejected (422)")
        }
        try await client.upload(fileURL: upload, fileId: fileId, name: name, size: body.count, sha256: digest)
        guard try Data(contentsOf: incoming) == body else { throw Failure("Received file differs") }
        for _ in 0..<40 {
            if (try? String(contentsOf: dir.appending(path: "receipt"), encoding: .utf8)) == digest { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard try String(contentsOf: dir.appending(path: "receipt"), encoding: .utf8) == digest
        else { throw Failure("Host SHA-256 receipt mismatch") }
        print("PASS Swift → .NET PUT \(body.count) bytes, Unicode filename, SHA-256")

        let download = dir.appending(path: "download.bin")
        let source = try Data(contentsOf: dir.appending(path: "host.bin"))
        let resumeOffset = 123_457
        try source.prefix(resumeOffset).write(to: DeskTransferPlan.partURL(for: download))
        let progress = FirstProgress()
        try await client.download(fileId: config.offer, destination: download, expectedSHA256: config.sha256) {
            bytes, _ in progress.record(bytes)
        }
        guard progress.bytes == resumeOffset + (1 << 20), try Data(contentsOf: download) == source,
              try DeskAPI.sha256Hex(of: download) == config.sha256 else { throw Failure("Range resume mismatch") }
        print("PASS .NET → Swift Range GET \(source.count) bytes, resumed at \(resumeOffset), SHA-256")
    }
}
