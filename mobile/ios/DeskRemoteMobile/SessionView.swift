import DeskCore
import SwiftUI
import UniformTypeIdentifiers

struct SessionView: View {
    @Environment(MobileModel.self) private var model
    @State private var pin = ""
    @State private var importingFile = false
    @State private var confirmingEnd = false

    var body: some View {
        NavigationStack {
            List {
                statusSection

                if !model.meshJoined {
                    MeshSection()
                }

                if let address = model.session?.address {
                    Section {
                        CopyRow(title: "被控电脑私网地址", value: address)
                        Text("打开 Moonlight，点右上角「+」添加电脑，输入上面的地址。添加后点该电脑开始配对，Moonlight 会显示一个 4 位 PIN。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button {
                            Task { await model.openMoonlight() }
                        } label: {
                            Label(ExternalApps.isInstalled(ExternalApps.moonlight) ? "打开 Moonlight" : "安装 Moonlight",
                                  systemImage: "play.rectangle")
                        }
                    } header: {
                        Text("② 在 Moonlight 中添加电脑")
                    }
                }

                pairingSection
                streamSection
                controlsSection
                transferSection

                Section {
                    Button("结束远控会话", role: .destructive) { confirmingEnd = true }
                }
            }
            .navigationTitle(model.sessionDeviceName ?? "远控会话")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("结束远控会话？", isPresented: $confirmingEnd, titleVisibility: .visible) {
                Button("结束会话", role: .destructive) { Task { await model.endSession() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("结束后 Moonlight 的画面会断开。")
            }
            .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { Task { await model.sendFile(url) } }
                case .failure(let error):
                    model.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private var statusSection: some View {
        Section("会话状态") {
            LabeledContent("状态", value: "已连接")
            if let path = model.reportedPath {
                LabeledContent("传输路径", value: path.label)
            }
            if let profile = model.recommendedProfile {
                LabeledContent("推荐画质", value: profile.summary)
            }
            if let expires = model.session?.expires {
                LabeledContent("租约到期") {
                    Text(Date(timeIntervalSince1970: expires / 1000), style: .relative)
                }
            }
            Text("切换到 Moonlight 后，会话最多保持 10 分钟。请在此之前回到本应用一次，以便继续续期。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var pairingSection: some View {
        Section {
            if model.pairingCompleted {
                Label("配对已完成", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                TextField("Moonlight 显示的 4 位 PIN", text: $pin)
                    .keyboardType(.numberPad)
                    .font(.title3.monospacedDigit())
                    .onChange(of: pin) { _, value in
                        let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                        if digits != value { pin = digits }
                    }
                Button {
                    let value = pin
                    Task { await model.submitPairingPin(value) }
                } label: {
                    Label("提交 PIN", systemImage: "number.circle")
                }
                .disabled(pin.count != 4)
                if model.pairingSubmitted {
                    Button {
                        Task { await model.completePairing() }
                    } label: {
                        Label("Moonlight 已显示配对成功，配对完成", systemImage: "checkmark.circle")
                    }
                }
            }
        } header: {
            Text("③ 输入配对 PIN")
        } footer: {
            Text("已在这台手机上配对过同一台电脑时可跳过此步。")
        }
    }

    @ViewBuilder
    private var streamSection: some View {
        Section {
            // Direct-only: there is no relay choice. Reporting a relay path would end the session.
            Picker("连接方式（用于推荐画质）", selection: Binding<DeskStreamPathClass?>(
                get: { model.reportedPath },
                set: { value in if let value { Task { await model.reportPath(value) } } }
            )) {
                Text("未选择").tag(DeskStreamPathClass?.none)
                ForEach(MobileModel.reportablePaths) { path in
                    Text(path.label).tag(DeskStreamPathClass?.some(path))
                }
            }
            if let profile = model.recommendedProfile {
                Text("在 Moonlight 设置中选择：分辨率 \(profile.width)×\(profile.height)，帧率 \(profile.fps) FPS，码率 \(max(1, profile.bitrateKbps / 1000)) Mbps，视频编码自动。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                Task { await model.openMoonlight() }
            } label: {
                Label("打开 Moonlight 开始远控", systemImage: "play.circle.fill").font(.headline)
            }
            if !ExternalApps.isInstalled(ExternalApps.moonlight) {
                Text("未检测到 Moonlight 的跳转方式。请手动打开 Moonlight，点选已添加的电脑，再选择「Desktop」。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("④ 开始远控")
        }
    }

    @ViewBuilder
    private var controlsSection: some View {
        let capabilities = model.capabilities
        if capabilities?.privacyScreen == true || capabilities?.remoteLock == true {
            Section {
                if capabilities?.privacyScreen == true {
                    Toggle("隐私屏（对方显示器黑屏）", isOn: Binding(
                        get: { model.controls.privacyScreen },
                        set: { value in Task { await model.updateControls(privacyScreen: value) } }
                    ))
                    Toggle("屏蔽对方键鼠", isOn: Binding(
                        get: { model.controls.blockInput },
                        set: { value in Task { await model.updateControls(blockInput: value) } }
                    ))
                }
                if capabilities?.remoteLock == true {
                    Toggle("断开后锁屏", isOn: Binding(
                        get: { model.controls.lockOnEnd },
                        set: { value in Task { await model.updateControls(lockOnEnd: value) } }
                    ))
                    Button {
                        Task { await model.lockNow() }
                    } label: {
                        Label("立即锁屏", systemImage: "lock.fill")
                    }
                }
            } header: {
                Text("会话控制")
            }
            .disabled(model.controlsBusy)
        }
    }

    @ViewBuilder
    private var transferSection: some View {
        let capabilities = model.capabilities
        Section {
            if capabilities?.fileTransfer == true {
                if let receiving = model.receiving {
                    ProgressView(value: receiving.fraction) {
                        Text("正在接收 \(receiving.name)").lineLimit(1)
                    } currentValueLabel: {
                        Text("\(Int(receiving.fraction * 100))%")
                    }
                }
                if let transfer = model.transfer {
                    ProgressView(value: transfer.fraction) {
                        Text("正在发送 \(transfer.name)").lineLimit(1)
                    } currentValueLabel: {
                        Text("\(Int(transfer.fraction * 100))%")
                    }
                } else {
                    Button {
                        importingFile = true
                    } label: {
                        Label("从「文件」选择并发送", systemImage: "folder")
                    }
                }
            } else {
                Text("本次会话不能传输文件：组织未开放文件传输，或被控端版本过旧、尚未接入直连网络。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text("剪贴板同步、隐私屏、屏蔽键鼠和远程锁屏：当前版本未开放。")
                .font(.footnote).foregroundStyle(.secondary)
        } header: {
            Text("文件")
        } footer: {
            Text("文件只在两台设备直连时传输，服务器不中转；完成后校验 SHA-256。对方保存在「下载/DeskRemote」，对方发来的文件保存在本 App 的 DeskRemote 文件夹。无法直连时请确认双方在线，或切换网络（例如手机热点）后重试。")
        }
    }
}
