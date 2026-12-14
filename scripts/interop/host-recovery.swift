import DeskCore
import Foundation

/// UI state only. No NSApplication, window, login item, Keychain, VPN or HTTP call.
@main
@MainActor
struct HostRecoveryProbe {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Host recovery: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let home = root.appending(path: "home")
        guard root.path.hasPrefix("/private/tmp/desk-recovery."),
              env["HOME"] == home.path, env["CFFIXED_USER_HOME"] == home.path,
              Bundle.main.bundleURL.path == root.appending(path: "HostRecovery.app").path,
              Bundle.main.bundleIdentifier == "org.example.DeskRecoveryFixture" else {
            throw Failure("Run scripts/interop/host-recovery.sh in its isolated bundle")
        }
        let calls = home.appending(path: "calls")
        let fault = home.appending(path: "fail-at")
        let profile = home.appending(path: "profile.json")
        let server = "http://127.0.0.1:1"
        try JSONEncoder().encode(DeskEnrollmentProfile(server: server, invitation: "fixture", expires: 0)).write(to: profile)
        final class Policy { var state = HostAgentClient.LoginState.enabled }
        let policy = Policy()
        let monitor = HostSessionMonitor { policy.state }
        defer { monitor.stopEmbeddedAgent() }

        func stage(_ command: String) throws {
            try command.write(to: fault, atomically: true, encoding: .utf8)
            try Data().write(to: calls)
        }
        func checkCalls(_ expected: [String]) throws {
            let actual = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").map(String.init)
            guard actual == expected else { throw Failure("expected \(expected), observed \(actual)") }
        }
        func checkRecovery() throws {
            guard monitor.identityIssue == HostIdentityError().localizedDescription,
                  monitor.upgradeError == nil, monitor.hostServer == nil,
                  monitor.localDevice == nil, monitor.localConnectionPassword == nil else {
                throw Failure("exit 78 must stop automatic retries and clear cached identity")
            }
        }
        func burst(recheck: Bool = false) async {
            let tasks = (0..<12).map { _ in Task { @MainActor in await monitor.reload(recheck: recheck) } }
            for task in tasks { await task.value }
        }

        try stage("registered-server")
        await burst()
        try checkRecovery()
        for _ in 0..<3 { await monitor.reload() }
        await burst()
        try checkCalls(["registered-server"])
        print("PASS concurrent reloads share one check; exit 78 pauses polling")

        try stage("registered-server")
        await burst(recheck: true)
        try checkRecovery()
        try checkCalls(["registered-server"])
        print("PASS explicit recheck while credentials are unavailable")

        for failed in ["registered-server", "local-identity"] {
            try stage(failed)
            do {
                _ = try await HostAgentClient.loadLocalIdentity(profile)
                throw Failure("missing credentials must not trigger automatic enrollment")
            } catch is HostIdentityError {}
            try checkCalls(failed == "registered-server" ? ["registered-server"] :
                           ["registered-server", "local-identity --show-secret"])
        }
        print("PASS missing credentials at either identity check never invoke the installer")

        try stage("installer")
        await monitor.reload(recheck: true)
        try checkRecovery()
        await monitor.reload()
        try checkCalls(["registered-server", "installer --upgrade-existing"])
        print("PASS an upgrade returning 78 requests recovery without repeated installs")

        try stage("none")
        await burst()
        try checkCalls([])
        await burst(recheck: true)
        try checkCalls(["registered-server", "installer --upgrade-existing", "get-connection-password", "device-health"])
        guard monitor.identityIssue == nil, monitor.hostServer == server,
              monitor.localDevice?.code == "123456789", monitor.localConnectionPassword == "fixture-only" else {
            throw Failure("manual recheck did not restore the host")
        }
        try stage("none")
        await burst()
        try checkCalls(["device-health"])
        print("PASS manual recheck restores the host; polling resumes without another upgrade")

        for (value, expected) in [("disabled", HostAgentClient.LoginState.disabled), ("true", .disabled),
                                  ("enabled", .enabled), ("false", .enabled), ("?", .unavailable)] {
            let list = "disabled services = {\n \"local.deskremote.agent\"  => \(value)\n}"
            guard HostAgentClient.loginState(from: list) == expected else { throw Failure("unrecognized policy \(value)") }
        }
        guard HostAgentClient.loginState(from: "") == .unavailable else { throw Failure("empty status accepted") }
        for blocked in [HostAgentClient.LoginState.disabled, .unavailable] {
            policy.state = blocked
            try stage("none")
            await burst()
            try checkCalls([])
            guard monitor.loginIssue != nil, monitor.localConnectionPassword == nil,
                  monitor.localDevice == nil, monitor.hostServer == server else { throw Failure("login policy ignored") }
        }
        print("PASS disabled/unknown login state suppresses fallback, credentials and heartbeat")

        policy.state = .enabled
        try stage("none")
        await burst()
        try checkCalls(["get-connection-password", "device-health"])
        let stale = Task { await monitor.reload() }
        let deadline = ContinuousClock.now + .seconds(5)
        while try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count < 3 {
            guard ContinuousClock.now < deadline else { throw Failure("delayed read did not begin") }
            try await Task.sleep(for: .milliseconds(10))
        }
        monitor.requireRecovery(HostIdentityError())
        await stale.value
        try checkRecovery()
        await monitor.decide(lease: "stale", approve: true) { _ in }
        await monitor.disconnectHost(lease: "stale") { _ in }
        try checkCalls(["get-connection-password", "device-health", "device-health"])
        print("PASS stale refresh cannot restore credentials or act on a replaced lease")

        try stage("none")
        await monitor.reload(recheck: true)
        try stage("device-health")
        await burst()
        try checkRecovery()
        await monitor.reload()
        try checkCalls(["device-health"])
        print("PASS a later identity failure clears cached device, server and password")

        try stage("none")
        enum Cancelled: Error { case byUser }
        do {
            try await monitor.restoreIdentity { throw Cancelled.byUser }
            throw Failure("cancelled restore reported success")
        } catch Cancelled.byUser {}
        guard !monitor.actionBusy else { throw Failure("cannot retry a cancelled recovery") }
        try checkRecovery()
        await burst()
        try checkCalls([])
        print("PASS cancelling owner recovery leaves the old registration on hold")

        let started = AsyncStream.makeStream(of: Void.self)
        let cancelled = Task {
            try await monitor.restoreIdentity {
                started.continuation.yield(())
                try await Task.sleep(for: .seconds(15))
                throw Failure("cancelled task continued into commit")
            }
        }
        for await _ in started.stream { break }
        started.continuation.finish()
        await monitor.reload(recheck: true)
        try checkCalls([])
        cancelled.cancel()
        do {
            try await cancelled.value
            throw Failure("late cancellation lost")
        } catch is CancellationError {}
        try checkRecovery()
        try checkCalls([])
        print("PASS parent cancellation stops pending verification before restart")

        policy.state = .disabled
        try await monitor.restoreIdentity {}
        guard !monitor.actionBusy, monitor.identityIssue == nil, monitor.loginIssue != nil,
              monitor.hostServer == server, monitor.localConnectionPassword == nil else {
            throw Failure("recovery must keep a disabled login item disabled")
        }
        try checkCalls(["registered-server", "installer --upgrade-existing"])
        print("PASS owner recovery does not enable a disabled job or read a connection password")
    }
}
