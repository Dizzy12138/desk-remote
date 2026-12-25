import DeskCore
import Foundation
import Security
import Testing

@Test func restrictsStreamingToPrivateIPv4() throws {
    for address in ["100.64.0.1", "100.127.255.255", "10.1.2.3", "172.16.0.1", "192.168.0.1"] {
        #expect(isPrivateIPv4(address))
    }
    for address in ["100.128.0.1", "8.8.8.8", "127.0.0.1", "010.0.0.1", "10.0.0.256", "--help", "10.0.0.1:80"] {
        #expect(!isPrivateIPv4(address))
        #expect(throws: DeskError.self) { try StreamQuality.ultra.arguments(address: address) }
    }
}

@Test func generatesExplicitStreamProfiles() throws {
    #expect(try StreamQuality.ultra.arguments(address: "100.64.0.20") == [
        "stream", "100.64.0.20", "Desktop", "--resolution", "3840x2160", "--fps", "60",
        "--bitrate", "80000", "--video-codec", "auto", "--display-mode", "windowed", "--absolute-mouse",
        "--no-game-optimization", "--no-vsync", "--no-frame-pacing",
    ])
    #expect(try StreamQuality.high.arguments(address: "100.64.0.20").contains("2560x1440"))
    #expect(try StreamQuality.standard.arguments(address: "100.64.0.20").contains("1920x1080"))
}

@Test func macPresentationFollowsNegotiatedDesktop60HzProfiles() throws {
    func flags(_ width: Int, _ height: Int, _ fps: Int, sync: Bool, metal: Bool = false) throws -> [String] {
        let negotiated = DeskStreamProfile(tier: "auto", width: width, height: height,
                                           fps: fps, codec: "hevc", bitrateKbps: 50_000)
        return try StreamQuality.arguments(address: "100.64.0.5", profile: negotiated, synchronize4K: sync, paceMetal: metal)
            .filter { $0.contains("vsync") || $0.contains("frame-pacing") }
    }
    #expect(try flags(3840, 2160, 60, sync: false) == ["--no-vsync", "--no-frame-pacing"])
    #expect(try flags(3840, 2160, 60, sync: true) == ["--vsync", "--no-frame-pacing"])
    #expect(try flags(3840, 2160, 30, sync: false).isEmpty)
    #expect(try flags(2560, 1440, 60, sync: true) == ["--vsync", "--no-frame-pacing"])
    #expect(try flags(2560, 1440, 60, sync: false) == ["--no-vsync", "--no-frame-pacing"])
    #expect(try flags(1920, 1080, 60, sync: false) == ["--no-vsync", "--no-frame-pacing"])
    #expect(try flags(1920, 1080, 60, sync: true) == ["--vsync", "--no-frame-pacing"])
    #expect(try flags(1920, 1080, 60, sync: false, metal: true) == ["--vsync", "--frame-pacing"])
    #expect(try flags(3840, 2160, 60, sync: false, metal: true) == ["--no-vsync", "--no-frame-pacing"])
    #expect(try flags(1920, 1080, 30, sync: false).isEmpty)
    #expect(try flags(1280, 720, 60, sync: false).isEmpty)
}

@Test func requiresTLSExceptForLoopback() throws {
    #if DESK_RTC_LAB
    _ = try DeskAPI(server: DeskAPI.defaultServer)
    for other in ["https://desk.example.org", "http://127.0.0.1:8787"] {
        #expect(throws: DeskError.self) { try DeskAPI(server: other) }
    }
    #else
    _ = try DeskAPI(server: "https://desk.example.org")
    _ = try DeskAPI(server: "http://127.0.0.1:8787")
    #endif
    for server in ["http://desk.example.org", "http://127.0.0.1.example.com", "https://user@desk.example.org", "https://desk.example.org/path"] {
        #expect(throws: DeskError.self) { try DeskAPI(server: server) }
    }
}

@Test func opensApprovalAtConfiguredWebHost() throws {
    #if DESK_RTC_LAB
    let api = try DeskAPI(server: DeskAPI.defaultServer)
    #expect(api.approvalURL(code: "12AB34CD").absoluteString == DeskAPI.defaultServer + "/admin#approve=12AB34CD")
    #else
    let api = try DeskAPI(server: "https://desk.example.org/")
    #expect(api.approvalURL(code: "12AB34CD").absoluteString == "https://desk.example.org/admin#approve=12AB34CD")
    #endif
}

@Test func parsesAndBuildsRuntimeEnrollmentLinks() throws {
    let ticket = String(repeating: "t", count: 43)
    #if DESK_RTC_LAB
    let server = DeskAPI.defaultServer
    let encoded = "https%3A%2F%2Fdesk2-test.dizzyma.com%3A44206"
    #else
    let server = "https://desk.example.cn"
    let encoded = "https%3A%2F%2Fdesk.example.cn"
    #endif
    let raw = "deskremote://enroll?server=\(encoded)&ticket=\(ticket)&mode=deploy"
    let parsed = try DeskEnrollmentLink(string: raw)
    #expect(parsed.server == server)
    #expect(parsed.ticket == ticket)
    #expect(parsed.mode == .deploy)
    #expect(parsed.profile.deployment == true)
    #expect(parsed.profile.hostOnly == true)

    let rebuilt = try DeskEnrollmentLink(url: parsed.url)
    #expect(rebuilt == parsed)

    for invalid in [
        "https://desk.example.cn/enroll?ticket=\(ticket)",
        "deskremote://enroll?server=http%3A%2F%2Fdesk.example.cn&ticket=\(ticket)",
        "deskremote://enroll?server=\(encoded)&ticket=short",
    ] {
        #expect(throws: DeskError.self) { try DeskEnrollmentLink(string: invalid) }
    }
}

@Test func formatsMultiDisplayLabelsAndClientVersion() {
    #if DESK_RTC2 && os(macOS)
    #expect(DeskClientInfo.version == "2.0.0")
    #else
    #expect(DeskClientInfo.version == "1.0.1")
    #endif
    let primary = DeskDisplayInfo(index: 0, name: "主显示器", width: 3840, height: 2160, primary: true)
    let secondary = DeskDisplayInfo(index: 1, name: nil, width: 2560, height: 1440, primary: false)
    #expect(primary.displayName == "主显示器 (3840×2160 · 主屏)")
    #expect(secondary.displayName == "显示器 2 (2560×1440)")
}

@Test func validatesBuiltInDefaultServerAndDecodesDirectAuth() throws {
    _ = try DeskAPI(server: DeskAPI.defaultServer)
    #expect(DeskAPI.pinnedBootstrapCertSHA256.count == 64)
    #expect(DeskAPI.pinnedBootstrapPublicKeySHA256.count == 64)

    let certBase64 = "MIIEHDCCAwSgAwIBAgIUE+FqyMnkNk564uqG+qkVQ4zLd5UwDQYJKoZIhvcNAQELBQAwMDEUMBIGA1UECgwLRGVzayBSZW1vdGUxGDAWBgNVBAMMDzE4My4xOTUuMjUxLjE3NDAeFw0yNjEyMDgxMTA0NTJaFw0yODAxMDkxMTA0NTJaMDAxFDASBgNVBAoMC0Rlc2sgUmVtb3RlMRgwFgYDVQQDDA8xODMuMTk1LjI1MS4xNzQwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQCvxtIclbxt4A9DiiV/PJkRet6yTZHkaDVsUvm4UPVrvYcevUQBvF1e6QDQil537PuP4DGn16tUhMAZQiOyzmN3eRfmJmnBQzEEM+gMOOcLEirhbPN1+DLUyg4DJALvbDojnxNC0YiA+weVkFz5wMcRmcf7XOXNpe3G6f1FVRRbZISwhqk/ereHp7dsVTCWQH8hkIJkoukpQZsM4q5dm/KoYSygf6FfH6maRwH7gmvotknlTVY4zcGLWxS2omDz06V6aAvnOe1ttPJRaqk7inXq5YCY7j77/0t+Z5pB6M0XAs64TRtVawNO7xuGUYzLwXbp9oBxWV9t9+2VBd0pTyYJAgMBAAGjggEsMIIBKDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIFoDATBgNVHSUEDDAKBggrBgEFBQcDATAdBgNVHQ4EFgQU6QtRxfe9dsbpTP4Bu+bQz24tSjMwVQYDVR0jBE4wTKE0pDIwMDEUMBIGA1UECgwLRGVzayBSZW1vdGUxGDAWBgNVBAMMDzE4My4xOTUuMjUxLjE3NIIUE+FqyMnkNk564uqG+qkVQ4zLd5UwfQYDVR0RBHYwdIcEt8P7rocECgACDIIVcmVtb3RlLmFpZmFuc3VwZXIuY29tghcqLnJlbW90ZS5haWZhbnN1cGVyLmNvbYIabWVzaC5yZW1vdGUuYWlmYW5zdXBlci5jb22CGmRlcnAucmVtb3RlLmFpZmFuc3VwZXIuY29tMA0GCSqGSIb3DQEBCwUAA4IBAQChsL46ObvPyr/cty311hpLb3fwAHV/da9ytYY6PdCBLiRGDfEqhSae1wgT8fSqCIRwL3GH8VYeaWXnytwnsiTXazZPm5hkAvX2hFgyN2RiK93dSgGxNOrUBXV9l+0GDc3pervMoPjpOZaEiG/33beWTvD0IODDeN6WcvLHG7hnB/YWvbHXrKhONMe32DcjKhzR1jUJiPyUOsR5lUIbh9n52lWxMy7hK6XpAt0Sd7GvYi+iX3+INz22NLKBapjhKUKtFdWiWnTzs+m0b2WPYhtx5vFnZJWnm81ShmGqQRaST/BG6DTJQSH1YLQEM28H/+EZnZNOI9X/0/Ko2e/k9t99"
    let der = try #require(Data(base64Encoded: certBase64))
    let leaf = try #require(SecCertificateCreateWithData(nil, der as CFData))
    let policy = SecPolicyCreateSSL(true, "183.195.251.174" as CFString)
    var rawTrust: SecTrust?
    #expect(SecTrustCreateWithCertificates(([leaf] as NSArray) as CFArray, policy, &rawTrust) == errSecSuccess)
    let trust = try #require(rawTrust)
    #expect(SecTrustSetAnchorCertificates(trust, ([leaf] as NSArray) as CFArray) == errSecSuccess)
    #expect(SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess)
    var trustError: CFError?
    let trusted = SecTrustEvaluateWithError(trust, &trustError)
    #expect(trusted, "SecTrust failed: \(String(describing: trustError))")

    let sample = """
    {
      "restricted": false,
      "user": { "id": "u1", "email": null, "phone": "+8613800138000", "name": "手机用户 138****8000", "role": "owner" },
      "organization": { "id": "o1", "name": "我的空间", "slug": "u-1234567890" },
      "controller": { "id": "c1", "name": "Mac", "key": "secret-key", "server": "https://183.195.251.174:44205" },
      "hostEnrollment": { "ticket": "t1", "link": "deskremote://enroll?server=https%3A%2F%2F183.195.251.174%3A44205&ticket=t1&mode=deploy", "expires": 1700000000000, "server": "https://183.195.251.174:44205" }
    }
    """
    let decoded = try JSONDecoder().decode(DeskDirectAuthResult.self, from: Data(sample.utf8))
    #expect(decoded.user.displayAccount == "+8613800138000")
    #expect(decoded.controller?.key == "secret-key")
    #expect(decoded.hostEnrollment?.ticket == "t1")
}

@Test func masksLocalSecretsForDisplay() {
    let key = "0123456789abcdef0123456789abcdef"
    let masked = LocalSecretStorage.masked(key)
    #expect(masked.hasSuffix("cdef"))
    #expect(!masked.contains("0123456789"))
    #expect(LocalSecretStorage.masked("short") == String(repeating: "•", count: 8))
    #expect(LocalSecretStorage.masked("") == String(repeating: "•", count: 8))
}

@Test func tightensLocalSecretFilePermissions() throws {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appending(path: "desk-perm-\(UUID().uuidString)")
    try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
    defer { try? manager.removeItem(at: directory) }
    let file = directory.appending(path: "agent.json")
    #expect(manager.createFile(atPath: file.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o644]))

    #expect(LocalSecretStorage.restrictPermissions(atPath: file.path, mode: 0o600))
    #expect(LocalSecretStorage.restrictPermissions(atPath: directory.path, mode: 0o700))
    let fileMode = try #require(manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
    let directoryMode = try #require(manager.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)
    #expect(fileMode.intValue & 0o777 == 0o600)
    #expect(directoryMode.intValue & 0o777 == 0o700)

    let link = directory.appending(path: "link.json")
    try manager.createSymbolicLink(at: link, withDestinationURL: file)
    #expect(!LocalSecretStorage.restrictPermissions(atPath: link.path, mode: 0o644))
    #expect(!LocalSecretStorage.restrictPermissions(atPath: directory.appending(path: "missing").path, mode: 0o600))
}

@Test func parsesDirectAndRelayedMeshPaths() {
    let relayed = DeskNetworkPath.parse("pong from studio (100.64.0.5) via DERP(sha) in 48ms\n")
    #expect(relayed == DeskNetworkPath(direct: false, relay: "sha", latencyMs: 48))
    let upgraded = DeskNetworkPath.parse("""
    pong from studio (100.64.0.5) via DERP(sha) in 48ms
    pong from studio (100.64.0.5) via 203.0.113.9:41641 in 7ms
    """)
    #expect(upgraded == DeskNetworkPath(direct: true, relay: nil, latencyMs: 7))
    #expect(DeskNetworkPath.parse("timeout").direct == false)
}

@Test func choosesNegotiatedProfileByPath() throws {
    let negotiated = DeskStreamNegotiation(
        quality: "auto", codec: "hevc",
        direct: DeskStreamProfile(tier: "2160p60", width: 3840, height: 2160, fps: 60, codec: "hevc", bitrateKbps: 50_000),
        relay: DeskStreamProfile(tier: "1080p60", width: 1920, height: 1080, fps: 60, codec: "hevc", bitrateKbps: 12_000))
    #expect(StreamQuality.auto.profile(negotiated: negotiated, direct: true).tier == "2160p60")
    #expect(StreamQuality.auto.profile(negotiated: negotiated, direct: false) == .disabled)
    #expect(StreamQuality.auto.profile(negotiated: nil, direct: false) == .disabled)
    #expect(throws: DeskError.self) {
        try StreamQuality.arguments(address: "100.64.0.5", profile: .disabled)
    }
    let arguments = try StreamQuality.arguments(address: "100.64.0.5", profile: negotiated.direct)
    #expect(arguments.contains("3840x2160"))
    #expect(arguments.contains("50000"))
}
