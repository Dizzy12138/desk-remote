import DeskCore
import SwiftUI

struct HomeView: View {
    @Environment(MobileModel.self) private var model
    @State private var code = ""
    @State private var password = ""

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                if let stage = model.stage {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(stage).font(.callout.weight(.medium))
                            Spacer()
                            Button("取消") { model.cancelConnecting() }
                                .buttonStyle(.bordered)
                        }
                    }
                }

                if !model.meshJoined {
                    MeshSection()
                }

                Section("按设备码连接") {
                    TextField("9 位设备码", text: $code)
                        .keyboardType(.numberPad)
                        .monospacedDigit()
                        .onChange(of: code) { _, value in
                            let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(9))
                            if digits != value { code = digits }
                        }
                    SecureField("连接密码 / 临时协助密码", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        let secret = password.trimmingCharacters(in: .whitespacesAndNewlines)
                        password = ""
                        model.connect(code: code, password: secret)
                    } label: {
                        Label("连接", systemImage: "arrow.right.circle.fill")
                    }
                    .disabled(code.count != 9 || password.trimmingCharacters(in: .whitespaces).isEmpty || model.busy)
                }

                Section {
                    if model.devices.isEmpty {
                        Text(model.loadingDevices ? "正在获取设备…" : "暂无授权设备。管理员为你授权设备后，它们会出现在这里。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.devices) { device in
                        DeviceRow(device: device, busy: model.busy) { model.connect(device: device) }
                    }
                } header: {
                    Text("我可控制的设备")
                }

                if model.meshJoined {
                    Section {
                        Button("重新查看入网信息") {
                            model.meshJoined = false
                        }
                    }
                }
            }
            .navigationTitle("Desk Remote")
            .refreshable { await model.refreshDevices() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let account = model.credentials?.account {
                            Text(account)
                        }
                        Picker("画质上限", selection: $model.quality) {
                            ForEach(StreamQuality.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Button("退出登录", role: .destructive) {
                            Task { await model.signOut() }
                        }
                    } label: {
                        Label("账号", systemImage: "person.crop.circle")
                    }
                }
            }
            .task {
                await model.refreshDevices()
                if model.mesh == nil && !model.meshJoined { await model.loadMeshEnrollment() }
            }
        }
    }
}

private struct DeviceRow: View {
    let device: DeskDevice
    let busy: Bool
    let connect: () -> Void

    private var statusText: String {
        switch device.status {
        case .ready: device.occupied ? "正在使用" : "可接收连接"
        case .unavailable: device.statusDetail ?? (device.networkReady == false ? "在线 · 等待组网" : "在线 · 串流服务不可用")
        case .offline: "失联"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(device.name).font(.headline)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(device.status == .ready && !device.occupied ? Color.green : .secondary)
            }
            Spacer()
            Button("连接", action: connect)
                .buttonStyle(.borderedProminent)
                .disabled(busy || device.occupied || device.status != .ready)
        }
    }
}
