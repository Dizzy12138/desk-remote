import DeskCore
import Foundation

/// Exercise the real model and its HTTP/SSE clients. Only the OS-specific dependencies are replaced.
@main
@MainActor
struct ControllerSessionProbe {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func waitFor(_ condition: () -> Bool, _ failure: String, seconds: Int = 6) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure(failure) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Controller model: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 3, let port = UInt16(CommandLine.arguments[1]),
              let key = env["DESK_TEST_OPERATOR"], let tmp = env["TMPDIR"] else {
            throw Failure("Run scripts/interop/controller-session.sh")
        }
        let scenario = CommandLine.arguments[2]
        let ultra = scenario == "live-loss" || scenario.hasPrefix("adapt-") || scenario == "auto-4k" || scenario == "sync-4k"
        UserDefaults.standard.register(defaults: [ControllerModel.synchronize4KKey: scenario == "sync-4k"])
        let folder = URL(fileURLWithPath: tmp, isDirectory: true)
        let player = folder.appending(path: scenario == "resume" ? "Moonlight" : "player")
        guard FileManager.default.isExecutableFile(atPath: player.path) else { throw Failure("Missing test player") }
        func recorded(_ action: String) -> Bool {
            let text = try? String(contentsOf: folder.appending(path: "actions"), encoding: .utf8)
            return text?.split(separator: "\n").contains(Substring(action)) == true
        }

        var probes: [Bool] = []
        let settings = ControllerSettings(server: "http://127.0.0.1:\(port)", key: key)
        if ["pre-paired", "no-desktop", "saved-no-pin"].contains(scenario) {
            let scope = DeskAPI.sha256Hex(settings.server + "\n" + settings.key)
            let profile = URL.applicationSupportDirectory.appending(path: "DeskRemote/Players").appending(path: scope)
            _ = try MoonlightDiagnostics(profile: profile)
        }
        let model = ControllerModel(settings: settings, runtime: ControllerRuntime(
            player: { player },
            prepare: { _, _ in },
            probe: { address, establishing in
                probes.append(establishing)
                let labRunning = !scenario.hasPrefix("live-") || FileManager.default.fileExists(atPath: folder.appending(path: "guard").path)
                let direct = labRunning && scenario != "blocked-udp" && address == "100.64.0.42" && !(scenario == "second-probe" && probes.count > 1)
                    && !(scenario == "adapt-route" && probes.count > 2)
                return DeskNetworkPath(direct: direct, relay: direct ? nil : "test", latencyMs: 8)
            },
            trace: { line in
                // One DESK-TIMING summary per connection; controller-session.py prints its breakdown.
                guard line.hasPrefix(ConnectPhases.prefix) else { return }
                let url = folder.appending(path: "timing")
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                guard let file = try? FileHandle(forWritingTo: url) else { return }
                defer { try? file.close() }
                _ = try? file.seekToEnd()
                try? file.write(contentsOf: Data((line + "\n").utf8))
            }
        ))
        defer { model.disconnect() }
        // live-native takes a fixed tier from fps-soak.py (default 1080p60).
        let tier = scenario == "live-native" ? (env["DESK_TEST_TIER"] ?? "1080p60") : "1080p60"
        guard let size = ["1080p60": (1920, 1080), "1440p60": (2560, 1440), "2160p60": (3840, 2160)][tier] else {
            throw Failure("invalid tier")
        }
        let quality: StreamQuality = scenario == "adapt-manual" ? .ultra : ultra ? .auto :
            tier == "2160p60" ? .ultra : tier == "1440p60" ? .high : .standard
        let connecting = ContinuousClock.now
        let connect = Task {
            await model.connect(code: "123456789", password: "fixture-password", quality: quality)
        }
        if scenario == "cancel-recovery" {
            try await waitFor({ model.connectionStage?.contains("等待远端") == true }, "missing startup progress")
            model.disconnect()
            await connect.value
            guard model.activeLease == nil, model.sessionError == nil, !model.busy,
                  model.connectionStage == nil else { throw Failure("cancellation left pending recovery") }
            return
        }
        if scenario == "cancel" || scenario == "cancel-consent" {
            let stage = scenario == "cancel" ? "pair" : "consent"
            try await waitFor({ recorded(stage) }, "\(stage) did not start")
            if stage == "consent", model.waitingConsentLease == nil {
                throw Failure("controller never entered the consent wait")
            }
            model.disconnect()
        }
        await connect.value
        if scenario == "delayed-exit", ContinuousClock.now - connecting >= .seconds(4) {
            throw Failure("pairing waited for the confirmation dialog after Desktop was available")
        }
        func finishLive() async throws {
            // Quit only the disposable lab Desktop, allowing Moonlight to
            // flush its global rendering counters before releasing the lease.
            let scope = DeskAPI.sha256Hex(settings.server + "\n" + settings.key)
            let profile = URL.applicationSupportDirectory.appending(path: "DeskRemote/Players").appending(path: scope)
            let closer = try MoonlightDiagnostics(profile: profile)
            defer { withExtendedLifetime(closer) {} }
            _ = try? await MacTools.run(player, ["quit", "100.64.0.42"], timeout: 12,
                                       workingDirectory: closer.directory)
            if model.activeLease != nil { try await Task.sleep(for: .seconds(2)) }
            model.disconnect()
        }
        switch scenario {
        case "resume":
            try await waitFor({ recorded("play") }, "missing first stream")
            let previous = model.activeLease
            model.disconnect()
            try await waitFor({ model.activeLease == nil && recorded("release") }, "first release failed")
            probes.removeAll()
            await model.connect(code: "123456789", password: "fixture-password", quality: .standard)
            try await waitFor({ recorded("replay") }, "missing second stream")
            guard let lease = model.activeLease, lease != previous, probes == [false, false] else {
                throw Failure("reconnect requires fresh lease and two direct checks")
            }
            model.disconnect()
        case "live-native":
            guard let seconds = Int(env["DESK_TEST_SECONDS"] ?? ""), (60...420).contains(seconds) else {
                throw Failure("invalid native playback duration")
            }
            do {
                try await waitFor({ model.videoState == .packet || model.videoState == .rendering ||
                                   model.activeLease == nil }, "no incoming video", seconds: 25)
                guard let lease = model.activeLease else { throw Failure(model.sessionError ?? "player closed") }
                let started = ContinuousClock.now
                let deadline = started + .seconds(seconds)
                var next = started
                while ContinuousClock.now < deadline {
                    guard let profile = model.activeProfile, profile.width == size.0, profile.height == size.1,
                          profile.fps == 60, model.activePath?.direct == true, model.activeLease == lease,
                          model.sessionError == nil, model.videoState == .packet || model.videoState == .rendering
                    else { throw Failure(model.sessionError ?? "native live session interrupted") }
                    if ContinuousClock.now >= next {
                        let elapsed = (ContinuousClock.now - started).components.seconds
                        let line = "\(tier) elapsed=\(elapsed)s signal=\(model.videoState.label) loss=\(model.videoLoss)\n"
                        FileHandle.standardOutput.write(Data(line.utf8))
                        next += .seconds(15)
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
                try await finishLive()
            } catch {
                model.disconnect()
                try? await waitFor({ recorded("release") }, "lease release failed")
                throw error
            }
        case "live-loss":
            guard model.activeProfile?.height == 2160 else { throw Failure(model.sessionError ?? "no initial 4K profile") }
            let started = ContinuousClock.now
            print("Setup including pairing: \(started - connecting)")
            let deadline = started + .seconds(55)
            var last = ""
            var lowered: ContinuousClock.Instant?
            while ContinuousClock.now < deadline {
                guard let profile = model.activeProfile, model.activeLease != nil else {
                    throw Failure(model.sessionError ?? "player closed")
                }
                let label = "\(profile.height)p \(model.videoState.label) loss=\(model.videoLoss)"
                if label != last {
                    print("\(ContinuousClock.now - started)  \(label)")
                    last = label
                }
                if profile.height == 1440 && model.videoState == .packet {
                    if let lowered, ContinuousClock.now - lowered > .seconds(15) { break }
                    if lowered == nil { lowered = .now }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard let lowered, ContinuousClock.now - lowered >= .seconds(15), model.activeProfile?.height == 1440,
                  model.sessionError == nil, model.videoState == .packet else { throw Failure("no stable 1440p packet recovery") }
            try await finishLive()
        case "adapt-loss", "adapt-retry":
            try await waitFor({ recorded("play-1440") }, "missing automatic fallback", seconds: 17)
            guard model.activeProfile?.height == 1440, model.sessionNotice?.contains("1440") == true,
                  model.activeLease != nil, model.sessionError == nil, probes.count >= 3 else {
                throw Failure("automatic downgrade lost lease or profile")
            }
            model.disconnect()
        case "adapt-recovery", "adapt-probe", "adapt-cancel":
            let action = scenario == "adapt-probe" ? "play-2160" : "verify"
            try await waitFor({ recorded(action) }, "missing preflight", seconds: 17)
            if scenario != "adapt-cancel" {
                try await Task.sleep(for: .milliseconds(1450))
                guard model.activeProfile?.height == 2160, model.activeLease != nil, model.sessionError == nil else {
                    throw Failure("recovered signal must leave original stream running")
                }
            }
            model.disconnect()
        case "adapt-limit", "adapt-revoke", "adapt-route", "adapt-capture", "adapt-manual":
            try await waitFor({ model.activeLease == nil && model.sessionError != nil },
                              "failed fallback did not release")
        case "cold-encoder", "slow", "approved", "delayed-exit", "settling", "confirmed-after-error", "auto-4k", "sync-4k", "pre-paired",
             "saved-no-pin", "missed-consent", "release-retry":
            try await waitFor({ recorded("play") }, "player did not launch")
            guard model.activeLease != nil, model.activePath?.direct == true,
                  model.activeProfile?.height == (ultra ? 2160 : 1080), model.sessionError == nil else {
                throw Failure("missing active direct session after pairing")
            }
            model.disconnect()
        case "unconfirmed", "no-desktop", "pair-exit-zero", "missing-pin":
            let expected = scenario == "no-desktop" ? "未提供 Desktop" : scenario == "missing-pin" ? "未收到配对授权" : "配对失败"
            guard model.activeLease == nil, model.sessionError?.contains(expected) == true else {
                throw Failure("unconfirmed pair must not open stream")
            }
        case "cancel", "cancel-consent":
            guard model.activeLease == nil, model.waitingConsentLease == nil,
                  model.sessionError == nil else { throw Failure("cancelled attempt left an active session or error") }
        case "blocked-udp":
            guard probes == [true], model.activeLease == nil, model.directPathFailed else {
                throw Failure("failed first probe must trigger automatic diagnostics and release")
            }
            let output = Data(#"{"UDP":false,"IPv4CanSend":true,"IPv6CanSend":false}"#.utf8)
            let result = DirectPathDiagnosis.interpret(netcheckOutput: output, exitStatus: 0)
            guard result.findings == [.udpBlocked], result.summary.contains("UDP") else {
                throw Failure("blocked UDP must be explained")
            }
        case "second-probe":
            guard probes == [true, false], model.directPathFailed, model.activeLease == nil, model.sessionError?.contains("直连") == true else {
                throw Failure("relayed second probe must fail before playback")
            }
        case "old-policy":
            guard probes.isEmpty, model.sessionError?.contains("直连") == true else {
                throw Failure("a relay-enabled server must be rejected before pairing")
            }
        case "capture", "ended", "revoked":
            let expected = scenario == "capture" ? "503" : "TEST_HOST_ENDED"
            try await waitFor({ model.activeLease == nil && model.sessionError?.contains(expected) == true },
                              "missing disconnect reason \(expected)")
        default:
            throw Failure("unknown case")
        }
        try await waitFor({ !model.busy && model.activeLease == nil && recorded("release") },
                          "connection or lease was not released")
        guard model.activeProfile == nil, model.activePath == nil, model.connectionStage == nil else {
            throw Failure("stale session state")
        }
    }
}
