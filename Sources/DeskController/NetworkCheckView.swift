import AppKit
import DeskCore
import SwiftUI

/// Runs the bundled `tailscale netcheck` and keeps its interpretation for the view.
@MainActor
@Observable
final class NetworkCheck {
    private(set) var running = false
    private(set) var result: DirectPathDiagnosis?
    @ObservationIgnored private var task: Task<Void, Never>?

    func run() {
        task?.cancel()
        running = true
        result = nil
        task = Task { [weak self] in
            let diagnosis = await ManagedNetwork.diagnoseDirectPath()
            guard !Task.isCancelled, let self else { return }
            self.result = diagnosis
            self.running = false
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        running = false
    }
}

/// "网络检测": explains why no direct path could be established and what to try.
struct NetworkCheckView: View {
    let check: NetworkCheck
    /// Shown below a connection failure: run immediately instead of waiting for a click.
    var automatic = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(check.running ? "正在检测网络…" : (check.result == nil ? "网络检测" : "重新检测")) {
                    copied = false
                    check.run()
                }
                .disabled(check.running)
                if check.running { ProgressView().controlSize(.small) }
                Spacer()
                if let result = check.result {
                    Button(copied ? "已复制" : "复制结果") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.report, forType: .string)
                        copied = true
                    }
                    .buttonStyle(.borderless)
                }
            }
            if check.running {
                Text("正在检测本机网络是否允许直连，约需 5 至 20 秒。").font(.caption).foregroundStyle(.secondary)
            } else if let result = check.result {
                Label(result.summary, systemImage: result.looksHealthy ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(result.looksHealthy ? Color.primary : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(result.advice.enumerated()), id: \.offset) { index, line in
                    Text("\(index + 1). \(line)")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                ForEach(result.notes, id: \.self) { note in
                    Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if !automatic {
                Text("检查本机网络能否与对方建立点对点直连（UDP、NAT 类型、公网地址）。不会发送设备码或账号信息。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            // Each new failure inserts this view again: check the current network afresh.
            if automatic && !check.running { check.run() }
        }
    }
}
