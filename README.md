# Desk Remote

## 1.0.1 桌面端内测

每个平台只需一份 Desk Remote。Mac 安装 PKG，Windows 安装标准 EXE。控制其他电脑时登录账号，接收连接时选择绑定本机。可从已授权列表连接，或输入对方的 9 位设备码和密码。首次上线前需要让协调服务与 Headscale 支持直连策略，再同步升级两端。

2.0 内测版改用 WebRTC 直连，不再需要 Sunshine、Moonlight 和虚拟网络，见 [Mac](docs/mac-rtc2-preview.md) 与 [Windows](docs/windows-rtc2-preview.md) 说明。以下内容如无特别注明均指 1.x。

视频、键鼠输入和文件只走两台设备之间的加密直连。服务端负责身份验证、设备映射、授权、配对、状态、连接信令和审计。STUN 只返回请求来源的公网地址和端口。无法打通 UDP 或会话中失去直连时，应用停止连接并提示重试。无 DERP、第三方设备中转、文件中转或服务器剪贴板。隐私屏、屏蔽本地键鼠与远程锁屏在双机验收前关闭。

[桌面安装、签名和发布验收](docs/desktop-release-1.0.1.md) · [1.0.1 部署和回归清单](docs/direct-only-1.0.1.md) · [桌面设计与验收目标](desk-remote-1.0-design.md) · [接口说明](docs/session-controls-api.md)

## 启动管理后台

需要 Node.js 22.13+ 和 PostgreSQL 14+（推荐 17）。本机开发可用 Docker 启动数据库：

```sh
docker run -d --name desk-pg -e POSTGRES_USER=desk -e POSTGRES_PASSWORD=desk -e POSTGRES_DB=desk \
  -p 127.0.0.1:5432:5432 -v desk-pg:/var/lib/postgresql/data postgres:17-alpine
(cd server && npm ci)
```

启动命令（首次启动会自动执行数据库迁移，也可单独运行 `npm run migrate --prefix server`）：

```sh
(
  umask 077
  mkdir -p local
  if [ ! -s local/admin.key ]; then
    openssl rand -hex 32 > local/admin.key
  fi
  export DESK_ADMIN_KEY="$(cat local/admin.key)"
  export DATABASE_URL='postgres://desk:desk@127.0.0.1:5432/desk'
  exec node server/server.mjs
)
```

打开 [本机管理后台](http://127.0.0.1:8787/admin)，使用 `DESK_ADMIN_KEY` 登录。后续启动可继续使用原管理密钥。

| 环境变量 | 说明 |
| --- | --- |
| `DATABASE_URL` | PostgreSQL 连接串（必填） |
| `DESK_ADMIN_KEY` | 平台管理员密钥，至少 32 个 URL 安全字符；同时管理默认组织 |
| `DESK_PORT` / `DESK_BIND` | 监听端口与地址，默认 `8787` / `127.0.0.1` |
| `DESK_TRUST_PROXY` | 位于反向代理后时设为 `true`、跳数或代理地址列表，用于获取真实客户端 IP（限流与审计） |
| `DESK_LOG_LEVEL` | `info`（默认 JSON 日志）、`debug`、`silent` 等 |
| `DESK_DEFAULT_ORG_NAME` | 默认组织名称 |
| `DESK_LAN_TLS_BIND` / `_CERT` / `_KEY` / `_PORT` | 局域网试点的可选 HTTPS 监听 |
| `DESK_DATA_KEY` | 加密两步验证密钥和 SSO Client Secret 的密钥（建议 32 字节以上随机值，生产必填并单独备份）；未设置时由 `DESK_ADMIN_KEY` 派生 |
| `DESK_PUBLIC_URL` | 对外访问地址，如 `https://desk.example.cn`，用于生成单点登录回调地址与设备登记链接 |
| `DESK_OIDC_ALLOW_PRIVATE` | 设为 `true` 允许内网身份提供方（仅私有化部署；托管环境要求公网 HTTPS，防止 SSRF） |
| `DESK_UPDATE_ENABLED` | 是否开启客户端自动更新提示与更新源（默认 `true`，私有化可设 `false`） |
| `DESK_CLIENT_LATEST_VERSION` / `DESK_CLIENT_MIN_VERSION` | 最新桌面客户端版本与最低兼容版本，默认取服务端版本与 `0.6.0`。建议独立指定桌面版本。最低版本不能高于最新版本 |
| `DESK_MACOS_DOWNLOAD_URL` | macOS `.pkg` 的 HTTPS 地址，配置后服务端提供 Sparkle 更新源 `/v1/client/appcast.xml` |
| `DESK_WINDOWS_EXE_DOWNLOAD_URL` / `DESK_WINDOWS_MSI_DOWNLOAD_URL` | 单文件安装与企业安装各自的 HTTPS 更新地址，路径分别以 `.exe` 和 `.msi` 结尾 |
| `DESK_WINDOWS_DOWNLOAD_URL` | 兼容未声明安装格式的旧客户端。新版仅在未配置专用地址且旧地址格式匹配时使用它 |
| `DESK_SPARKLE_EDDSA_SIGNATURE` / `DESK_MACOS_DOWNLOAD_LENGTH` | 可选，Sparkle 更新包的 EdDSA 签名与字节长度 |
| `DESK_STUN_URLS` | 可选，2.0 视频直连使用的自建 STUN，最多 4 个，逗号分隔，如 `stun:stun.example.cn:3478`。随会话下发给两端，与内置公共 STUN 并行尝试。内置的 `server/stun.mjs` 只服务旧版组网，不能用在这里，可使用 `deploy/rtc2/discovery.mjs` 或标准 STUN 服务。中国大陆部署建议配置。k3s 用 `--rtc-stun` 设置 |
| `REDIS_URL` / `DESK_REDIS_PREFIX` | 可选，多 Pod 部署时的 Redis 连接串与键前缀（用于跨实例 SSE 实时推送、全集群限流与短缓存；未设置时自动回退进程内内存总线） |
| `DESK_HEADSCALE_SHARDS` | 可选，多 Headscale 分片 JSON 映射（例如 `'{"default":{"url":"https://mesh1...","apiKey":"..."},"vip":{...}}'`）；单分片部署可继续用 `DESK_HEADSCALE_URL` + `DESK_HEADSCALE_API_KEY` |
| `DESK_POLICY_DEBOUNCE_MS` | Headscale 网络策略合并发布窗口（默认 `50` 毫秒，叠加 SHA-256 摘要去重，避免高并发会话重复写策略） |
| `DESK_METRICS_TOKEN` | 可选，访问 Prometheus 指标端点 `GET /metrics` 所需的 Bearer Token |
| `DESK_ALLOW_SELF_SIGNUP` | 是否开放 14 天企业试用自助注册（默认 `true`；内部或私有化环境可设 `false`） |
| `DESK_MAIL_WEBHOOK_URL` / `_TOKEN` / `DESK_MAIL_FROM` | 自助注册验证邮件 HTTP Webhook 地址、可选 Bearer 令牌与发件邮箱（无云厂商 SDK 绑定） |
| `DESK_BASE_DOMAIN` | 托管主域名（如 `deskremote.cn`），用于自动识别 `<slug>.deskremote.cn` 组织子域及校验自定义域名 |
| `DESK_BILLING_WEBHOOK_SECRET` | 计费系统回调 `POST /v1/platform/billing/webhooks` 的 HMAC-SHA256 签名密钥 |
| `DESK_REGION` / `DESK_ICP_NUMBER` / `DESK_PSB_NUMBER` | 区域标识（`cn` / `global`）及中国大陆区页脚自动展示的 ICP 备案号、公安联网备案号 |

> 0.7.0 起服务端改用 PostgreSQL，旧版 `local/desk.sqlite` 数据不会自动迁移，试点设备需重新登记。

### 托管多组织

托管服务中每个客户是一个组织，数据按组织隔离。平台管理员用 `DESK_ADMIN_KEY` 创建组织，返回的令牌只显示一次，交给该组织管理员登录同一个网页后台：

```sh
curl -sX POST https://desk.example.org/v1/platform/organizations \
  -H "authorization: Bearer $DESK_ADMIN_KEY" -H 'content-type: application/json' \
  -d '{"name":"Acme","slug":"acme","deviceLimit":50,"owner":{"email":"it@acme.com","name":"张三"}}'
```

返回中的 `owner.setupToken` 只显示一次，把 `https://desk.example.org/admin#setup=<setupToken>` 发给该所有者设置密码（72 小时有效）。之后组织成员都用「组织标识 + 邮箱 + 密码」或企业单点登录进入同一个网页后台。

### 套餐配额、自助试用、计费对接与合规（H5）

- **零人工自助试用开通**：登录页支持「免费开通 14 天企业试用」（`POST /v1/public/signup` → 邮件一次性链接 `#verify-signup=<token>` → 自动开通 `trial` 套餐并直登后台生成设备登记链接）。
- **个人免费版**：桌面客户端内直接注册（`POST /v1/auth/direct/register`）的个人空间使用 `personal` 套餐（5 设备 / 1 成员 / 2 并发会话），永不过期，不在公开价目表中列出。
- **套餐、配额与宽限期保护**：内置 `trial`（14 天试用 + 3 天宽限期，10 设备 / 5 成员 / 3 并发会话）、`starter`、`business`、`enterprise` 与 `standard` 套餐，按套餐与组织级覆盖强制执行设备数、成员数、并发会话上限及 SSO / 审计导出 / 自定义域名功能开关。**到期进入宽限期（`grace`）时仅提示续费并暂停新设备登记，不中断已有远控连接**；超过宽限期（`expired`）自动回收会话并阻断新建连接。
- **平台运营台、账单导出与计费 Webhook**：用 `DESK_ADMIN_KEY` 登录 `/admin#platform` 可可视化调整各组织套餐、配额、到期日、Headscale 分片并一键导出月度账单 CSV（`GET /v1/platform/billing/export`）；租户可在「活动记录」一键导出会话与审计 CSV（防公式注入转义）；外部计费系统通过 HMAC-SHA256 签名的幂等接口 `POST /v1/platform/billing/webhooks` 自动同步续费、升降级与停用。
- **专属域名、状态页与合规文档**：支持 `<slug>.<DESK_BASE_DOMAIN>` 子域与客户自定义域名自动识别组织与 SSO 入口；公开状态页 `/status` 实时展示当前区域组件健康度与备案信息。开源许可证清单见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)，中国大陆区 ICP / 跨境边界与等保 2.0 技术控制项映射见 [`docs/compliance-cn-icp-mlps.md`](docs/compliance-cn-icp-mlps.md)。

### 远控、切屏与文件直连

- **Windows 开机无人值守服务**。`DeskRemoteHost` 系统服务按需启用：MSI 传入 `TICKET` 或 `UNATTENDED=1` 时自动启用，单文件 EXE 可在界面启用。单文件 EXE 绑定为被控端后默认开启「用户登录后启动」。登录前采集、锁屏界面和 UAC 弹窗的远控效果仍需 Windows 真机验收。
- **多显示器识别与会话内实时切屏**：macOS 与 Windows 被控端自动上报显示器列表（分辨率、主副屏标识），控制端（桌面与移动端）可在会话进行中随时通过 `PATCH /v1/sessions/:id/display` 实时切换远端屏幕。
- **文件直连**。组织允许且会话有效时，两端通过被控设备的组网地址和 TCP 47900 传输文件并校验 SHA-256。未验证对端时终止传输，服务端只记录传输元数据。
- **移动端工作台**。移动端仍需外部软件，须单独验证兼容性。服务器已关闭剪贴板和文件内容转发。

### 人员、角色与登录

| 角色 | 权限 |
| --- | --- |
| 所有者 owner | 全部，包括管理其他所有者和单点登录配置 |
| 管理员 admin | 人员、组织设置、设备与授权 |
| 运维员 operator | 设备、控制端、分组与授权、审批；人员只读 |
| 审计员 auditor | 全部只读，含会话与审计 |
| 成员 member | 不能进入管理功能；可以把自己的控制端 App 绑定到自己名下 |

- 管理员在「人员」中邀请成员，系统生成一次性设置密码链接（不发送邮件，由管理员转交）。
- 登录失败 10 次锁定 15 分钟；会话空闲 30 分钟或 12 小时后失效；网页请求带 CSRF 校验。
- 两步验证（TOTP，兼容常见验证器 App）可个人开启，组织也可在设置中强制要求。
- 单点登录：组织所有者在「组织设置」填写标准 OpenID Connect 的 Issuer、Client ID 和 Client Secret，并在身份提供方登记回调地址 `/v1/auth/oidc/callback`。支持 Azure AD / Entra ID、Okta、Google、Keycloak、Authing 等；飞书、钉钉、企业微信可经 Authing 等平台接入。可限制邮箱域名，并选择首次登录是否自动创建账号。

### 控制端跟人走

控制端 App 点击「网页登录并绑定此控制端」后打开网页后台并带入审批码，员工用自己的账号或单点登录确认「添加为我的个人控制端」。此后该控制端的权限来自这个人：授权给他本人或他所在用户组的设备都会出现在列表里；暂停或删除这个人，他名下所有电脑上的控制端立即失效。员工可在「我的账号」或客户端设置里退出某台电脑。原有的共享（机器）控制端继续可用。

授权在「分组与授权」中配置：把**人员、用户组或控制端**授权给**设备或设备分组**。调整分组成员或撤销授权时，失去权限的进行中会话会被立即结束。

### 被控端连接提示、本机确认与一键断开

- **常驻状态与一键断开**：macOS 菜单栏（`MenuBarExtra`）与主窗口、Windows 系统托盘与主窗口在被远控时常驻提示「正在被 [组织 · 姓名] 远程控制」，被控电脑前的人员可随时一键「立即断开」（服务端立即撤销租约与 Headscale 网络策略，本机同步重启串流会话）。
- **本机确认策略**：组织可在「组织设置」开启「要求被控端本机确认才允许连接」（`requireHostConsent`）；**跨组织临时协助始终强制要求被控端本机确认**。确认前不放行 Headscale 网络访问、不下发串流配对码，界面同时展示请求方组织名与人员姓名。

组织可在 `PATCH /v1/admin/organization` 中关闭 `allowExternalAssistance`，禁止其他组织的控制端用临时协助密码连接本组织设备。长期连接密码只在本组织内有效。会话历史与审计分别见 `GET /v1/admin/sessions`、`GET /v1/admin/audit`，网页后台「活动记录」页展示最近记录。完整接口见 [`server/openapi.json`](server/openapi.json)（运行时也可访问 `/openapi.json`）。错误响应统一为 `{"code": "...", "message": "..."}`，客户端应按 `code` 判断。

用于多机时，通过现有 HTTPS 反向代理提供设备可访问的管理地址。被控端通过出站 HTTPS 注册和上报心跳，无需固定公网 IP 或入站端口。`127.0.0.1` 只适用于运行管理服务的那台本机。

## 部署自动组网

为 Desk Remote 准备专用 Headscale 实例并启用 `policy.mode: database`。服务器应能通过 HTTPS 访问 Desk Remote 和 Headscale，可分别使用两个域名。先用 Headscale 的 `apikeys create` 签发 API 密钥，再在启动 Desk Remote 服务的环境中配置：

```sh
export DESK_HEADSCALE_URL='https://mesh.example.org'
export DESK_HEADSCALE_API_KEY="$(cat /path/to/headscale-api.key)"
```

Desk Remote 会在专属 Headscale 实例发布设备访问规则。两端自动申请一次性入网凭据，使用内置网络组件建立加密直连。请使用 1.0.1 的 STUN 地址映射配置，保留默认 IPv4 组网网段，不启用公共或私有 DERP。

### 多 Pod 高可用、Headscale 分片、监控与异地备份（k3s `cn` / `global`）

- **实时推送（SSE + 自动降级轮询）**：被控端与控制端分别通过 `GET /v1/host/events` 与 `GET /v1/controller/events?lease=...` 订阅实时配对、本机确认与一键断开推送；多 Pod 经 Redis Pub/Sub 跨节点扇出，代理缓冲或断线时客户端自动回退到 HTTP 轮询。
- **Headscale 多分片隔离**：通过 `DESK_HEADSCALE_SHARDS` 配置多个 Headscale 控制面分片，平台接口 `GET /v1/platform/network-shards` 查看分片容量，创建或更新组织时用 `networkShard` 把大客户隔离到专属分片。
- **k3s 多 Pod 零停机部署与实机一键引导（`cn` 境内跨境机房物理机 / `global` 海外云主机）**：
  详见实机上线手册 [`docs/production-golive-cn-global.md`](docs/production-golive-cn-global.md)。
  ```sh
  # 1) 一键生成高强度随机密钥、Headscale 数据库策略与仅 STUN 地址探测配置并引导 k3s（cn 区自动启用国内 k3s 镜像源）：
  sudo scripts/bootstrap-k3s.sh \
    --region cn \
    --domain cn.deskremote.cn \
    --base-domain deskremote.cn \
    --tls-cert /etc/ssl/desk/fullchain.pem \
    --tls-key  /etc/ssl/desk/privkey.pem \
    --icp "粤ICP备XXXXXXXX号-1" \
    --s3-endpoint "https://cos.ap-guangzhou.myqcloud.com" \
    --s3-uri "s3://desk-remote-backups-cn/postgres" \
    --local-image

  # （也可仅生成 0600 权限的 Kustomize 生产清单与凭据：node scripts/render-k3s-config.mjs --region cn --domain cn.deskremote.cn）

  # 2) 上线冒烟与多租户高并发压测验收（在隔离临时组织内压测心跳/SSE/切屏/P2P 文件信令，结束后自动清理）：
  set -a && source local/k3s-cn/credentials.env && set +a
  node scripts/loadtest-hosted.mjs --url "$DESK_PUBLIC_URL" --admin-key "$DESK_ADMIN_KEY" --metrics-token "$DESK_METRICS_TOKEN" --devices 100 --sessions 30
  ```
  包含独立 STUN 地址探测、`RollingUpdate (maxUnavailable: 0)`、`PodDisruptionBudget`、`/healthz` 与 `/readyz`（同时校验 PostgreSQL 与 Redis），Pod Security（`baseline` 强制 / `restricted` 告警）、默认拒绝入站的 `NetworkPolicy`，以及可选的 Kustomize Component `deploy/k8s/components/monitoring`（`PrometheusRule` 告警规则，需集群已安装 Prometheus Operator CRD；告警依赖的 `GET /metrics` 抓取任务需自行在 Prometheus 中配置并携带 `DESK_METRICS_TOKEN`，本仓库不附带抓取配置）。
- **加密异地备份与恢复演练**：
  ```sh
  # 生成压缩 + age 公钥加密 + SHA-256 校验的 PostgreSQL 备份（配置 DESK_BACKUP_S3_URI 时自动上传 S3 兼容对象存储；
  # 未配置加密时拒绝上传。DESK_BACKUP_PASSPHRASE 的 openssl 口令加密仍可用但已弃用）
  DATABASE_URL='postgres://...' DESK_REGION=cn DESK_BACKUP_AGE_RECIPIENT='age1...' scripts/backup-db.sh
  # Headscale 状态（db.sqlite + noise_private.key）由 desk-headscale-backup CronJob 以 DESK_BACKUP_TARGET=headscale 备份

  # 校验 SHA-256、解密并单事务恢复校验（私钥仅保存在运维离线环境）
  TARGET_DATABASE_URL='postgres://...' DESK_BACKUP_AGE_IDENTITY=/secure/backup-key.txt scripts/restore-db.sh /path/to/desk-cn-*.dump.age
  ```

## 构建通用签名安装包与运行时登记（推荐）

通用包带有默认协调服务地址，不含部署票据。安装后可以通过一键登记链接、MDM、MSI 属性或 JSON 文件指定部署。试点预授权包禁止用于正式分发。

### 1. 构建与签名

先按[直连部署说明](docs/direct-only-1.0.1.md)构建两个平台的网络组件。正式打包前还要设置 `DESK_SOURCE_CONTACT` 和每个串流组件的源码下载地址与 SHA-256。内测构建设置 `DESK_BUILD_MODE=test`。

第三方串流组件不入库，先用脚本从上游下载并按仓库内固定的 SHA-256 校验：

```sh
scripts/fetch-mac-vendor.sh        # Sunshine / Moonlight → local/vendor（在 Mac 上运行）
scripts/fetch-windows-vendor.sh    # Sunshine / Moonlight → local/windows-vendor
```

Mac 默认构建 Apple 芯片 + Intel 通用二进制；本机快速调试可设 `DESK_MAC_ARCHS=arm64`（正式打包会拒绝单架构产物）。安装脚本中的版本号与构建号在打包时由应用的 Info.plist 写入。

**macOS 通用安装包（Developer ID 签名 + Apple 公证）：**

```sh
DESK_CODESIGN_IDENTITY='Developer ID Application: Your Company (TEAMID)' \
DESK_INSTALLER_IDENTITY='Developer ID Installer: Your Company (TEAMID)' \
DESK_NOTARY_PROFILE='desk-notary' \
DESK_VENDOR_DIR="$PWD/local/vendor" \
DESK_PKG_OUTPUT="$PWD/local/Desk Remote.pkg" \
scripts/package-mac.sh
```

缺少开发者签名或公证配置时正式打包会停止。内部测试可显式设置 `DESK_BUILD_MODE=test`，产物带有 TEST 字样。

**Windows 标准版 EXE 与可选企业版 MSI**

```sh
DESK_CERT_SHA1='<证书指纹>' \
DESK_BUILD_MSI=0 \
scripts/build-windows.sh
```

默认只生成标准版单文件 EXE。由 Windows 管理员确认后，安装到 Program Files 并配置专属网络服务。已有标准版可通过“已安装的应用”修复或卸载。仅在需要企业分发时设置 DESK_BUILD_MSI=1，另生成 WiX v5 企业 MSI。不要混用两个安装渠道。

#### 发布桌面更新

先将完成验签的安装包上传到自己的下载站，再在 API 服务或 K3s 渲染环境设置下列变量。示例域名和版本请替换成实际值。普通 Windows 用户沿用 EXE，企业用户沿用 MSI。未分发的格式可省略。

```sh
export DESK_CLIENT_LATEST_VERSION=1.0.1
export DESK_MACOS_DOWNLOAD_URL=https://downloads.example.org/DeskRemote-1.0.1.pkg
export DESK_WINDOWS_EXE_DOWNLOAD_URL=https://downloads.example.org/DeskRemote-1.0.1-x64.exe
export DESK_WINDOWS_MSI_DOWNLOAD_URL=https://downloads.example.org/DeskRemote-1.0.1-x64.msi
```

K3s 重复渲染时会沿用保存的更新配置。要移除某个渠道的地址，将相应变量显式设为空字符串再渲染。应用清单后，配置摘要变化会触发 API 滚动更新。直接运行 Node 时需重启 API。

在相同的旧版号下分别查询 `GET /v1/client/version?platform=windows&version=1.0.0&package=exe`、`package=msi` 和 `GET /v1/client/version?platform=macos&version=1.0.0`，核对返回的 `latestVersion`、`downloadUrl`，并实测三种升级路径。旧版 Windows 省略 `package` 时优先返回兼容地址，缺省依次使用 EXE 和 MSI 地址。企业策略 `UpdateUrl` 可单独覆盖更新地址。

新版 Windows 缺少匹配的更新包时不会提示可选升级。关闭更新提示或缺少地址都不会取消最低版本限制。请在所有受支持渠道均已提供可用安装包或企业分发路径后，再提高 `DESK_CLIENT_MIN_VERSION`，以免用户被要求升级却无法取得安装包。

### 2. 日常登录与企业登记

普通用户在接收端点“登录并绑定”，按需允许接收连接。仅控制其他设备可直接登录，无需下载登记文件。以下方式用于受管设备。

1. **一键登记链接 / 二维码（≤ 3 步）**：在管理后台「设备管理 → 生成登记链接」生成 `deskremote://enroll?server=...&ticket=...&mode=deploy` 链接发给员工；安装客户端后点击链接（或粘贴到 Mac 的企业登记窗口），核对管理服务和权限后确认登记。
2. **企业批量静默部署**：
   - **Windows MSI / 组策略**：
     ```powershell
     msiexec /i DeskRemote-1.0.1-x64.msi SERVER="https://desk.example.cn" TICKET="<批量票据>" MODE="deploy" /qn
     ```
     或写入注册表 `HKLM\SOFTWARE\Policies\DeskRemote`（`Server`、`Ticket`、`Mode`、`UpdateUrl`、`DisableAutoUpdate`）。
   - **macOS MDM**：下发配置描述文件 `com.deskremote`（写入 `/Library/Managed Preferences/com.deskremote.plist` 的 `Server`、`Ticket`、`Mode`、`UpdateURL`、`DisableAutoUpdate`），安装 `.pkg` 时自动完成登记。
3. **JSON 配置文件导入**（保留兼容）：从后台下载 `.json` 文件，在客户端导入或运行 `scripts/install-agent.sh "/path/to/Desk Enrollment.json"`。

（旧版把单次部署票据打进包内的试点脚本 `scripts/build-preauthorized-mac.sh` 仍保留兼容，正式分发请改用 `scripts/package-mac.sh`。）

Mac 的“企业登记”入口还可以在高级选项里向指定服务提交登记申请，复制审批码给管理员，或导入管理员提供的 JSON 文件。审批通过后会自动启用登录代理。网页后台可查看设备登记及心跳。组网状态显示异常时，在客户端打开帮助与诊断检查内置组件。无需单独打开、安装或登录 Tailscale。

### 分发免填写的客户端

Mac 和 Windows 通用客户端均内置 `https://183.195.251.174:44205`。私有部署请在首次登记前配置自己的地址。`http://127.0.0.1:8787` 只适用于本机开发。下例为 Mac 内部试点预设 HTTPS 地址。

```sh
DESK_DEFAULT_SERVER='https://desk.example.org' DESK_BUILD_MODE=test scripts/package-mac.sh
DESK_DEFAULT_SERVER='https://desk.example.org' DESK_BUILD_MODE=test scripts/build-windows.sh
```

需要被控 Mac 首次打开应用就提交申请时，可再设 `DESK_ENROLL_ON_LAUNCH=1`。该开关适用于分发给被控 Mac 的构建。双击打开应用后即可发起请求，网页批准后启动心跳。部署包只包含服务地址，无需携带管理员密钥。

## 分配控制端

控制账号和管理后台的管理员凭据相互独立。用户通过手机号或邮箱登录，或由管理员向控制端提供相应的登记链接。授权列表只显示服务端分配给当前控制端的设备。退出控制账号后，已登记的接收端仍可按原设置接受连接。若希望停止接收，请先关闭本机接收开关。

## 按设备码连接

设备码在同一协调服务内唯一。控制端登录后，输入对方的 9 位设备码以及本机连接密码或临时协助密码。接收端本地设置长期密码，网页后台不能查看或生成。新密码会撤销旧密码建立的临时授权。临时协助密码在 10 分钟内只可使用一次。跨组织连接需接收方确认。

## 一台 Mac 和一台 Windows 的双机测试

Windows 10/11 x64 双击 EXE 后确认安装。日常从开始菜单启动，关闭窗口后可从托盘恢复。当前用户登录后启动与开机无人值守是独立设置。Mac 需要 macOS 14 及以上，安装包同时支持 Apple 芯片和 Intel；Intel Mac 只能控制其他设备，不能被控（内置串流组件仅有 Apple 芯片版本）。通过应用程序目录打开 Desk Remote，管理员安装时确认系统授权；被控端按提示在「屏幕与系统音频录制」和「辅助功能」中开启 **Sunshine**。同一台 Mac 的其他管理员账户可直接使用，标准账户需由管理员在该账户登录时点一次「修复组件」。

连接只走设备直连，不经服务器中转。直连失败时客户端会自动做一次「网络检测」，说明是 UDP 被屏蔽、对称 NAT 还是没有公网地址，并给出换网络、使用手机热点或请网管放行出站 UDP（41641）与 STUN（UDP 3478）等建议；设置/支持页也可随时手动检测。

### 同一局域网

Mac 同时运行 Desk Remote 后台和 Headscale，无需第三台设备。准备 [Headscale v0.29.8](https://github.com/juanfont/headscale/releases/tag/v0.29.8) 的 Mac 可执行文件。如果原本在运行本机后台，先停止该进程。Mac 和 Windows 准备好连接同一个 Wi-Fi 或有线局域网后，从项目目录运行：

```sh
scripts/start-lan-pilot.sh
```

如果网卡为其他名称，把 Mac 的局域网 IP 作为第一个参数。脚本使用 `DATABASE_URL`（默认本机 Docker PostgreSQL）和原管理员密钥，保持 `127.0.0.1:8787` 供已登记的 Mac 使用，并提供 `https://<Mac 局域网 IP>:8843/admin` 给另一台机器。保持终端运行。若系统询问，允许 Headscale 和 Node 接收局域网连接。

1. 安装 Mac 1.0.1 或更新版通用安装包。后台组网和串流组件都在包内。通用安装包没有内置试点证书，管理服务需要受信任的 HTTPS 地址。首次接收远控时为 Sunshine 开启录屏和辅助功能权限。
2. 将 Windows 1.0.1 或更新版单文件 EXE 传到另一台电脑并双击。首次按 Desk Remote 引导确认系统授权，程序会安装自己的 Windows 后台组网服务、配置仅组网地址可访问的串流端口，并沿用本机已登记的身份或按内置配置登记。
3. 先在任一被控端生成连接密码，另一端用其 9 位码连接，再交换方向。第一次建议选 1080p 60 FPS，双向通过后再切换到 4K 60 FPS。

Windows 正式包只允许在运行时配置登记。局域网试点可在测试模式使用 `DESK_WINDOWS_PROFILE`。构建前先按[直连部署说明](docs/direct-only-1.0.1.md)生成内置网络组件。

## 构建和测试

原生应用需要 macOS 14+ 和 Swift 6 工具链。生成应用与代理：

```sh
scripts/build-mac.sh
```

构建产物为 `local/Desk Remote.app` 和 `local/desk-agent`。单独编译 App 不会安装网络组件。完整联调请使用包含新版网络组件、Sunshine 和 Moonlight 的安装包。

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
npm test --prefix server
node scripts/smoke-agent.mjs ./local/desk-agent
```

后两项使用本机回环地址和 PostgreSQL（`DESK_TEST_DATABASE_URL` / `DATABASE_URL`，默认 `postgres://desk:desk@127.0.0.1:5432/desk`），每个测试创建并删除独立的临时数据库，账号需要 `CREATEDB` 权限。代理集成测试需要空闲的本机 47989 端口来模拟 Sunshine。修改接口后运行 `npm run openapi --prefix server` 更新 `server/openapi.json`。

### Mac 提示 desk-agent 要访问钥匙串

新版的后台代理和日常轮询不访问登录钥匙串。如果没有主动恢复登记却看到授权提示，可选择「拒绝」。在会话结束后退出旧客户端，从「应用程序」打开最新的 Desk Remote。请保留旧钥匙串条目，它可能是原登记凭据的唯一副本。

新版使用当前用户的 `~/Library/Application Support/DeskRemote/` 目录（0700）下的 `agent.json` 和 `controller.json`（0600）。文件权限不能防止同一用户下的程序读取，文件内容未额外加密。请勿把文件、密码或其截图发送给他人。建议使用磁盘加密和加密备份。

旧登记缺少凭据时，主窗口显示「恢复原设备码」。可选择这台 Mac 原来的 agent.json 备份，或选择「从旧版钥匙串恢复」并确认。只有后者可能出现系统钥匙串授权。缺少的凭据在可信原服务核对通过后才会写入本机登记文件。原设备码不会自动换新。

无法联网、组织暂停设备、备份不匹配或旧服务无法确认双角色身份时，先保留原登记。无法读取文件时点「打开登记目录」检查归属和权限，处理后点「重新检查」。不要发送密钥或删除原记录。恢复前无法保证旧代理已经停止，必要时请从原会话断开。

`scripts/build-mac.sh` 会检查两个实际二进制文件的导入符号和旧条目名称。首次安装、屏幕录制和辅助功能等 macOS 系统授权仍由用户决定。

## 试点范围

启用 Headscale 后，Web 后台的分配和暂停同步到组网规则。视频在 Moonlight 窗口中播放。正式发行签名和公证、自动重连及跨国 4K60 仍需实机验收。

桌面端选择「自动」时，播放器收到视频包后持续报告网络丢帧 10 秒，或出现明确的解码失败，客户端会复核授权和直连路径，按服务端给出的档位降一级。每次会话最多降两次，切换时画面会短暂中断。手动档保持固定。采集失败（503）或无法直连时，请先处理显示器、录屏权限或网络问题。

Mac 版配对信息按协调服务和控制端身份隔离。升级后第一次连接可能需要重新自动配对，原独立播放器的凭据不会导入。

Mac 控制端协商到 1080p、1440p 或 4K 的 60 FPS 档位时，默认关闭垂直同步和额外的帧节奏控制，减少等待显示的时间。如果移动窗口时出现画面撕裂，可在「账号与连接设置」中开启「60 FPS 垂直同步」，下次连接生效。原有开关的选择会保留。其他分辨率和帧率沿用播放器原设置。[查看局域网复测记录](docs/direct-only-1.0.1.md#mac-渲染对照复测)
