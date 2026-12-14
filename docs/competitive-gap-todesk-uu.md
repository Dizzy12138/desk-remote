# 与 ToDesk / UU 远程的能力对比与剩余工作

> 以下为 2026-12-09 的历史对比。1.0.1 已取消所有业务数据中继和服务器剪贴板，并暂时停用隐私屏、键鼠屏蔽、远程锁屏。当前实现与验收情况见[直连部署说明](direct-only-1.0.1.md)。

## 1. 架构结论

| 能力 | ToDesk / UU 远程 | Desk Remote（当前） |
| --- | --- | --- |
| 连接方式 | 优先 P2P 打洞，失败走自建中转 | Headscale/Tailscale WireGuard 网格：优先直连（UDP 打洞），失败走自建 DERP 中转 |
| 编码 | 硬件 H.264/H.265，部分支持 AV1 | Sunshine 硬件编码（NVENC/QSV/AMF/VideoToolbox），H.264/HEVC/AV1 |
| 4K60 | 会员档位提供 | 直连时协商 2160p60（HEVC 约 50 Mbps，AV1 约 40 Mbps，H.264 约 80 Mbps） |
| 中转画质 | 限速档位 | 中转默认上限 1080p60、12 Mbps，可配置（`DESK_RELAY_MAX_TIER`、`DESK_RELAY_MAX_KBPS`） |
| 自动降档 | 有 | 服务端下发降档阶梯（2160p60、1440p60、1080p60、1080p30），客户端按实测路径选档 |
| 无人值守 | 有 | Windows 服务模式（机器级身份，DPAPI LocalMachine 加密，ACL 保护）；macOS LaunchDaemon |
| 设备码加临时密码 | 有 | 有（72 位熵；尝试次数加锁定） |
| 账号与组织 | 有 | 有：邮箱、短信、TOTP、OIDC SSO、组织角色、审批、计费 |

结论：现有的 Sunshine/Moonlight 加 WireGuard 网格架构与竞品的"直连优先，中转兜底"模型一致，所以没有推倒重写，只做了两件事：

- 增加流配置协商层（`server/src/services/stream.mjs`）。
- 让客户端感知传输路径：直连还是 DERP 中转。

## 2. 已完成（本轮）

- **服务端安全**：
  - 验证码防爆破，失败计数在独立事务中提交，第 5 次失败即作废。
  - 短信地区白名单，发送频率配额。
  - 注册时强制校验验证码。
  - TOTP 防重放。
  - OIDC SSRF 防护（DNS 固定、IPv6 私网判定）。
  - SSO 不自动关联管理员账号。
  - 审批码防爆破。
  - 会话并发上限在事务内加锁。
  - 策略摘要持久化。
  - 计费事件防乱序。
- **macOS**：
  - Agent 推送循环不再卡死。
  - 深链接入网需要用户确认。
  - 本地密钥文件权限设为 0600，CLI 默认不明文输出密钥。
- **Windows**：
  - 机器状态目录 ACL 加固。
  - 提权安装机器身份。
  - 更新包要求同一发布者签名（Authenticode）。
  - IPC 管道按用户和会话隔离。
  - 安装票据用后即删。
  - 主机启停不再阻塞 UI 线程。
- **运维**：
  - 自建 derper 镜像。
  - Pod 安全基线，NetworkPolicy。
  - Redis 鉴权。
  - Headscale `/api` 不对外暴露。
  - 加密备份。
  - 监控组件。
  - 镜像发布流水线。
- **4K60 协商**：
  - 主机上报编码器。
  - 服务端按显示器分辨率、编码器和路径给出档位与码率。
  - Windows 和 macOS 控制端按 `tailscale ping` 判断路径后启动 Moonlight。

## 3. 必须在真实环境验证或补齐的事项

1. **代码签名**：
   - Windows 需要 EV 或 OV 证书为 MSI 和 exe 签名。未签名时，自动更新会因签名校验失败而拒绝安装，这是设计行为。
   - macOS 需要 Developer ID 签名并完成公证（notarization）。
2. **Swift 代码未编译**：本轮 macOS 改动（DeskCore、DeskAgent、DeskController 和测试）是在无 Swift 工具链的环境中编写的。合并前需在 macOS 上运行 `swift build && swift test`。
3. **4K60 实测**：在 NVIDIA、Intel、AMD 和 Apple Silicon 主机上分别测量端到端延迟、丢帧率和码率；校准 `stream.mjs` 中的码率表。
4. **NAT 穿透率**：在对称 NAT 和运营商级 NAT（CGNAT）环境下统计直连成功率，据此确定 DERP 节点数量与带宽规划（中转 1080p60 每会话约 12 Mbps）。
5. **k3s 部署**：
   - 在预发布环境执行完整部署。
   - 升级时 Headscale 数据目录需要一次性改为 UID 65532 所有（见部署文档）。
   - STUN 走 NodePort 3478。
6. **升级兼容**：旧版本在 `ProgramData\DeskRemote` 中留下的用户可写文件会被清理，已开启无人值守的设备需要重新开启一次。
7. **数据库迁移**：`007_hardening.sql` 和 `008_stream_profiles.sql` 需在生产库执行，并先做备份。

## 4. 第二轮：补齐与竞品的功能差距（不含 Linux）

| 差距 | 状态 | 实现 |
| --- | --- | --- |
| 移动控制端 | 已实现，待真机编译 | iOS（SwiftUI，`mobile/ios`，复用 DeskCore）和 Android（Kotlin + Compose，`mobile/android`）原生控制端：登录、设备列表、设备码连接、组网引导、Moonlight PIN 配对、会话控制、剪贴板、文件断点续传 |
| 会话中码率自适应 | 已实现 | Windows 和 macOS 每 15 秒探测一次路径，连续两次一致才确认切换；上报 `POST /v1/sessions/:id/stream` 后按推荐档位重启 Moonlight（两次重启至少间隔 45 秒，不超过用户手选的画质）。移动端显示推荐参数，由用户在 Moonlight 中手动设置 |
| 隐私屏（被控端黑屏） | 已实现，待真机验证 | Windows：每块屏幕一个置顶黑色窗口，设置 `WDA_EXCLUDEFROMCAPTURE` 使其不进入采集画面。macOS：`sharingType = .none` 的屏保层窗口 |
| 屏蔽对方本地键鼠 | 已实现，待真机验证 | Windows：低级键鼠钩子，只丢弃非注入事件，并保留 Ctrl+Alt+Del 锁屏作为逃生口。macOS：CGEventTap，需要辅助功能权限，没有权限时不阻断 |
| 远程锁屏、断开后锁屏 | 已实现 | Windows：`LockWorkStation`。macOS：`SACLockScreenImmediate`，失败时退回 `pmset` |
| 大文件断点续传、拖拽传输 | 已实现 | 8 MiB 分片，服务端单写者加偏移校验，完成后校验 SHA-256；下载支持 Range；组织上限最高 100 GB；Windows 和 macOS 支持拖拽 |
| 组织策略 | 已实现 | 管理端新增"允许隐私屏"和"允许远程锁屏"两项开关，相关操作均写入审计 |

### 第二轮仍需注意的事项

- **未编译的代码**：
  - 所有 Swift 代码（macOS 改动和 iOS App）。
  - Android 的 `:app` 模块：当前环境无法下载 Android SDK。Android 的 `:core` 模块有 46 个测试，全部通过。
- **需要真机验证的系统机制**：
  - 防采集窗口在 Sunshine 的 DXGI 采集或 macOS ScreenCaptureKit 下是否确实被排除；
  - 注入输入与物理输入的区分是否可靠；
  - 锁屏 API 是否生效。
- **移动端串流限制**：移动端通过官方 Moonlight 和 Tailscale App 串流，画质参数需要手动设置。若要做到 ToDesk 式的一体化体验，需要把 moonlight-common-c 嵌入自研 App（GPLv3 许可，需评估）。
- **移动端后台保持**：移动端进入后台后，服务端最多保持会话 10 分钟（`holdSeconds`）。Android 改用前台服务可以去掉这个上限。
- **移动端一个账号同时只能在一处登录**：iOS 通过登录接口直接获取个人控制端密钥，Android 通过 `/v1/me/mobile-controller` 获取。后者每次登录都会轮换密钥，因此在第二台设备上登录会使第一台失效。
- **多显示器同屏查看**：Sunshine 一个实例同时只能串流一块屏幕，目前支持会话中切换显示器。要同时查看多块屏幕，需要多个 Sunshine 实例分别监听不同端口，留作后续开发。
- **无人值守模式依赖托盘程序**：隐私屏和锁屏由用户会话中的托盘程序执行。没有用户登录时，这两项控制不生效（锁屏界面本身已经不显示桌面）。

## 5. 未修改的项（有意保留）

- Windows 上 Sunshine 的 `origin_web_ui_allowed=wan` 保持不变：47990 端口既不在网格 ACL 中开放，也不在防火墙规则中开放，且配置文件已受 ACL 保护。
- 控制端直连会话的失败计数存在轻微竞态，但密码有 72 位熵，风险可接受。
- "账号不存在"与"密码错误"分开提示：保留为产品选择（见 #16）。
