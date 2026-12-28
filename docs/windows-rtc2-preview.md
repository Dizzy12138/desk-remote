# Desk Remote 2.0 Windows 内测版

Windows 2.0 与 [Mac 2.0](mac-rtc2-preview.md) 使用同一套 WebRTC 直连协议，不再包含 Sunshine、Moonlight 和虚拟网络。安装后只有三个文件：`Desk Remote.exe`、`DeskRTC.exe`（采集、编码与键鼠）和第三方许可说明。安装包未签名，请勿公开分发。

## 使用

1. 双击 EXE，确认一次管理员授权。企业部署用 MSI，传入 `SERVER` 和 `TICKET` 即可静默安装，并自动启用无人值守服务。
2. 被控：登录并绑定本机。组织要求审批时在本机确认。连接获批后控制端即可看到画面并操作键鼠。
3. 控制：从设备列表选择，或输入设备码和密码。画面在 Desk Remote 自己的窗口里打开，可切换清晰度、开启声音、发送文件和全屏。缺少 WebView2（Windows 10/11 通常自带）时，会改用浏览器打开网页版。
4. 手机、平板或任意电脑也可用 `https://服务地址/mobile` 控制 Windows，无需安装。

从 Mac 或网页控制 Windows 时，⌘ 对应 Ctrl，⌃ 对应 Win，⌥ 对应 Alt。

## 登录前与锁屏

未启用无人值守服务时，媒体进程以当前用户身份运行，看不到锁屏和 UAC 弹窗：画面会停住，最多等待 5 分钟，解锁后继续。启用服务后由系统账户采集，锁屏时画面不中断（CI 已验证）。登录界面和 UAC 走同一条路径，尚待真机确认。

要求按 Ctrl+Alt+Del 才能解锁的电脑（常见于域环境和 Windows Server），目前无法远程解锁：Windows 默认不接受软件发出的这组按键。

收到的文件：客户端运行时保存在「下载/DeskRemote」，服务运行时保存在 `C:\ProgramData\DeskRemote\Transfers`。同名文件不会被覆盖。

## 从 1.x 升级

直接运行 2.0 的 EXE 或 MSI（与原安装渠道相同）。设备登记和账号保留，旧的组网服务、串流组件和防火墙规则会被移除，只新增一条 `DeskRTC.exe` 的 UDP 入站规则。

1.x 与 2.0 不能互连，两端都要升级。Android 和 iOS 原生应用仍使用 1.x 串流，连接 2.0 设备请用网页版。

## 构建

`DeskRTC.exe` 可在任意装有 Rust 和 mingw-w64 的系统上构建：

```bash
bash scripts/build-rtc-win.sh
```

然后打包 EXE。在 Windows 上加 `DESK_BUILD_MSI=1` 可同时生成 MSI：

```bash
DESK_RTC2=1 DESK_BUILD_MODE=test DESK_DEFAULT_SERVER=https://服务地址 bash scripts/build-windows.sh
```

不设 `DESK_RTC2` 时仍构建 1.x。正式构建需要代码签名证书，见 `scripts/build-windows.sh` 开头的说明。

## 实现要点

- `DeskRTC.exe` 不接触任何凭据。客户端或服务通过管道与它交换 SDP 和 ICE，再以本次会话的授权转发到服务端信箱。断开、撤销、超时都会结束该进程，并释放按住的按键。
- 系统服务不能把句柄继承到用户会话，因此改用名称随机、仅 SYSTEM 可打开的命名管道。
- 控制窗口只加载程序内置的页面。该页面只能访问自己的资源和本次会话的信令接口，请求由客户端代为签名，页面拿不到登录凭据。

## 自动验证

- `rtc-win` 工作流：在真实 Windows 桌面上运行 `DeskRTC.exe`，由浏览器观看并操作。
- `clients` 工作流的 `windows-rtc`：安装 MSI，用真实服务端验证无人值守服务被控、客户端控制另一台设备、传文件和锁屏画面，然后卸载。脚本为 `scripts/interop/windows-rtc.mjs`。
- `clients` 工作流的 `windows-msi`：分别用 MSI 和 EXE 从 1.x 升级到 2.0。

## 未验收

- CI 机器没有显卡，硬件编码（NVIDIA、AMD、Intel）与 4K 帧率需要真机测试。
- 锁屏界面的键鼠操作、声音、UAC 弹窗、重启后登录前的连接、跨网直连、弱网和长时间稳定性需要真机测试。
- 首次打开控制窗口需要初始化 WebView2，在无显卡的 CI 机器上约 6 秒，真机耗时待测。
- 目前只共享主显示器。控制端不能接收被控端发来的文件，也不能直接输入中文（可用远程电脑的输入法）。
