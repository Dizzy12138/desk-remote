# DeskRTC · macOS 2.0 实验链路

此目录可单独测试媒体链路。集成版已接通 Desk 账号、租约、设备授权和按次允许的键鼠通道，见 [Mac 2.0 内测说明](../docs/mac-rtc2-preview.md)。以下命令仅用于独立实验，不用于公开部署。

## 构建与复验

在 macOS 14.4 以上使用 Xcode。先进入 rtc-mac，再执行下列命令。

```sh
./fetch.sh
swift test
python3 -m unittest test_lab
swift build -c release
.build/release/DeskRTC loop 15
./loopback.sh 20 6
./loopback.sh 1 90
./bundle.sh
```

fetch.sh 校验 [WebRTC M159](https://github.com/stasel/WebRTC/releases/tag/159.0.0) 的固定 SHA-256。已有 Vendor 时无需重新下载。bundle.sh 仅生成本机架构的内部实验包，包含上游 LICENSE。分发前仍需完成第三方声明审核、签名和公证。

loop 为单进程合成图。loopback.sh 每次重新启动两个进程，采集发送方自己的滚动窗口。每次都要重新协商 SDP、ICE、DTLS 和解码，包含新进程启动成本。不要在跑分期间操作、遮挡或最小化窗口。重复进程启动测试无法代表已登录客户端的热重连。

## 隔离跨网测试

在两端预先安全分发同一份随机 32 字节临时文件，权限 0600。发送方与接收方各执行下方一行。连接前建立仅限回环的 SSH 转发，把连接端的 127.0.0.1:29877 转到监听端的同一端口。反方向测试交换 window 和 view，保持监听端不变。解包目录内请追加 --binary ./DeskRTC。

```sh
python3 pair.py window --listen --seconds 90 --key ./session-key > send.log 2>&1
python3 pair.py view --seconds 90 --key ./session-key > view.log 2>&1
python3 compare.py view.log
```

window 使用 ScreenCaptureKit 限定本程序的滚动测试窗口。只有双方明确同意显示整个主屏时才使用 host，需系统录屏许可。test-host 只发送合成图。pattern 可独立显示相同滚动内容供旧版桌面采集。结束时关闭测试程序、临时转发并删除会话密钥。

脚本在已建立的回环 TCP 连接上做双向随机挑战，信令逐条校验 HMAC 和序号。它依赖受信任的加密隧道提供信令保密性。不要将该端口暴露在公网。WebRTC 使用 DTLS-SRTP，跨进程配置 Google 和 Cloudflare 公共 STUN，会向其暴露出口地址。没有 TURN 或数据中继。只发送和接收 UDP host、srflx、prflx 候选，核对选中的候选对。底层物理出网路径仍要另外核对，ICE 无法证明操作系统没走透明代理。

## 验收口径

- signal_to_present_observed_ms 在监听端从接受连接计时，在主动连接端从请求连接计时，均到收到 Metal 首次成功呈现回调为止，包含挑战、进程启动和媒体协商。主动端还计入等待监听端启动、转发重试的时间。未计入打开隧道、账号鉴权、租约或手工确认。first_present_ms 从 Swift 入口计起。
- compare.py 跳过包含首帧的不完整时间窗，使用实际呈现帧数和经过时间。统计每秒至少 55 帧的比例、最长呈现间隔和首帧 P95。verified=true 仅表示观测到直连候选，接收端还要求呈现过画面。需同时检查双方进程退出状态、编码分辨率与帧率。
- 目标为每方向至少 20 次，P95 不超过 3 秒，长测平均至少 59 FPS，99% 完整秒达到 55 FPS，最长间隔不超过 200 ms。旧版只有首包和结束时均值时不能算作同口径优胜。
- 编码采用 H.264 约束基线 Level 5.2，最高 3840×2160，最高 60 fps。实际编解码实现由统计日志确认。GCC 调整实际发送速率，应用每秒参考接收端丢包及 RTT 改变编码上限，自动模式可降分辨率，手动模式优先保留分辨率。日志 ceiling 是上限，实际码率用 bytesSent 差值计算。
