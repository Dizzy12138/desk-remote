import AppKit
import DeskCore
import SwiftUI

// Native view render, never orders a window on-screen. The fixture target has no app entry point,
// startup actions, network refresh tasks, agent, installer, registered account or deployment profiles.
@main @MainActor
struct DesktopLayout {
    static func main() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        guard root.path.hasPrefix("/private/tmp/desk-layout."),
              ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == root.path,
              ProcessInfo.processInfo.environment["HOME"] == root.path else { print("Fixture HOME mismatch"); exit(2) }
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let monitor = HostSessionMonitor()
        monitor.checked = true
        let model = ControllerModel(settings: nil)
        func render<V: View>(_ content: V, name: String, width: CGFloat, height: CGFloat, dark: Bool = false) throws {
            let rect = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: content.frame(width: width, height: height).background(.background))
            window.contentView = host
            host.frame = rect
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.16))
            host.layoutSubtreeIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: rect) else { print("Invalid drawing rectangle"); exit(3) }
            host.cacheDisplay(in: rect, to: image)
            guard let data = image.representation(using: .png, properties: [:]), data.count > 12_000 else { print("View could not be rendered", name, image.pixelsWide); exit(4) }
            try data.write(to: output.appending(path: name + ".png"), options: .atomic)
            print("PASS", name, image.pixelsWide, image.pixelsHigh)
            window.contentView = nil
        }
        try render(ControllerView(model: model, hostMonitor: monitor), name: "first-use", width: 820, height: 560)
        try render(SettingsView(model: model), name: "signin", width: 490, height: 570)
        monitor.identityIssue = "fixture"
        try render(ControllerView(model: model, hostMonitor: monitor), name: "restore", width: 820, height: 560)
        monitor.identityIssue = nil
        let account = ControllerSettings(server: "http://127.0.0.1:1", key: "local-fixture")
        let signed = ControllerModel(settings: account)
        signed.devices = try JSONDecoder().decode([DeskDevice].self, from: Data("""
          [{"id":"A","name":"设计工作站","code":"123456789","status":"ready","occupied":false},
           {"id":"B","name":"MacBook Air","code":"012345678","status":"offline","occupied":false},
           {"id":"C","name":"会议室","code":"333333333","status":"unavailable","occupied":false}]
        """.utf8))
        monitor.hostServer = account.server
        monitor.localConnectionPassword = "fixture"
        monitor.localDevice = try JSONDecoder().decode(DeskLocalDevice.self, from: Data("""
            {"code":"012345678","statusDetail":"需要录屏权限","healthReason":"capture-permission"}
        """.utf8))
        try render(ControllerView(model: signed, hostMonitor: monitor), name: "devices", width: 960, height: 650)
        monitor.receiving = false
        try render(ControllerView(model: signed, hostMonitor: monitor), name: "paused-dark", width: 820, height: 560, dark: true)
    }
}
