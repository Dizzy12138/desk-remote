# Desk Remote 1.0 视觉规范

## Logo 与应用图标

标志由钴蓝圆角方底、相对的白色双窗角和一枚亮绿色连接点构成。双窗角呼应两台设备，连接点位于两者之间。应用标题和 Web 顶栏使用「Desk Remote」，图形与文字分开绘制，便于保留系统原生字形。亮绿用于品牌图形，设备可用状态使用独立的深绿色和文字。

| 资源 | 用途 |
| --- | --- |
| [Logo 原图](assets/desk-remote-logo.png) | 1254 × 1254 透明 PNG，用于派生资源 |
| [96 像素标志](assets/desk-remote-mark.png) | 客户端顶栏、Web 顶栏和浏览器标签图标 |
| [macOS 应用图标](assets/DeskRemote.icns) | Finder、Dock 和应用切换界面 |
| [Windows 应用图标](assets/DeskRemote.ico) | 应用程序、窗口和托盘 |

图形使用 ImageGen 生成。生成提示词如下。

> Use case: logo-brand. Create one original square app icon for Desk Remote, a professional self-hosted remote desktop utility. Make a single optically centered flat vector-style symbol: two broad white offset right-angle window corners that face each other, framing one vivid lime-green square node slightly right of center. Aim for a crisp recognizable silhouette at 16 pixels, exceptionally clean geometric alignment, thick strokes, and strong negative space. Put the symbol on one flat electric cobalt blue #2357DE rounded-square tile (roughly 21% corner radius) occupying 90% of the square canvas. Genuine transparent alpha outside the tile. Orthographic straight-on, no lighting, no shadows, no gradient, no texture, no border, and no mockup. Exactly one square icon, centered. No words, no letters, no screenshots, no imagery copied from existing remote desktop brands. Palette: cobalt #2357DE, pure white, acid lime #C8F56C.

## 界面样式

| 用途 | 色值 |
| --- | --- |
| 主操作、选中项、键盘焦点 | 钴蓝 `#2357DE` |
| 工作区、卡片、细分隔线 | `#F3F5FA`、`#FFFFFF`、`#DBE3F2` |
| 正文、辅助文字 | `#15213D`、`#516079` |
| Web 可接收状态 | `#176348` 文字，`#E4F4EC` 底色 |
| Web 需关注状态 | `#815416` 文字，`#FFF0D8` 底色 |

macOS 使用系统前景色和背景色适配系统外观。Windows 采用原生控件和系统字体，Web 按平台选择系统字体。设备状态始终有文字，设备码保持连续九位。在主操作附近显示进度和错误，降低在设备列表、系统设置和弹窗之间来回查找的成本。

## 客户端与管理台

| 位置 | 内容和操作 |
| --- | --- |
| 桌面客户端左栏 | 「我的设备」集中查看设备，按名称或设备码搜索，从选中设备发起连接。 |
| 桌面客户端右栏 | 「连接远程」输入九位设备码和连接密码。「本机」显示可复制的设备码、接收状态和临时协助入口。 |
| 连接进度 | 在准备、组网、验证访问权限、配对和启动远程画面时显示当前阶段。「正在打开远程画面」表示应用已进入串流启动步骤。首帧仍需由串流端回报。 |
| Web 设备管理 | 上方汇总已登记、可接收连接和需要关注的设备。列表显示设备码、状态、组网地址和最后心跳。搜索缩小列表范围，汇总仍反映设备整体。 |
| Web 窄屏 | 顶部操作可换行，宽表格在独立区域横向滚动。 |

macOS 窗口默认 940 × 630，最小内容区域 760 × 535。Windows 窗口默认 950 × 640，最小窗口 805 × 570。桌面发布前检查窄窗口、长设备名、Windows 显示缩放，以及 macOS 深浅外观下的可读性。
