# Desk Remote 2.0 Mac 内测版

这版在同一个 Desk Remote 客户端里收发视频。测试包会覆盖 /Applications/Desk Remote.app。安装时会移除 1.x 的独立组网服务，并更新已登记的后台代理。卸载入口在「帮助与诊断」。尚未签名公证，请勿公开分发。

## 使用

1. 两台 Mac 都安装本次内测包。使用同一个支持 2.0 的协调服务，在客户端登录时勾选「同时将这台 Mac 绑定到我的设备列表」。服务地址可由打包者预置。测试构建为防止误用线上服务，默认指向本机回环，不能直接用于两台异地 Mac。
2. 在要共享屏幕的 Mac 开启接收，点「设置屏幕录制权限」，在系统设置中打开「Desk Remote」。macOS 15 随后会再问一次能否直接访问屏幕，选「允许」。未授权时设备显示「被控端缺少录屏权限」，对方无法连接。macOS 会定期重新询问，无人值守的 Mac 需留意。默认共享主屏幕。组织要求审批时，请在该 Mac 上确认连接。
3. 另一端从已授权设备列表连接，或输入九位设备码和连接密码。同组织支持长期密码，跨组织协助依然要求限时协助密码和对方确认。
4. 默认仅观看。如果需要控制，由被控方在菜单栏「正在共享屏幕」里选择「允许本次键鼠控制」，按系统提示授权辅助功能。授权后查看端标题会显示「可控制」。点击「停止键鼠控制」即可退回观看。关闭播放窗口或点「立即断开」结束会话。

5. 播放窗口右上角可随时选择自动、720p、1080p、4K，标题显示实际收到的高度和 Metal 呈现帧率。自动模式在持续低带宽时切到 720p，带宽恢复后回到 1080p。手动模式优先保持分辨率，高负载时会降低帧率。手动选择 4K 设置编码目标，低分辨率屏幕不会因此增加真实细节。
6. 共享方点菜单栏的共享状态，可切换显示器和开启系统声音。切屏会撤销键鼠控制。系统声音默认关闭，不采集麦克风。音频采用独立的无重传数据通道，48 kHz 双声道 PCM 约占 1.54 Mbps，弱网时可能断音。
7. 组织允许传文件时，观看端从播放窗口、共享端从菜单栏选择「发送文件」。接收方选择新文件名后才开始传输，完成后验证 SHA-256。取消或失败时清理临时文件，不覆盖同名文件。文件操作会撤销共享端的远程键鼠授权。一次传一个文件，尚无断点续传。
8. 常用 Command 组合键跟随远程窗口。退出、关闭、隐藏、切换应用和 Spotlight 快捷键留在本机。失焦时释放远端按键。

## 用浏览器连接

- 手机、平板、Windows 或任意电脑打开 `https://服务地址/mobile`，登录后点「连接」，或输入设备码和密码。无需安装软件或 Moonlight。Mac 端设备码下方的「复制网页远控链接」会带上设备码，不含密码。
- 触屏：轻点单击，长按右键，双指滚动，双击后按住拖动。Windows、Linux、Android 键盘的 Ctrl 对应 Mac 的 ⌘。
- 首次控制需在被控 Mac 上确认。勾选「以后自动允许这个控制端」后，无人值守时也能操作，可在共享菜单撤销。仅适用于本组织已授权设备或长期密码，一次性协助和跨组织连接每次都要确认。
- 网页端暂不支持传文件和直接输入中文（可用远程 Mac 的输入法）。
- 协调服务用 `DESK_STUN_URLS` 下发自建 STUN。国内网络可能连不上内置的公共 STUN，建议配置。
- 验证：在 server 目录运行 `node test/viewer.browser.mjs`，需要 Playwright。它用网页模拟 Mac 主机，不能代替真机上的 H.264 和 Safari 测试。

## 构建与隔离测试

- 运行 scripts/package-rtc-mac.sh 生成 Apple 芯片和 Intel 通用的临时签名测试包。首次构建会校验 WebRTC M159 下载摘要。DESK_DEFAULT_SERVER 可预置隔离服务地址。使用脚本输出的独立目录，保留原版构建路径。内层 application.pkg 是构建中间件，仅使用外层 Desk-Remote-2.0.0-Mac-Preview.pkg。安装器有升级及登录指引，安装前退出旧客户端。
- 运行 scripts/verify-rtc-mac.sh 后接外层 pkg 路径，可以离线检查安装器、签名完整性、双架构、权限文案和旧组件残留。
- 签名候选包需设置 DESK_BUILD_MODE=release、DESK_CODESIGN_IDENTITY、DESK_INSTALLER_IDENTITY 和正式 HTTPS 服务地址 DESK_DEFAULT_SERVER。脚本校验双架构、签名并生成 Candidate 包，不自动上传 Apple。发布前还要完成公证、装订与 Gatekeeper 验证。
- 只在隔离服务应用 013_rtc.sql，保持 HTTPS 认证。测试版不修改系统 VPN、网卡和防火墙。正常连接无需 Python、SSH、独立 Moonlight、Sunshine 或用户填写信令参数。
- 服务端通过 /v1/public/status 声明 rtc、leaseScopedAccess、directOnly，并明确禁止 relayAllowed。控制端申请会话时发送 X-Desk-Transport: rtc2，被控端心跳上报 rtc。双方必须匹配，不自动降级。
- 信令是与活动租约绑定的两组短消息。每个方向最多 65 条，限一次 SDP 和 UDP 候选。主机与控制器分别使用原凭据，偏移量用于去重。数据库删除租约时一起删除消息；数据库备份或 WAL 可能保留元数据。音视频不进入协调服务。信令信任协调服务，尚未增加独立端点指纹核验。
- 采集和解码在 DeskRTC 子进程，账号和设备凭据留在父进程。父进程通过管道交换 SDP、ICE、状态。关闭、吊销、租约超时会终止媒体。WebRTC 使用 STUN、DTLS-SRTP 和SCTP 数据通道。只接受 UDP host、srflx、prflx。公共 STUN 会看到网络出口地址。
- 在隔离环境配置 DESK_TEST_DATABASE_URL、DESK_TEST_REDIS_URL 后从 server 运行 node --test test/rtc.test.mjs。设置 DESK_RTC_TEST_HELPER 为测试包内 Contents/MacOS/DeskRTC 的绝对路径，运行 node --test test/rtc-mac.integration.mjs。后者使用独立测试库，生成临时设备和密码，接收方只采集本程序的滚动窗口，不发送真实键鼠操作。
- 运行 swift test 和 swift test -Xswiftc -DDESK_RTC2 验证兼容性。rtc-mac 目录中的 loopback.sh 与 pair.py 仅用于独立媒体实验。

## 双向测试

同一台 Mac 上运行 rtc-mac/loopback.sh 1 65 默认仅采集测试窗口。可通过 DESK_RTC_TEST_HELPER 指定解包后的 DeskRTC，DESK_QUALITY 取 2 或 3 分别测试 1080p 或 4K。回环测试使用 29878 端口，避免与 SSH 隔离转发冲突。

两台 Mac 分别从 rtc-mac 目录运行 python3 duplex.py air 或 python3 duplex.py pro，均需附加 --binary 指向同一版本 DeskRTC 和 --key 指向同一份用户私有的 32 字节临时随机文件。Air 监听回环端口 29877，Pro 通过事先建立的 SSH 隧道连接该端口。默认每个方向先连接 12 秒再立即重连 900 秒，只共享测试窗口。加 --desktop 时两端均需本地确认，键鼠仍需共享方手动允许。结束后关闭专用隧道并移除测试密钥。该脚本测试媒体进程，不能代替登录、设备码、会话审批和安装升级验收。

## 未验收

- 最高目标为 3840×2160、60 FPS。静止桌面每秒重发约 4 帧。暂不支持多屏同时观看、完整系统快捷键、输入法同步。系统声音、键鼠、切屏和文件选择仍需实机验证。
- 安装升级、录屏和辅助功能授权、跨网双向操作、立即重连、弱网动态码率、长时间稳定性需要两台真实 Mac 验收。单机双进程与模拟审批时延不能当作跨网成绩。
