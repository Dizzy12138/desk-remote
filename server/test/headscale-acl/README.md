# Headscale 授权与撤销回归

在 Apple Silicon Mac 的项目根目录运行。需已安装 server 依赖、Node.js、PostgreSQL 的 initdb 与 pg_ctl、Python 3，以及本地缓存 `local/headscale/headscale_0.29.8_darwin_arm64`、`local/go-toolchain/go` 和 `local/go-toolchain/modcache`（含 tailscale.com v1.106.4）。各模式应串行运行。

```sh
bash server/test/headscale-acl/run.sh
bash server/test/headscale-acl/run.sh --streams
# 诊断对照组，故意保留旧连接，可能触发失败断言
bash server/test/headscale-acl/run.sh --streams-acl-only
```

脚本为每次运行新建私有临时目录、PostgreSQL Unix 套接字、Headscale 数据库、测试组织和临时身份。Headscale 仅用回环地址的 19632 和 19633 端口。Go 从缓存离线构建。流量测试在临时副本上应用桌面端的直连限制并将节点发现限制在回环，不需要 VPN 驱动或已安装的客户端。

默认模式检查两个节点收到的网络映射和包过滤规则。流量模式用两个真实 tsnet 用户态节点发送单字节测试标记，经过 WireGuard 直连，接收端对 TCP 47989 和 UDP 47998 分别回送至少 8 个标记。覆盖主动结束、被控端断开、请求中继被拒、租约过期、连接密码轮换和管理员撤权，含设备码连接及审批流程。

## 如何判断结果

1. `during policy propagation` 单独计数撤权请求返回后至两端移除对端之间收到的标记。过期场景通过推进服务端测试时钟触发，包含等待测试清扫器的时间（间隔 200 ms）。
2. 两端均移除对端后，继续尝试旧 TCP/UDP 发送和新 TCP/UDP 连接，观察 900 ms。以接收端读取的标记为准。写入本端缓冲区成功不表示送达。
3. 后续租约重复使用相同节点。测试结束时 `late deliveries after reauthorization (TCP, UDP)` 统计上一步标记的迟到数，两列必须均为 0。保留旧连接时，TCP 重传的时机可能因机器负载而变化。

## 本地对照记录

| 主机行为 | 双方移除节点后 900 ms 内收到 | 后续重新授权收到的旧 TCP / UDP 标记 | 结果 |
| --- | --- | --- | --- |
| 仅依赖 ACL，保留旧连接 | 0 | 3 / 0 | 延迟送达断言失败，两次复现 |
| 通过实际主机 SSE 接收撤权通知后关闭已接受的连接及监听 | 0 | 0 / 0 | 6 次关流确认，全部通过 |

后一组有一次模拟过期在策略传播期间收到 5 个 TCP 和 5 个 UDP 标记。测试验证的是撤权生效后的隔离，不保证撤权请求发出时立即断流，也不能撤回已送达对端的数据。接收端由测试程序模拟，未启动 Sunshine 或 Moonlight。桌面端实际进程退出、文件传输取消、跨设备重连仍需各自验证。
