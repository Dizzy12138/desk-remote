# 与 ToDesk / UU 远程的能力对比与剩余工作

更新日期：2026-12-09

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

## 4. 与竞品仍有差距的功能（后续路线）

- **控制端平台**：
  - 目前控制端为 Windows 和 macOS，主机端为 Windows 和 macOS。
  - 缺少 iOS/Android 原生控制端（现有移动端为浏览器与审批流程）和 Linux 主机端。
- **码率自适应**：
  - 目前按会话开始时的路径选档，会话中途切换路径（直连变为中转）不会自动重协商。
  - 计划：由客户端定期探测，必要时用更低档位重连 Moonlight。
- **隐私屏、黑屏、远程锁屏、多显示器同屏查看**：部分依赖 Sunshine 能力，需要额外开发。
- **文件传输与剪贴板**：已有基础能力；大文件断点续传和拖拽传输待完善。
- **合规**：国内上线需要 ICP 备案和等保测评（见 `compliance-cn-icp-mlps.md`）。

## 5. 未修改的项（有意保留）

- Windows 上 Sunshine 的 `origin_web_ui_allowed=wan` 保持不变：47990 端口既不在网格 ACL 中开放，也不在防火墙规则中开放，且配置文件已受 ACL 保护。
- 控制端直连会话的失败计数存在轻微竞态，但密码有 72 位熵，风险可接受。
- "账号不存在"与"密码错误"分开提示：保留为产品选择（见 #16）。
