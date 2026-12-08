import DeskCore
import Foundation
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
        "--bitrate", "40000", "--display-mode", "windowed", "--absolute-mouse", "--no-game-optimization",
    ])
    #expect(try StreamQuality.high.arguments(address: "100.64.0.20").contains("2560x1440"))
    #expect(try StreamQuality.standard.arguments(address: "100.64.0.20").contains("1920x1080"))
}

@Test func requiresTLSExceptForLoopback() throws {
    _ = try DeskAPI(server: "https://desk.example.org")
    _ = try DeskAPI(server: "http://127.0.0.1:8787")
    for server in ["http://desk.example.org", "http://127.0.0.1.example.com", "https://user@desk.example.org", "https://desk.example.org/path"] {
        #expect(throws: DeskError.self) { try DeskAPI(server: server) }
    }
}

@Test func opensApprovalAtConfiguredWebHost() throws {
    let api = try DeskAPI(server: "https://desk.example.org/")
    #expect(api.approvalURL(code: "12AB34CD").absoluteString == "https://desk.example.org/admin#approve=12AB34CD")
}

@Test func parsesAndBuildsRuntimeEnrollmentLinks() throws {
    let ticket = String(repeating: "t", count: 43)
    let raw = "deskremote://enroll?server=https%3A%2F%2Fdesk.example.cn&ticket=\(ticket)&mode=deploy"
    let parsed = try DeskEnrollmentLink(string: raw)
    #expect(parsed.server == "https://desk.example.cn")
    #expect(parsed.ticket == ticket)
    #expect(parsed.mode == .deploy)
    #expect(parsed.profile.deployment == true)
    #expect(parsed.profile.hostOnly == true)

    let rebuilt = try DeskEnrollmentLink(url: parsed.url)
    #expect(rebuilt == parsed)

    for invalid in [
        "https://desk.example.cn/enroll?ticket=\(ticket)",
        "deskremote://enroll?server=http%3A%2F%2Fdesk.example.cn&ticket=\(ticket)",
        "deskremote://enroll?server=https%3A%2F%2Fdesk.example.cn&ticket=short",
    ] {
        #expect(throws: DeskError.self) { try DeskEnrollmentLink(string: invalid) }
    }
}

@Test func formatsMultiDisplayLabelsAndClientVersion() {
    #expect(DeskClientInfo.version == "1.0.0")
    let primary = DeskDisplayInfo(index: 0, name: "主显示器", width: 3840, height: 2160, primary: true)
    let secondary = DeskDisplayInfo(index: 1, name: nil, width: 2560, height: 1440, primary: false)
    #expect(primary.displayName == "主显示器 (3840×2160 · 主屏)")
    #expect(secondary.displayName == "显示器 2 (2560×1440)")
}

@Test func validatesBuiltInDefaultServerAndDecodesDirectAuth() throws {
    _ = try DeskAPI(server: DeskAPI.defaultServer)
    #expect(DeskAPI.pinnedBootstrapCertSHA256.count == 64)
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
