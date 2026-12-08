import DeskCore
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
