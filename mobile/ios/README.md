# Desk Remote 移动控制端（iOS / iPadOS）

SwiftUI 原生控制端，iOS 17 起。它负责登录、设备列表、发起和结束会话、会话控制和直连文件传输（本版本不经服务器中转，也不提供剪贴板同步）。画面串流使用 App Store 上的官方 **Moonlight**，私网接入使用官方 **Tailscale** App（填入 Desk Remote 的 Headscale 登录服务器）。

> **未验证**：本目录在没有 Xcode 和 Swift 工具链的环境中编写，**从未编译或在真机上运行过**。第一次构建时可能需要修正编译错误。

## 构建

```bash
brew install xcodegen          # 需要 XcodeGen 2.38 或更高版本
cd mobile/ios
xcodegen generate              # 根据 project.yml 生成 DeskRemoteMobile.xcodeproj 和 Info.plist
open DeskRemoteMobile.xcodeproj
```

在 Xcode 中选择 `DeskRemoteMobile` target，在 Signing & Capabilities 中设置开发团队（Bundle ID 默认为 `com.deskremote.mobile`），然后在真机上运行。工程通过本地 Swift Package（仓库根目录的 `Package.swift`）引用 `DeskCore` 库，API 客户端与 macOS 版共用。

## Info.plist 关键项（由 project.yml 生成）

| 键 | 值 | 用途 |
| --- | --- | --- |
| `LSApplicationQueriesSchemes` | `moonlight`、`tailscale` | 用 `canOpenURL` 检测是否已安装 Moonlight / Tailscale；未安装时打开 App Store 页面 |
| `UILaunchScreen` | 空字典 | 默认启动屏 |
| `CFBundleDevelopmentRegion` | `zh-Hans` | 界面为中文 |

说明：Moonlight 和 Tailscale 的 iOS 版不一定注册了 `moonlight://`、`tailscale://` URL scheme。检测不到时，界面会改为显示手动操作说明。

## 使用流程

1. **登录**：使用手机号或邮箱和密码登录（`POST /v1/auth/direct/login`，并带上 `controllerName`）。服务端为这台设备创建个人控制端，返回的 controller key 和服务地址保存在钥匙串中。支持两步验证码和组织标识。
2. **设备**：`GET /v1/devices` 列出授权给你的设备。也可以输入设备码和连接密码，通过 `POST /v1/direct-session` 连接。
3. **等待确认**：如果对方需要确认，应用会通过 `GET /v1/controller/events`（SSE）等待；SSE 中断时改为每 2 秒轮询 `GET /v1/sessions/:id`。
4. **① 加入私网**：调用 `GET/POST /v1/network/controller`，显示登录服务器和一次性入网密钥，两者都有复制按钮。在 Tailscale 中选择“使用自定义协调服务器”，然后用 Auth Key 登录。
5. **② 添加电脑**：复制被控电脑的私网 IP，在 Moonlight 中点“+”添加。
6. **③ 配对**：Moonlight 会显示 4 位 PIN。把 PIN 填入本应用，应用调用 `PUT /v1/sessions/:id/pairing-pin`，被控端自动接受配对。之后点“配对完成”（`POST /v1/sessions/:id/pairing-complete`）。
7. **④ 开始远控**：打开 Moonlight，选择 Desktop。在应用中确认 Tailscale 显示为直连（本版本不支持中继，直连失败会结束会话并提示排查网络），应用会上报 `POST /v1/sessions/:id/stream`，并显示推荐的分辨率、帧率和码率，供你在 Moonlight 设置中选用。
8. **会话中**：
   - 应用每 15 秒续期一次（`PATCH /v1/sessions/:id`），同时刷新状态。
   - 会话控制（隐私屏、屏蔽对方键鼠、锁屏）仅在服务端 `capabilities` 开放时显示；当前版本未开放。
   - 从“文件”App 选取文件，经设备直连发送，完成后校验 SHA-256；直连不可用时提示排查网络，不经服务器中转。
   - 结束会话：`DELETE /v1/sessions/:id`。

## 已知限制

- **后台续期**：iOS 会在应用进入后台后很快挂起它。为此，应用进入后台时会请求服务端把会话保持 10 分钟（`PATCH /v1/sessions/:id`，请求体 `holdSeconds: 600`），回到前台后恢复每 15 秒续期一次。在后台连续超过 10 分钟，会话会结束；被控端随时可以手动断开。
- 无法在 iOS 上运行 `tailscale ping`，因此路径由用户根据 Tailscale App 的显示手动上报，没有自动切换。
- 应用不内置串流，也不能自动启动 Moonlight 的指定主机。
