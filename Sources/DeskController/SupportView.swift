import AppKit
import Darwin
import DeskCore
import SwiftUI

/// The bundled Sunshine captures the screen and injects remote input, so macOS lists it, not
/// Desk Remote, under Screen Recording and Accessibility.
enum HostPermissions {
    static var sunshine: URL? {
        guard let url = Bundle.main.resourceURL?.appending(path: "Vendor/Sunshine.app"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Deep link into System Settings › Privacy & Security (Privacy_ScreenCapture, Privacy_Accessibility).
    @MainActor static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor static func revealSunshine() {
        if let sunshine { NSWorkspace.shared.activateFileViewerSelecting([sunshine]) }
    }

    /// Key for the one-time checklist, per bundled Sunshine version (TCC keys on the app's identity).
    static var checklistKey: String {
        let version = sunshine.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
        return "hostPermissionChecklist.\(version ?? "unknown")"
    }
}

struct PermissionHelp: View {
    let reason: String
    let model: ControllerModel
    let monitor: HostSessionMonitor
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if RTCBuild.enabled {
                Text(reason == "capture-permission"
                     ? "对方还看不到这台 Mac 的画面。请在「系统设置 › 隐私与安全性 › 屏幕与系统音频录制」中打开「Desk Remote」。系统随后询问能否直接访问屏幕时，请选「允许」。"
                     : "请确认已安装完整的 Desk Remote 2.0，并检查屏幕录制权限。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("打开录屏设置") { HostPermissions.open("Privacy_ScreenCapture") }
            } else if reason == "capture" && !HostCapability.canHost {
                Text(HostCapability.unsupportedHostMessage)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if reason == "capture-permission" || reason == "accessibility-permission" {
                let capture = reason == "capture-permission"
                Text(capture ? "屏幕由 Desk Remote 内置的串流组件 Sunshine 采集。请在「系统设置 › 隐私与安全性 › 屏幕与系统音频录制」中打开「Sunshine」，再返回重新检测。" :
                        "远程键盘和鼠标由内置的 Sunshine 执行。请在「系统设置 › 隐私与安全性 › 辅助功能」中打开「Sunshine」，再返回重新检测。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(capture ? "打开屏幕录制设置" : "打开辅助功能设置") {
                    HostPermissions.open(capture ? "Privacy_ScreenCapture" : "Privacy_Accessibility")
                }
                if HostPermissions.sunshine != nil {
                    Text("列表中没有 Sunshine？点列表下方的「+」，选择访达中显示的 Sunshine。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("在访达中显示 Sunshine") { HostPermissions.revealSunshine() }
                }
            } else {
                Text("确认显示器已连接并唤醒，桌面已解锁，然后重新检测。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Button(checking ? "正在检测…" : "重新检测串流") {
                checking = true
                Task {
                    defer { checking = false }
                    do {
                        _ = try await HostAgentClient.localValue("retry-capture")
                        await monitor.reload(recheck: true)
                    } catch { model.sessionError = error.localizedDescription }
                }
            }.disabled(checking)
        }
    }
}

/// One-time checklist for hosting. Sunshine asks for Screen Recording itself when it first starts,
/// but nothing asks for Accessibility, and no process can read another app's Accessibility grant
/// (the TCC database needs Full Disk Access). Without it remote input fails silently, so name the
/// exact entries the user will see.
struct HostPermissionChecklist: View {
    @AppStorage(HostPermissions.checklistKey) private var done = false

    var body: some View {
        if !done, HostPermissions.sunshine != nil, HostCapability.canHost {
            VStack(alignment: .leading, spacing: 6) {
                Text("首次接收前请确认两项系统权限").font(.callout.weight(.semibold))
                Text("1. 屏幕与系统音频录制：打开「Sunshine」。首次启动时系统会弹窗询问，选择「打开系统设置」后开启。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("2. 辅助功能：打开「Sunshine」，否则对方只能看画面、无法操作键盘鼠标。列表中没有时，点「+」选择访达中显示的 Sunshine。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("屏幕录制") { HostPermissions.open("Privacy_ScreenCapture") }
                    Button("辅助功能") {
                        HostPermissions.open("Privacy_Accessibility")
                        HostPermissions.revealSunshine()
                    }
                    Spacer()
                    Button("已完成") { done = true }.buttonStyle(.borderedProminent)
                }.controlSize(.small)
            }
            .padding(10)
            .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

private enum Maintenance: String, Identifiable {
    case repair, uninstall
    var id: String { rawValue }
    var title: String { self == .repair ? "修复组件" : "卸载 Desk Remote" }
    static let helper = "/Library/PrivilegedHelperTools/local.deskremote.maintenance"

    static var installed: Bool {
        var info = stat()
        for directory in ["/Library", "/Library/PrivilegedHelperTools"] {
            guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == 0, info.st_mode & 0o022 == 0 else { return false }
        }
        return lstat(helper, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
            info.st_nlink == 1 && info.st_uid == 0 && info.st_mode & 0o022 == 0 &&
            FileManager.default.isExecutableFile(atPath: helper)
    }

    func run() async throws {
        guard Self.installed else { throw DeskError.response("维护工具不可用，请覆盖安装最新版通用包。") }
        // Both commands are fixed. No path, credentials or options from the UI are passed to the shell.
        let script = switch self {
        case .repair: #"do shell script "/Library/PrivilegedHelperTools/local.deskremote.maintenance repair" with administrator privileges"#
        case .uninstall: #"do shell script "/Library/PrivilegedHelperTools/local.deskremote.maintenance uninstall" with administrator privileges"#
        }
        let result = try await MacTools.run(URL(fileURLWithPath: "/usr/bin/osascript"), ["-e", script], timeout: 150)
        guard result.status == 0 else {
            throw DeskError.response("操作已取消或未完成。请输入任一 Mac 管理员的名称和密码后重试，必要时覆盖安装最新版。")
        }
    }
}

struct SupportView: View {
    let model: ControllerModel
    let monitor: HostSessionMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var action: Maintenance?
    @State private var checking = false
    @State private var network = "待检查"
    @State private var message: String?
    @State private var networkCheck = NetworkCheck()
    private var active: Bool {
        model.busy || model.activeLease != nil || monitor.localDevice?.activeSession != nil ||
        monitor.localDevice?.pendingSession != nil || monitor.actionBusy
    }
    private var registration: String {
        if monitor.identityIssue != nil { return "登记文件需要恢复" }
        if monitor.upgradeError != nil { return "代理更新失败" }
        if monitor.monitorIssue != nil { return "状态无法读取" }
        if monitor.hostServer == nil { return "未绑定，仅控制其他设备可跳过" }
        if !monitor.receiving { return "已关闭接收" }
        return monitor.localDevice == nil ? "正在获取状态" : "已登记"
    }
    private var status: [(String, String)] {
        let issue = monitor.localDevice?.healthReason.flatMap { DeskHostIssue(rawValue: $0)?.rawValue }
        return [
            ("控制账号", model.settings == nil ? "未登录" : (model.monitorError == nil ? "已登录" : "无法获取设备")),
            ("本机登记", registration), ("直连组件", network),
            ("版本检查", model.versionCheckFailed ? "协调服务不可达或响应异常" : (model.updateStatus == nil ? "暂无结果" : "已检查")),
            ("串流组件", RTCBuild.enabled ? (FileManager.default.isExecutableFile(atPath: RTCBuild.executable.path) ? "WebRTC · H.264" : "需要重新安装") : MacTools.application("Moonlight") == nil || MacTools.application("Sunshine") == nil ? "需要检查安装" :
                (HostCapability.canHost ? "已安装" : "已安装（Intel 机型仅可控制其他设备）")),
            ("接收检测", !monitor.receiving || monitor.localDevice == nil ? "未检测" : (issue ?? "未报告异常")),
            ("当前会话", model.activeLease == nil ? "未发起连接" : model.videoState.label)
        ]
    }
    private var server: String {
        model.settings?.server ?? monitor.hostServer ?? HostDeployment.presetServer ?? DeskAPI.defaultServer
    }
    private func check() async {
        guard !checking && !monitor.maintaining else { return }
        checking = true
        defer { checking = false }
        do {
            if RTCBuild.enabled { network = "WebRTC · 仅 UDP 直连" }
            else { try await ManagedNetwork.requireDirectComponents(); network = "仅直连，服务可用" }
        }
        catch {
            network = error.localizedDescription.contains("尚未获准") ? "当前账户未获授权，请点「修复组件」" : "组件或服务未就绪"
        }
        if Task.isCancelled { return }
        await monitor.reload(recheck: true)
        if model.settings != nil { await model.refresh() }
        await model.checkUpdate(serverHint: monitor.hostServer)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("帮助与诊断").font(.title2.bold())
                Spacer()
                Text("Desk Remote \(DeskClientInfo.version)").foregroundStyle(.secondary)
            }
            GroupBox {
                VStack(spacing: 8) {
                    ForEach(status, id: \.0) { label, value in
                        LabeledContent(label, value: value)
                    }
                }.padding(10)
            }
            HStack {
                Button(checking ? "检查中…" : "重新检查") { Task { await check() } }.disabled(checking)
                Button("复制诊断") {
                    // Timing lines hold phase durations, a hashed session tag and fixed notes: no address or account.
                    var timing = ConnectTimingLog.tail(ControllerModel.timingLogURL, count: 3)
                    if let last = model.lastConnectTiming, !timing.contains(last) { timing.append(last) }
                    let report = ["Desk Remote \(DeskClientInfo.version)", ProcessInfo.processInfo.operatingSystemVersionString] +
                        status.map { "\($0.0)  \($0.1)" } + (networkCheck.result.map { ["网络检测", $0.report] } ?? []) + timing
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report.joined(separator: "\n"), forType: .string)
                    message = "诊断已复制，未包含地址、设备码、账号或密码。"
                }
                if let reason = monitor.localDevice?.healthReason, monitor.receiving,
                   ["capture-permission", "accessibility-permission", "capture", "stream"].contains(reason) {
                    PermissionHelp(reason: reason, model: model, monitor: monitor)
                }
            }
            if RTCBuild.enabled {
                Text("仅支持双方使用 2.0 建立视频直连。无法连接时请检查双方 UDP 网络或尝试切换热点。")
            } else {
                GroupBox {
                    NetworkCheckView(check: networkCheck).padding(6)
                } label: {
                    Text("网络检测")
                }
                Text("两端需使用支持直连的版本。若无法建立点对点连接，请在两端分别运行网络检测，或更换网络重试。不会回退到中继。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let update = model.updateStatus, update.forceUpdate || update.updateAvailable {
                if let url = model.updateDownloadURL { Link("下载 \(update.latestVersion) 更新", destination: url) }
                else { Text("请联系管理员获取 Mac 版更新。") }
            }
            HStack {
                if let url = URL(string: server), (try? DeskAPI(server: server)) != nil {
                    Link("打开管理后台", destination: url.appending(path: "admin")).help(server)
                }
                Spacer()
                if let file = RTCBuild.enabled ? Bundle.main.url(forResource: "WebRTC-LICENSE", withExtension: "txt")
                    : Bundle.main.url(forResource: "THIRD-PARTY", withExtension: "txt", subdirectory: "Vendor") {
                    Button("第三方软件声明") { NSWorkspace.shared.open(file) }
                }
            }
            Divider()
            if RTCBuild.lab {
                // The maintenance tool belongs to the regular installation.
                Text("移除 Lab 版：退出后将它从「应用程序」移到废纸篓。").foregroundStyle(.secondary)
            } else if !Maintenance.installed {
                Text("未找到可用的维护工具，请覆盖安装最新通用包。").foregroundStyle(.orange)
            } else {
                Text(active ? "请先结束远程会话，再修复或卸载。" : RTCBuild.enabled
                     ? "卸载会移除应用和后台服务，保留设备身份、设置和下载文件。" : "修复会重启专属组网服务，并允许当前登录的账户使用它。卸载会保留设备身份、设置和下载文件。")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    if !RTCBuild.enabled { Button("修复组件…") { action = .repair } }
                    Button("卸载…", role: .destructive) { action = .uninstall }
                }.disabled(active || checking)
            }
            if let message { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                if monitor.maintaining { ProgressView().controlSize(.small); Text("正在维护…") }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 490)
        .padding(22)
        .disabled(monitor.maintaining)
        .interactiveDismissDisabled(monitor.maintaining)
        .task { await check() }
        .onDisappear { networkCheck.cancel() }
        .alert(item: $action) { selected in
            let detail = selected == .repair ? "专属组网服务和已启用的登录代理会重启，可能中断连接。" :
                "会移除本机应用和服务并退出。保留本机账户、设备身份和下载文件，不会删除管理后台的登记。"
            return Alert(title: Text("\(selected.title)？"), message: Text(detail + "需要 Mac 管理员授权。"),
                         primaryButton: .destructive(Text(selected.title)) {
                             Task { await perform(selected) }
                         }, secondaryButton: .cancel(Text("取消")))
        }
    }

    private func perform(_ selected: Maintenance) async {
        guard !active, !monitor.maintaining else { return }
        monitor.prepareMaintenance()
        message = nil
        do {
            try await selected.run()
            if selected == .uninstall { monitor.completeUninstall(); NSApplication.shared.terminate(nil); return }
            message = "修复已执行，正在核对服务状态。"
        } catch { message = error.localizedDescription }
        await monitor.finishMaintenance()
        await check()
        if message?.hasPrefix("修复已执行") == true { message = "修复已执行，请查看上方检查结果。" }
    }
}
