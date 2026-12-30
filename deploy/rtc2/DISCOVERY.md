# Lab UDP 地址发现

此组件只用于独立测试环境，需单独启用。保留已有 TCP 44206 的 HTTPS 服务，新增公网 UDP 44206 到 host12 私网 10.0.6.12 UDP 28443 的映射。两个协议可以使用同一个端口号。不要改动生产入口或启动、重建协调栈。

在获得部署授权、确认映射完成后，将 discovery.yaml 与 discovery.mjs 放在 host12 同一目录。使用已存在的 Lab 镜像，单独运行以下命令。

```sh
docker compose -f discovery.yaml config -q
docker compose -f discovery.yaml up -d --pull never
```

从网关外部运行 `node deploy/rtc2/verify-discovery.mjs`。它只向 origin 指定的测试域名发送 Binding 请求，校验事务号与回复格式，不显示地址。成功只能证明这条 UDP 路径可用。需要在两端建立 WebRTC 会话，确认 ICE 选中 UDP 直连路径、首帧和实际呈现率。

该服务仅回应来自源地址的 IPv4 Binding 请求，支持无属性或 SOFTWARE 与末尾 FINGERPRINT，拒绝 TURN、目标地址和任意数据。每秒限制 128 次响应，同一 /24 每秒限制 24 次。容器无需数据库、协调服务密钥、证书或正式服务的网络。若要撤销，只在独立目录执行 `docker compose -f discovery.yaml down` 并撤回新增的 UDP 映射。

客户端保留原有两个公共 STUN 地址，Lab 额外并行尝试独立地址。没有 TURN 回退。若代理接管 UDP 或双方 NAT 无法打洞，地址发现成功也不保证互联。


未直连时，日志末尾另有：`varies=1` 表示路由器对不同目标使用不同出口端口（对称 NAT），`inside=1` 表示只查到内网地址，`stun_errors` 是未回应的发现请求数，`sent`、`seen`、`answered` 依次是发出的连接检查、收到的对方检查和收到的回应。`varies` 需要至少两台 STUN 有回应才可靠。单独判断网络可在 Mac 上运行 `python3 scripts/nat-check.py`，无需管理员权限，也不改设置。

macOS 上绑定物理网卡地址的 UDP 不会被代理的虚拟网卡路由带走，已在 macOS 15 和 26 上用网关式分段路由、替换默认路由（保留物理网卡的默认路由）两类方式核对。但代理的 DNS 可能把 STUN 域名解析成 198.18.x.x，此时该域名不可用，自建 STUN 建议同时下发数字地址。

## 下发给两端

在 `~/.config/desk-rtc2-lab/secrets.env` 加一行，再重新运行 `start.sh`。协调服务会把地址随会话发给两端，最多 4 个，逗号分隔。

```sh
LAB_STUN_URLS=stun:desk2-test.dizzyma.com:44206
```

## 验收

Lab 在用户的 Application Support/DeskRemoteRTC2Lab 下按角色写入 rtc-controller.log 和 rtc-host.log，各保留最近 40 条。对照 session 短标签，检查双方 peer_sdp、local_mapping、peer_mapping、ice 和 input_ready。input_ready 只代表数据通道可用。单独在空白文档验证键鼠输入和释放。first_ms 从媒体进程开始计时，完整点击到首帧以 connect-timing.log 为准，另列人工确认时间。仅当 sample_ms 大于零时按 presented × 1000 / sample_ms 计算呈现 FPS，保留卡顿和零帧窗口。

跨网验收应最小化 UU 视频窗口并保留控制通道，分别记录双向首连、挂断立即重连、持续运动画面和最大间隔。不得把单机合成、静态桌面或解码速度算作双向验收结果。
