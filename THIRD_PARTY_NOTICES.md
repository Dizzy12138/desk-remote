# 第三方开源组件清单与许可证声明（SBOM & Open-Source Notices）

本文档记录 Desk Remote 托管服务端与桌面客户端（macOS / Windows）使用的第三方组件。安装包通过 [package-notices.py](scripts/package-notices.py) 生成声明，附上 [GPLv3 原文](scripts/licenses/GPL-3.0.txt) 和 [Tailscale 许可原文](scripts/licenses/Tailscale.txt)。正式构建还会验证对应源码归档的下载地址、格式与校验值。归档内容与二进制是否匹配、构建依赖是否齐全及联系邮箱是否可用，仍须发布人员实际核对。配置见[分发检查](docs/direct-only-1.0.1.md)。

## 1. 客户端随包分发的独立组件

| 组件 | 版本 | 许可证 | 集成方式 | 修改状态 | 对应源码与版权合规要求 |
| --- | --- | --- | --- | --- | --- |
| **Tailscale** (`tailscaled` / `tailscale`) | `v1.106.4` | BSD-3-Clause | 独立后台守护进程 / Windows 系统服务 | **含构建与服务集成修改**（见 `scripts/build-desktop-network.sh`） | 保留 BSD-3-Clause 版权声明与免责声明，明确标注非上游原版且不代表 Tailscale Inc. 背书 |
| **Wintun** (`wintun.dll`) | `0.14.1` | WireGuard Prebuilt Driver Redistribution / GPL-2.0 | Windows 签名虚拟网卡驱动 | 未修改官方签名二进制 | 保留 WireGuard LLC 版权声明 |
| **Sunshine** | `v2026.914.233613` | GPL-3.0 | 独立可执行进程（CLI + 本机 HTTPS API 调用） | 未修改上游源码 | 随安装包附 GPL-3.0 声明与对应版本完整源码镜像下载链接（建议托管在企业自己控制的制品仓/对象存储，保留至少 3 年），且用户协议不得限制用户替换或逆向该独立组件；Windows 分发建议优先采用 MSI 安装目录分离独立文件形态（`Program Files\Desk Remote\Sunshine\sunshine.exe`） |
| **Moonlight Qt** | `v6.2.0` | GPL-3.0 | 独立可执行进程（CLI 参数启动） | 未修改上游源码 | 同上，提供对应版本 `v6.2.0` 完整源码镜像下载与 GPL-3.0 全文，不使用 Moonlight 名称或标志做产品品牌宣传 |

> **法务核查提示**：在正式商业对外分发客户端安装包前，请由公司法务或开源合规律师对独立进程聚合（特别是 Windows MSI 独立目录形态 vs 单文件自解压 EXE 形态）及用户服务协议中的开源例外条款做最终签字确认。

## 2. 服务端与基础设施依赖（SaaS 托管控制面）

托管协调服务端不包含任何 GPL 代码：

| 组件 / 软件包 | 用途 | 许可证 |
| --- | --- | --- |
| Node.js 22 Runtime | 服务端 JavaScript 运行时 | MIT |
| `fastify` / `@fastify/cookie` / `@fastify/rate-limit` / `@fastify/swagger` | HTTP 框架、Cookie、集群限流与 OpenAPI 生成 | MIT |
| `pg` | PostgreSQL 客户端驱动 | MIT |
| `ioredis` | Redis Pub/Sub 集群总线与限流存储客户端 | MIT |
| `qrcode` | TOTP 与一键登记 SVG 二维码生成 | MIT |
| PostgreSQL 17 | 关系型数据库 | PostgreSQL License |
| Redis 7 | 跨 Pod 实时消息扇出与共享限流缓存 | BSD-3-Clause |
| Headscale | 自建 WireGuard 控制平面 | BSD-3-Clause |
| .NET 10 Runtime / Windows Forms (`DeskWindows`) | Windows 客户端桌面界面与服务管理 | MIT |

## 3. 自研串流客户端（`stream/`，Rust）引用的第三方代码

自研串流核心（`desk-stream-*` crates）不包含任何 GPL 代码，也未参考 Sunshine / Moonlight 源码（洁净室实现，见 `docs/stream/protocol/provenance.md`、`docs/stream/protocol/resolutions.md`）。crates.io 依赖的许可证由 `stream/deny.toml` 约束（仅 MIT / Apache-2.0 / BSD / ISC / Zlib / Unicode），CI 中 `cargo deny check` 强制执行。以下两项需特别保留声明：

| 组件 | 版本 / 来源 | 许可证 | 集成方式 | 修改状态 | 合规要求 |
| --- | --- | --- | --- | --- | --- |
| **nanors**（Reed-Solomon FEC） | `github.com/sleepybishop/nanors` | MIT（Copyright (c) 2021 Joseph Calderon） | 算法移植为 Rust：`stream/crates/desk-stream-proto/src/fec.rs`（GF(2^8) 0x11D、Cauchy 矩阵构造） | 重新实现，非逐行复制 | 保留 MIT 版权与许可声明，原文见 `stream/licenses/nanors-MIT.txt` |
| **rusty_enet**（ENet 1.3.18 的 Rust 转译） | crates.io `rusty_enet 0.4.1`，`github.com/jabuwu/rusty_enet` | MIT（Copyright (c) 2002-2020 Lee Salzman） | 静态链接的 Rust 依赖，控制流 ENet 传输 | 未修改 | 保留 MIT 版权与许可声明，原文见 `stream/licenses/rusty_enet-ENet-MIT.txt` |
