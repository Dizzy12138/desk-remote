# Desk Remote 桌面串流组件复测

Windows 桌面模式默认写入 `controller = disabled`。此项仅控制 Sunshine 的虚拟游戏手柄，不影响鼠标和键盘。需要手柄的部署可将 `HKLM\SOFTWARE\Policies\DeskRemote\EnableGamepad` 设为 DWORD 1，在下一次启动采集进程时生效。手柄模式仍可能出现虚拟 HID 服务的探测延迟。每次撤销授权仍关闭采集进程。

## macOS 内测构建

以 Sunshine v2026.914.233613 对应的完整源码为基础，先在独立工作目录应用补丁，再编译。补丁记录编码器已接受的关键帧请求，按返回包 PTS 对照。它依赖无 B 帧的顺序输出。一个请求没有对应时间戳、输出越过目标、匹配包不是关键帧或队列溢出时仍有诊断。此处判断依据为 FFmpeg 关键帧标志，未解析视频 NAL 单元。

```sh
patch -d "$SUNSHINE_SOURCE" -p1 < scripts/sunshine/videotoolbox-idr.patch
python3 scripts/sunshine/test-idr.py "$SUNSHINE_SOURCE"
bash scripts/interop/video-codec.sh
```

测试包构建关闭托盘、文档和上游测试，保留官方包的资产和依赖目录。miniupnpc 和 Opus 静态链接。Darwin arm64 FFmpeg 需同时链接 libswresample.a 和 libdav1d.a。OpenSSL 和 ICU 运行路径应指向包内 Frameworks。对嵌套应用进行本地签名后复核程序摘要。源码归档没有 Git 标签，测试二进制内部版本会显示 0.0.0，外层应用保留上游版本标识。

| 输入 | SHA-256 |
|---|---|
| Sunshine 完整源归档 | ff0b6e9917ab5dda484511e7e3996d9061307e79ce5e33e265a27c27d93dc306 |
| miniupnpc_2_3_3 | 8cf2c833b3e76fc4893ff29c2a376e3394962449e5970e373c0a91421724d222 |
| Opus 1.5.2 | 65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1 |
| Darwin-arm64-ffmpeg.tar.gz | b0f936d78f0dc3b1436d1269d1d111a317d1998a7e037b86f86b4421d3b6d413 |

正式分发仍要求官方程序摘要。本地补丁版仅供 test 模式，发布前需要核对修改版完整对应源码、依赖和分发声明，设置版本号，重新签名、公证和验证。

## Windows 桌面启动实验

针对同一版 Sunshine 的 Windows 源码，`windows-desktop.patch` 只在关闭手柄输入时跳过手柄驱动自动选择。启用手柄时保持上游授权查询和选择流程。先对未修改的源码运行下列检查。

```sh
python3 scripts/sunshine/test-desktop.py "$SUNSHINE_SOURCE"
```

此测试对临时副本应用补丁，用模拟接口验证手柄授权分支、DXGI 初始化条件和编码器缓存失效条件。实际耗时需在 Windows 真机对照。默认安装包使用固定摘要的原版组件。内测替换时，构建和独立验包都要传入同一组路径与摘要，验包会从原版归档重建预期内容。

## Windows 被控端编码探测对照

交互用户下仅有一块 1920×1080 屏幕且使用主屏时，测试版默认仅探测 H.264。多屏、其他分辨率、无法确认屏幕和服务会话沿用原编码协商。读取 `HKLM\SOFTWARE\Policies\DeskRemote\FastStartH264` 时，DWORD 0 保留完整探测，DWORD 1 强制仅 H.264。设置于下次采集进程启动时生效。H.264 可能提高所需带宽，1080p60 对照应同时记录协商码率及实际丢帧。

复测时记录旧会话释放、采集就绪、新会话签发、首个视频包和渲染统计。首包不等同于首帧。断开后仍终止旧采集进程。若只看到 H.264 配置，仍需检查运行日志确实跳过了其他编码探测。

## 1080p60 播放对照

Windows 控制端读取 `HKLM\SOFTWARE\Policies\DeskRemote\FramePacing1080p60`。未配置或 DWORD 0 时同时关闭垂直同步和帧节奏控制。DWORD 1 同时开启两项，DWORD 2 仅开启垂直同步。Apple 芯片 Mac 首次协商为 1080p60 且使用内置 Metal 渲染时同时开启垂直同步和帧节奏控制。可在设置中关闭「1080p60 Metal 帧同步」（disableMetalPacing1080p60）。其余 Mac 1080p60、1440p60 和 4K60 播放沿用垂直同步偏好，不开启额外帧节奏控制。两端不修改用户原有的播放器偏好。对照时保持相同分辨率、码率、桌面运动和网络，分别记录接收帧率、渲染帧率、抖动丢帧、队列延迟和断开到首包的时间。

Windows 可在同一策略路径设置 DWORD `Renderer1080p60` 为 1，仅在 1080p60 播放进程中禁用 D3D11VA、启用 DXVA2 供对照。其他值保留播放器原设置。请在播放器日志中确认实际解码路径，分别比较相同负载下的渲染帧率和队列丢帧。该设置不影响配对和设备发现。

### Windows 原生测试构建

使用源码包 `Sunshine-v2026.914.233613-source.tar.gz`（SHA-256 `ff0b6e9917ab5dda484511e7e3996d9061307e79ce5e33e265a27c27d93dc306`），对应提交 `63d35f702ee9e362e43263742981836ec0710384`。FFmpeg 来自 LizardByte/build-deps 的 v2026.910.121303。构建无需独立安装 Sunshine、MSI 或托盘 UI。在 MSYS2 UCRT64 中准备依赖后执行以下命令。使用原生 Node 的 npm.cmd，避免 Rolldown 与 MSYS2 Node 不兼容。

```bash
pacman -S --needed git mingw-w64-ucrt-x86_64-{boost,cmake,cppwinrt,curl-winssl,gcc,miniupnpc,nlohmann-json,onevpl,openssl,opus,MinHook,ninja,pkgconf,python-jinja}
bash scripts/sunshine/build-windows.sh "$SUNSHINE_SOURCE" "$FFMPEG_ARCHIVE" "$NATIVE_NPM"
```

仅在开机满两分钟、活动控制台单屏且禁用手柄时，在首次真实探测之前初始化 DXGI 工厂。启动时仍完整探测。原有 IsCurrent 检查、无活动屏幕保护与 ALWAYS_REPROBE 分支不变。更换显卡或工厂创建失败仍会触发探测。测试包显式设置 DESK_TEST_SUNSHINE_EXE 和在构建机独立核对的 DESK_TEST_SUNSHINE_SHA256。正式模式不接受此替换。

苹果芯片 Mac 首次播放 1080p60 时，在本次播放的私有配置副本中设置 Moonlight 6.2 的 renderer=2（Metal）。结束时随临时目录清理。配对和列表操作继续使用共享身份。偏好 useAutomaticRenderer1080p60 为 true、其他分辨率与自动降档使用原配置。以视频流建立后的最终 renderer 日志为准，探测阶段也可能出现 Metal。

## 断开后立即重连

收到释放确认后 Mac 允许立即重新申请，Windows 等待 1 秒。两端释放失败保留 3 秒缓冲。只对明确拒绝、且标为 starting 或 stream 的 409 响应重试。前五次每次等待 1 秒，完整重试预算仍为 60 秒。每次连接重新授权并在播放器启动前复核直连。

Mac 主动断开已收到视频的会话并成功释放后，保留一次 15 秒的重连提示。仅当设备、地址、播放器和配对配置一致时尝试。直连探测失败会回到完整探测。命中时由 Moonlight stream 认证并解析 Desktop，省去额外的 serverinfo 请求和单独的 list 进程。提示已过期或配置变化时走完整配对流程。启动失败后再次连接走完整流程。

Windows 可在同一策略路径设置 DWORD Fullscreen1080p60 为 1，对照测试 1080p60 全屏呈现。默认仍为窗口模式，其他分辨率不变。

Windows 原生补丁把三处 PASSED 检查移到显示器重建前。仅 H.264 模式下，跳过 HEVC 和 AV1 各三次无效的显示器重建。已通过探测的编码格式仍测试相应的 YUV444 和 HDR 支持。
