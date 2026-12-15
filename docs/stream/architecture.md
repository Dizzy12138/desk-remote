# 自研串流客户端架构（Desk Stream）

状态：已采纳（阶段 0 起执行）。本文件是串流客户端的架构决策记录，变更需在此追加修订记录。

## 1. 目标与约束

- **一个程序**：Windows、macOS、iOS、Android 四端只安装 Desk Remote 本身，不再需要 Moonlight（也不需要 Tailscale App）。
- **商用闭源**：客户端代码归本项目所有，可闭源分发并上架 App Store / Google Play。依赖只允许宽松许可。
- **对端**：被控端继续使用随安装包发布的 Sunshine（固定版本，当前 `v2026.914.233613`，提交 `63d35f70`）。Sunshine 作为独立程序并列分发，不与客户端链接。
- **性能目标**：已授权设备在热路径下点击到首帧 ≤ 3 s；1080p/1440p/2160p 稳定 60 FPS；端到端延迟以局域网直连为基准不劣于 Moonlight。
- **安全**：保持“仅直连”策略、租约撤销即断开、同意流程与令牌校验不变；协议解析代码视为不可信输入处理。

## 2. 总体结构

```
┌──────────────── 各平台壳层（平台语言，薄） ────────────────┐
│ macOS/iOS: Swift   VideoToolbox → AVSampleBufferDisplayLayer │
│                    （后续 Metal，用于 HDR / 自定义合成）        │
│ Windows:   C#      Media Foundation D3D11 解码 → D3D11 交换链   │
│ Android:   Kotlin  MediaCodec → Surface                          │
│ 音频输出、输入采集与映射、窗口/全屏、会话 UI                       │
└───────────────▲─────────────────────────────▲──────────────┘
                │ 稳定 C ABI（desk_stream.h，版本化）          │
┌───────────────┴─────────────────────────────┴──────────────┐
│ desk-stream-ffi      C ABI、句柄、回调、错误码、内存所有权     │
├─────────────────────────────────────────────────────────────┤
│ desk-stream-session  I/O 与时序：HTTPS 配对/启动、RTSP、       │
│                      UDP 视频/音频收包线程、控制通道、心跳、    │
│                      丢帧上报、IDR 请求、统计、生命周期          │
├─────────────────────────────────────────────────────────────┤
│ desk-stream-proto    纯协议（sans-I/O）：报文编解码、FEC、      │
│                      加解密、帧重组、输入编码。确定性、可模糊测试 │
└─────────────────────────────────────────────────────────────┘
  desk-stream-probe    命令行探测/联调工具（集成测试、诊断、性能基线）
```

仓库布局：

```
stream/
  Cargo.toml                 # workspace，统一版本、lints、profile
  deny.toml                  # cargo-deny：许可白名单、漏洞库、来源
  crates/desk-stream-proto/
  crates/desk-stream-session/
  crates/desk-stream-ffi/    # cdylib + staticlib，cbindgen 生成 include/desk_stream.h
  crates/desk-stream-probe/
  tests/sunshine/            # 无头 Sunshine（Linux）集成测试环境
docs/stream/
  architecture.md            # 本文件
  protocol/                  # 净室协议规格（实现方唯一依据）
```

## 3. 关键决策

### 3.1 语言与分层
- 核心用 **Rust**：内存安全（协议解析面向网络输入）、一份代码覆盖四端、无 GC 停顿。
- **proto 层不做 I/O**：输入字节、输出事件/字节，所有时钟由调用方注入。好处：单元测试与模糊测试（cargo-fuzz）覆盖全部解析路径；可在测试中用录制的抓包回放。
- **session 层不使用异步运行时**：热路径（视频收包）是专用线程上的阻塞 `recv`，提升线程优先级（macOS QoS userInteractive、Windows MMCSS、Android `THREAD_PRIORITY_URGENT_DISPLAY`），避免调度抖动；控制/RTSP/HTTP 在会话线程上带超时阻塞执行。这样 FFI 简单、二进制小、延迟可预期。
- 解码与渲染**留在平台层**：各平台硬件解码器 + 系统合成路径是延迟最低的方案；核心只交付完整的访问单元（Annex-B NAL）和元数据。

### 3.2 C ABI（desk_stream.h）
- 不透明句柄：`ds_identity`、`ds_session`。所有函数线程安全；返回 `ds_status` 错误码 + 可读错误消息（UTF-8，中文由平台层映射）。
- ABI 版本：`ds_abi_version()`；结构体首字段为 `size`，向后兼容扩展。
- 身份：`ds_identity_generate` / `ds_identity_from_pem`；证书与私钥以 PEM 字节交给平台层保存（Keychain / DPAPI / Android Keystore 包裹），核心不落盘。
- 配对：`ds_pair(identity, host, pin, …)` 完成 Sunshine PIN 配对，返回并由平台层持久化**服务端证书指纹**；之后所有 HTTPS 连接按指纹固定（Sunshine 为自签证书）。
- 会话：`ds_session_start(config, callbacks)`：分辨率、帧率、码率、编解码优先级、HDR、音频声道等；`ds_session_request_idr`、`ds_session_send_input(event)`、`ds_session_stats`、`ds_session_stop`。
- 回调（在核心线程上调用，平台层不得阻塞）：`on_video_au`（编解码、帧号、时间戳、是否 IDR、数据指针与长度，仅在回调期间有效）、`on_audio_pcm`（阶段 1，核心内用 libopus 解码）、`on_stage`（连接阶段，供分段计时 `DESK-TIMING`）、`on_stats`、`on_terminated`（原因码）。
- 帧缓冲由核心的对象池提供，零拷贝交付；平台层需要保留时自行复制。

### 3.3 依赖与许可
- 允许：MIT、Apache-2.0、BSD-2/3、ISC、Zlib、Unicode、MPL-2.0（仅不修改的依赖）。**禁止 GPL/LGPL/AGPL**。由 `cargo-deny` 在 CI 强制。
- TLS：rustls（客户端证书 + 证书指纹固定）。加密：RustCrypto（AES-GCM/AES-CBC/SHA-2）或 ring。X.509 生成：rcgen。
- FEC（Reed-Solomon）与可靠 UDP 控制通道：按规格自行实现或选用宽松许可实现，必须以规格为准做互通测试。
- 音频：libopus（BSD）。

### 3.4 净室流程（法律边界）
1. **规格组**可阅读 Sunshine 服务端源码（GPL）与实测抓包，产出 `docs/stream/protocol/`，只写事实（报文时序、字段布局、常量、算法的数学描述），不复制代码，并在 `provenance.md` 记录来源文件与函数名。
2. **实现组**只依据规格与实测编写代码，**不得阅读** Sunshine 或任何 Moonlight 源码（moonlight-common-c、moonlight-qt/android/ios）。规格不明处提问规格组或用集成测试实测，不得自行查阅上述源码。
3. 所有任务说明、规格修订和提问保留在仓库/工作记录中，备法律审查。
4. Moonlight 源码在本项目任何阶段都不作为参考。
5. **宽松许可的第三方库不受净室限制**（裁定 L-1、L-2，2026-12-15）：净室隔离针对 GPL 代码。Reed-Solomon 库 **nanors**（MIT）与 **ENet**（MIT）可以阅读、移植或直接使用，但必须取自它们**各自的上游仓库**（nanors：`sleepybishop/nanors`；ENet：`lsalzman/enet` 或 Sunshine 所用分支的独立仓库），不得经由 moonlight-common-c 目录获取，并在分发物中保留其 MIT 许可声明。
6. **黑盒观测允许**：对无头 Sunshine 的实际报文做抓包、解密（使用本客户端自己协商的密钥）与比对，属于观测行为，可用于解决规格中的 `UNRESOLVED`/`VERIFY` 项。结论写入 `docs/stream/protocol/resolutions.md` 并注明“实测”。

### 3.5 兼容性
- Sunshine 版本由本项目固定并随安装包发布，客户端与服务端同时受控。升级 Sunshine 时必须先通过 `stream` CI 中的互通集成测试（无头 Sunshine）与实机 60 FPS 测试。
- 客户端只声明并实现规格中列出的能力集；新增能力需先更新规格。

### 3.6 与 Desk Remote 的集成
- 协调服务、租约、直连确认、同意流程保持不变。配对仍由协调服务把 PIN 转交被控端、被控端调用 Sunshine 本地接口批准；客户端改为用 `ds_pair` 完成配对，替代 `Moonlight pair`。
- 各端以特性开关接入（初期 `DESK_NATIVE_PLAYER=1`），与 Moonlight 路径并存，直到实机验收通过后移除 Moonlight 与其安装内容。
- `DESK-TIMING` 分段计时、60 FPS 持续测试直接读取核心的阶段与统计回调，不再解析播放器日志。

### 3.7 构建与分发
- macOS/iOS：每架构 `staticlib`，打包为 XCFramework（macOS universal、iOS device、iOS simulator），SwiftPM 以本地 `binaryTarget` 引用。
- Windows：`desk_stream.dll`（x64），随 EXE/MSI 安装并纳入安装清单校验。
- Android：`cargo-ndk` 生成 arm64-v8a / armeabi-v7a / x86_64 的 `.so`，Kotlin 侧 JNI 薄封装。
- CI：`stream.yml` 运行 fmt/clippy/test/deny、无头 Sunshine 互通测试，并为各平台交叉编译产物。

## 4. 阶段与验收

| 阶段 | 范围 | 验收 |
|---|---|---|
| 0 | proto + session：配对、启动、RTSP、控制、视频收包、FEC、重组；probe CLI；Mac 壳层显示首帧 | CI 中对无头 Sunshine 拉流成功并校验码流；Mac 控制 Windows 实机出画 |
| 1 | 音频、输入、IDR/丢帧上报、自适应码率、统计；Mac 与 Windows 完整播放器，安装包移除 Moonlight | 分段计时与 60 FPS 持续测试双向通过 |
| 2 | Android、iOS 播放器与触控；iOS 内置组网 | 真机验收 |
| 3 | 4K60 调优、弱网、HDR、长稳、模糊测试、净室记录整理 | 发布验收 |

## 修订记录

- 2026-12-15：初版。
- 2026-12-15：裁定 L-1、L-2（MIT 库取自上游可用），允许黑盒观测解决规格未决项。
