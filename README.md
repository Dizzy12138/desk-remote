# Desk Remote

独立 Web 后台管理被控 Mac 和多个控制端。Mac 可本地生成设备 ID 并提交注册，控制端登录后只看到分配给自己的 Mac。设计和正式发布验收见 [设计稿](mac-remote-design.md)。

## 1.0 开发预览

[1.0 产品与技术设计](desk-remote-1.0-design.md)对应的首批功能在 0.6.0 中提供。Mac 和 Windows 首页可以按设备码连接并生成临时协助密码。临时密码有效十分钟，成功创建会话后不能再次使用。已有设备和长期连接密码可继续使用。

预览客户端需配合当前源码的管理后台，才能显示详细设备健康状态和生成临时协助密码。Windows 已登记且允许被控时，关闭主窗口会隐藏到通知区域，从托盘菜单可以重新打开或退出。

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
| `DESK_CLIENT_LATEST_VERSION` / `DESK_CLIENT_MIN_VERSION` | 最新客户端版本与最低兼容版本（默认 `1.0.0` / `0.6.0`；低于最低版本返回 `426 UPGRADE_REQUIRED`） |
| `DESK_MACOS_DOWNLOAD_URL` / `DESK_WINDOWS_DOWNLOAD_URL` | macOS `.pkg` 与 Windows `.msi` 下载地址；配置后服务端自动提供 Sparkle 2.x 更新源 `/v1/client/appcast.xml` |
| `DESK_SPARKLE_EDDSA_SIGNATURE` / `DESK_MACOS_DOWNLOAD_LENGTH` | 可选，Sparkle 更新包的 EdDSA 签名与字节长度 |
| `REDIS_URL` / `DESK_REDIS_PREFIX` | 可选，多 Pod 部署时的 Redis 连接串与键前缀（用于跨实例 SSE 实时推送、全集群限流与短缓存；未设置时自动回退进程内内存总线） |
| `DESK_HEADSCALE_SHARDS` | 可选，多 Headscale 分片 JSON 映射（例如 `'{"default":{"url":"https://mesh1...","apiKey":"..."},"vip":{...}}'`）；单分片部署可继续用 `DESK_HEADSCALE_URL` + `DESK_HEADSCALE_API_KEY` |
| `DESK_POLICY_DEBOUNCE_MS` | Headscale 网络策略合并发布窗口（默认 `50` 毫秒，叠加 SHA-256 摘要去重，避免高并发会话重复写策略） |
| `DESK_METRICS_TOKEN` | 可选，访问 Prometheus 指标端点 `GET /metrics` 所需的 Bearer Token |
| `DESK_ALLOW_SELF_SIGNUP` | 是否开放 14 天企业试用自助注册（默认 `true`；内部或私有化环境可设 `false`） |
| `DESK_MAIL_WEBHOOK_URL` / `_TOKEN` / `DESK_MAIL_FROM` | 自助注册验证邮件 HTTP Webhook 地址、可选 Bearer 令牌与发件邮箱（无云厂商 SDK 绑定） |
| `DESK_BASE_DOMAIN` | 托管主域名（如 `deskremote.cn`），用于自动识别 `<slug>.deskremote.cn` 组织子域及校验自定义域名 |
| `DESK_BILLING_WEBHOOK_SECRET` | 计费系统回调 `POST /v1/platform/billing/webhooks` 的 HMAC-SHA256 签名密钥 |
| `DESK_REGION` / `DESK_ICP_NUMBER` / `DESK_PSB_NUMBER` | 区域标识（`cn` / `global`）及中国大陆区页脚自动展示的 ICP 备案号、公安联网备案号 |
| `DESK_FILE_SPOOL_DIR` | 可选，活跃远控会话文件传输的临时中转目录（会话断开或超时时立即自动销毁） |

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
- **套餐、配额与宽限期保护**：内置 `trial`（14 天试用 + 3 天宽限期，10 设备 / 5 成员 / 3 并发会话）、`starter`、`business`、`enterprise` 与 `standard` 套餐，按套餐与组织级覆盖强制执行设备数、成员数、并发会话上限及 SSO / 审计导出 / 自定义域名功能开关。**到期进入宽限期（`grace`）时仅提示续费并暂停新设备登记，不中断已有远控连接**；超过宽限期（`expired`）自动回收会话并阻断新建连接。
- **平台运营台、账单导出与计费 Webhook**：用 `DESK_ADMIN_KEY` 登录 `/admin#platform` 可可视化调整各组织套餐、配额、到期日、Headscale 分片并一键导出月度账单 CSV（`GET /v1/platform/billing/export`）；租户可在「活动记录」一键导出会话与审计 CSV（防公式注入转义）；外部计费系统通过 HMAC-SHA256 签名的幂等接口 `POST /v1/platform/billing/webhooks` 自动同步续费、升降级与停用。
- **专属域名、状态页与合规文档**：支持 `<slug>.<DESK_BASE_DOMAIN>` 子域与客户自定义域名自动识别组织与 SSO 入口；公开状态页 `/status` 实时展示当前区域组件健康度与备案信息。开源许可证清单见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)，中国大陆区 ICP / 跨境边界与等保 2.0 技术控制项映射见 [`docs/compliance-cn-icp-mlps.md`](docs/compliance-cn-icp-mlps.md)。

### 无人值守服务、多显示器切换、剪贴板/文件传输 DLP 与移动工作台（H6 · 1.0）

- **Windows 开机无人值守服务（`DeskRemoteHost`）**：MSI 安装包默认安装 `LocalSystem` 系统服务 `DeskRemoteHost`（`Desk Remote.exe --host-service`，单文件 EXE 也可在界面一键启用）。开机未登录前自动接入组网并在当前物理/控制台会话（`winsta0\default`）内拉起画面采集，完整支持**登录界面、锁屏界面与 UAC 权限提升弹窗**远控；用户登录后的托盘程序自动切换为连接确认、一键断开与控制端界面。
- **多显示器识别与会话内实时切屏**：macOS 与 Windows 被控端自动上报显示器列表（分辨率、主副屏标识），控制端（桌面与移动端）可在会话进行中随时通过 `PATCH /v1/sessions/:id/display` 实时切换远端屏幕。
- **双向剪贴板同步与 SHA-256 安全文件传输（DLP 策略管控）**：仅限当前活跃会话的参与双方读写剪贴板（`GET/POST /v1/sessions/:id/clipboard`）与流式收发文件（`GET/POST /v1/sessions/:id/files`，强制文件名安全净化、端到端 SHA-256 校验与 `session.file-transfer` 审计留痕，会话结束立即清理中转文件）。组织管理员可在「组织设置」独立开关 `allowClipboard`、`allowFileTransfer` 并配置单文件上限 `maxFileTransferMb`（1–102400 MB，大文件走断点续传）。
- **移动端远控工作台（`/mobile` PWA）**：手机与平板浏览器打开 `/mobile`（可添加到主屏幕），使用成员账号登录后自动签发个人移动控制端身份（`POST /v1/me/mobile-controller`），支持授权设备直连、9 位设备码连接、远端切屏、双向剪贴板、文件上传下载及一键唤起 Moonlight 画面。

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

Desk Remote 会在该实例发布根据设备分配生成的网络访问规则，现有规则会被覆盖。两端自动申请一次性入网凭据，使用 Tailscale 建立加密连接。网络允许时直连，无法直连时使用 Headscale 配置的 DERP。两台电脑都只需出站连接。建议沿用 Headscale 的默认 Tailscale IPv4 地址段。

### 多 Pod 高可用、Headscale 分片、监控与异地备份（k3s `cn` / `global`）

- **实时推送（SSE + 自动降级轮询）**：被控端与控制端分别通过 `GET /v1/host/events` 与 `GET /v1/controller/events?lease=...` 订阅实时配对、本机确认与一键断开推送；多 Pod 经 Redis Pub/Sub 跨节点扇出，代理缓冲或断线时客户端自动回退到 HTTP 轮询。
- **Headscale 多分片隔离**：通过 `DESK_HEADSCALE_SHARDS` 配置多个 Headscale 控制面分片，平台接口 `GET /v1/platform/network-shards` 查看分片容量，创建或更新组织时用 `networkShard` 把大客户隔离到专属分片。
- **k3s 多 Pod 零停机部署与实机一键引导（`cn` 境内跨境机房物理机 / `global` 海外云主机）**：
  详见实机上线手册 [`docs/production-golive-cn-global.md`](docs/production-golive-cn-global.md)。
  ```sh
  # 1) 一键生成高强度随机密钥、Headscale 数据库策略与自建 DERP 配置并引导 k3s（cn 区自动启用国内 k3s 镜像源）：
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

  # 2) 上线冒烟与多租户高并发压测验收（在隔离临时组织内压测心跳/SSE/切屏/剪贴板/文件传输，结束后自动清理）：
  set -a && source local/k3s-cn/credentials.env && set +a
  node scripts/loadtest-hosted.mjs --url "$DESK_PUBLIC_URL" --admin-key "$DESK_ADMIN_KEY" --metrics-token "$DESK_METRICS_TOKEN" --devices 100 --sessions 30
  ```
  包含自建鉴权 DERP（`-verify-clients`）、`RollingUpdate (maxUnavailable: 0)`、`PodDisruptionBudget`、`/healthz` 与 `/readyz`（同时校验 PostgreSQL 与 Redis），Pod Security（`baseline` 强制 / `restricted` 告警）、默认拒绝入站的 `NetworkPolicy`，以及可选的 Kustomize Component `deploy/k8s/components/monitoring`（`PrometheusRule` 告警规则，需集群已安装 Prometheus Operator CRD；告警依赖的 `GET /metrics` 抓取任务需自行在 Prometheus 中配置并携带 `DESK_METRICS_TOKEN`，本仓库不附带抓取配置）。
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

每个平台只构建并签名一份**不含任何服务器地址或票据**的通用安装包，安装后通过**一键登记链接、MDM / MSI 属性或 JSON 文件**注入登记信息，不会破坏公证与数字签名。部署票据默认仅授予被控身份（`hostOnly: true`），控制端按人员账号登录绑定。

### 1. 构建与签名

**macOS 通用安装包（Developer ID 签名 + Apple 公证）：**

```sh
DESK_CODESIGN_IDENTITY='Developer ID Application: Your Company (TEAMID)' \
DESK_INSTALLER_IDENTITY='Developer ID Installer: Your Company (TEAMID)' \
DESK_NOTARY_PROFILE='desk-notary' \
DESK_VENDOR_DIR="$PWD/local/vendor" \
DESK_PKG_OUTPUT="$PWD/local/Desk Remote.pkg" \
scripts/package-mac.sh
```

（本地开发省略上述签名变量时自动使用临时 ad-hoc 签名。）

**Windows 通用安装包（EV 代码签名 + WiX v5 MSI）：**

```sh
DESK_CERT_SHA1='<EV 证书指纹>' \
DESK_BUILD_MSI=1 \
scripts/build-windows.sh
```

产出通用单文件 `Desk Remote 0.7.0 Windows x64.exe` 与安装到 `Program Files\Desk Remote` 的企业安装包 `DeskRemote-0.7.0-x64.msi`（安装时自动配置 `DeskRemoteNetwork` 系统服务与组网防火墙规则，普通员工启动无需管理员弹窗）。

### 2. 三种运行时登记方式

1. **一键登记链接 / 二维码（≤ 3 步）**：在管理后台「设备管理 → 生成登记链接」生成 `deskremote://enroll?server=...&ticket=...&mode=deploy` 链接发给员工；安装客户端后点击链接（或粘贴到客户端），自动完成被控登记。
2. **企业批量静默部署**：
   - **Windows MSI / 组策略**：
     ```powershell
     msiexec /i DeskRemote-0.7.0-x64.msi SERVER="https://desk.example.cn" TICKET="<批量票据>" MODE="deploy" /qn
     ```
     或写入注册表 `HKLM\SOFTWARE\Policies\DeskRemote`（`Server`、`Ticket`、`Mode`、`UpdateUrl`、`DisableAutoUpdate`）。
   - **macOS MDM**：下发配置描述文件 `com.deskremote`（写入 `/Library/Managed Preferences/com.deskremote.plist` 的 `Server`、`Ticket`、`Mode`、`UpdateURL`、`DisableAutoUpdate`），安装 `.pkg` 时自动完成登记。
3. **JSON 配置文件导入**（保留兼容）：从后台下载 `.json` 文件，在客户端导入或运行 `scripts/install-agent.sh "/path/to/Desk Enrollment.json"`。

（旧版把单次部署票据打进包内的试点脚本 `scripts/build-preauthorized-mac.sh` 仍保留兼容，正式分发请改用 `scripts/package-mac.sh`。）

普通客户端也保留申请注册和配置导入：

1. 在被控 Mac 打开 `Desk Remote.app`，点「注册本机」。应用使用预设或已保存的管理地址立即提交申请，设备身份由 Mac 生成并保存，申请有效期十分钟。地址错误时可在「高级设置」修改，随后点「重试注册」。
2. 网页后台会带入审批码。管理员登录后点「查看注册申请」，核对设备名称和 ID，再点「批准注册」。客户端会自动完成注册并设置登录后启动心跳。管理员与被控 Mac 分开时，可把审批码交给管理员在自己的网页后台批准。
3. Web 后台刷新后可见设备 ID、注册时间、最近心跳和私网地址。如果设备还没加入 Tailscale，会显示「等待组网」。已加入时代理自动读取其 IPv4 地址，地址变化随心跳更新，设备 ID 保持不变。

也可以由管理员在 Web 后台下载一次性配置，然后在 Mac 上点「导入注册配置」。每份配置有效期一小时，可绑定一台 Mac。文件导入支持命令行，局域网试点可显式提供私网 IPv4：

```sh
# 自动检测 Tailscale 地址
scripts/install-agent.sh "/path/to/Desk Enrollment.json"

# 可选，仅局域网且不用 Tailscale 时指定可达地址
DESK_ADDRESS=192.168.1.30 scripts/install-agent.sh "/path/to/Desk Enrollment.json"
```

### 分发免填写的客户端

本机试点的默认地址是 `http://127.0.0.1:8787`。分发给其他 Mac 时，由管理员在构建客户端时预设设备能访问的 HTTPS 地址，再复制生成的应用：

```sh
DESK_DEFAULT_SERVER='https://desk.example.org' scripts/build-mac.sh
```

需要被控 Mac 首次打开应用就提交申请时，可再设 `DESK_ENROLL_ON_LAUNCH=1`。该开关适用于分发给被控 Mac 的构建。双击打开应用后即可发起请求，网页批准后启动心跳。部署包只包含服务地址，无需携带管理员密钥。

## 分配控制端

通用包自动创建本机对应的控制端记录。网页后台为这条记录选择允许连接的 Mac。使用同一份安装包的 Mac 可以发起连接，也可以接受已授权的连接。首次接收远控时按系统提示授予录屏和辅助功能权限。

以下流程适用于旧版或未预置安装票据的客户端。

**从客户端开始。** 在 Desk Remote 的「连接设置」里填管理地址，点「创建控制端密钥」。应用会打开网页后台并带入八位审批码。管理员登录后点「查看申请」，核对终端名称并批准。客户端会检测到批准，自动连接，并把密钥保存在该 Mac 的本地文件 `~/Library/Application Support/DeskRemote/controller.json` 中（仅本人可读写，不使用钥匙串）。申请有效期十分钟。

**从网页后台开始。** 点「创建控制端」，再点「下载控制端配置」。在指定的控制端应用里点「导入控制端配置」，选择下载的文件即可连接。该文件包含控制端密钥，只交给对应的操作者。也可以手动输入已有密钥。

两条流程都会在后台产生同样的控制端记录。在该控制端名称下勾选需要访问的 Mac，点击「保存」。设备分配会随客户端刷新生效，密钥也可在后台独立暂停。管理员密钥用于网页审批，控制端应用保存自己的密钥。

旧试点版的 `DESK_OPERATOR_KEY` 已由后台签发的独立控制端密钥替代。已有设备注册记录保留，可直接分配给新建的控制端。

## 按设备码连接

每台 Mac 显示固定的 9 位设备码，设备码在同一个协调服务内唯一。打开被控 Mac 的「连接密码」，或在网页后台点对应设备的「查看」，可生成并复制新密码。密码只在生成时显示，重新生成会替换旧密码，并撤销旧密码会话的网络授权。

控制端点「按设备码连接」，填写设备码和密码。使用此入口的控制端仍需登记到同一部署。协调服务为这次连接发放临时的网络权限，结束或超时后撤回。这条流程需要启用 Headscale。

## 一台 Mac 和一台 Windows 的双机测试

Windows 支持 Windows 10/11 x64。打开 Desk Remote 的单文件 EXE 即可发起和接收连接，首次启动时会配置内置组网和串流组件。当前 Windows 试用版在用户登录且窗口保持运行时提供被控服务。从设备列表或用 9 位码和连接密码可连接另一端。

### 同一局域网

Mac 同时运行 Desk Remote 后台和 Headscale，无需第三台设备。准备 [Headscale v0.29.8](https://github.com/juanfont/headscale/releases/tag/v0.29.8) 的 Mac 可执行文件。如果原本在运行本机后台，先停止该进程。Mac 和 Windows 准备好连接同一个 Wi-Fi 或有线局域网后，从项目目录运行：

```sh
scripts/start-lan-pilot.sh
```

如果网卡为其他名称，把 Mac 的局域网 IP 作为第一个参数。脚本使用 `DATABASE_URL`（默认本机 Docker PostgreSQL）和原管理员密钥，保持 `127.0.0.1:8787` 供已登记的 Mac 使用，并提供 `https://<Mac 局域网 IP>:8843/admin` 给另一台机器。保持终端运行。若系统询问，允许 Headscale 和 Node 接收局域网连接。

1. 安装 Mac 0.5.4 或更新版通用安装包。后台组网和串流组件都在包内。预置了当前局域网试点证书的版本只在 Desk Remote 后台服务内信任该证书。首次接收远控时允许录屏和辅助功能权限。
2. 将 Windows 0.5.4 或更新版单文件 EXE 传到另一台电脑并双击。首次按 Desk Remote 引导确认系统授权，程序会安装自己的 Windows 后台组网服务、配置仅组网地址可访问的串流端口，并沿用本机已登记的身份或按内置配置登记。
3. 先在任一被控端生成连接密码，另一端用其 9 位码连接，再交换方向。第一次建议选 1080p 60 FPS，双向通过后再切换到 4K 60 FPS。

通用 Windows 构建可在 HTTPS 管理后台下载并导入跨平台登记配置，也可在构建时通过 `DESK_WINDOWS_PROFILE` 预置。运行 `DESK_DOTNET=/path/to/dotnet scripts/build-windows.sh` 生成单文件 EXE。构建脚本读取 `local/windows-vendor` 中经过 SHA-256 校验的 Sunshine、Moonlight，以及由 `scripts/build-desktop-network.sh windows` 生成的独立后台组网文件和 Wintun 驱动。局域网试点分别通过 `DESK_NETWORK_CA` 给后台组网服务预置 CA，以及通过 `DESK_WINDOWS_CA` 给 Windows 客户端预置同一 CA。跨国测试使用正式对两台电脑可达的 HTTPS 后台及 Headscale，局域网 IP 会随网络变化。旧试点如果曾把 CA 加入系统证书库，可在试点结束后手动移除。

## 构建和测试

原生应用需要 macOS 14+ 和 Swift 6 工具链。生成应用与代理：

```sh
scripts/build-mac.sh
```

构建产物为 `local/Desk Remote.app` 和 `local/desk-agent`。启用自动组网后，代理配置并启动 Sunshine，控制端调用 Moonlight 配对和播放。旧版试点环境仍可沿用已配置的 Tailscale、Sunshine 和预配对 Moonlight。

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
npm test --prefix server
node scripts/smoke-agent.mjs ./local/desk-agent
```

后两项使用本机回环地址和 PostgreSQL（`DESK_TEST_DATABASE_URL` / `DATABASE_URL`，默认 `postgres://desk:desk@127.0.0.1:5432/desk`），每个测试创建并删除独立的临时数据库，账号需要 `CREATEDB` 权限。代理集成测试需要空闲的本机 47989 端口来模拟 Sunshine。修改接口后运行 `npm run openapi --prefix server` 更新 `server/openapi.json`。

### macOS 反复弹出钥匙串密码框

当前版本的 macOS 客户端不读写钥匙串，不会弹出"想要使用钥匙串中的 DeskRemote.Controller"。如果仍然看到这个弹窗，说明正在运行旧版本（1.0 早期构建）：

1. 打开 Desk Remote，查看标题旁的版本号。从 `scripts/build-mac.sh` 构建的应用会在括号里显示构建提交，例如 `v1.0.0 (d5a37b7)`。没有显示提交号，或提交号不是最新的，就说明运行的是旧版本。
2. 查找并删除旧的应用副本，只保留新构建的那个：
   ```bash
   mdfind "kMDItemCFBundleIdentifier == 'com.deskremote.app'"
   ```
3. 删除旧版本留下的钥匙串项。删除时可能需要最后输入一次登录密码，之后不会再出现：
   ```bash
   security delete-generic-password -s DeskRemote.Controller -a operator
   ```

`scripts/build-mac.sh` 在构建时会检查产物，如果其中仍引用这个旧钥匙串项，构建会直接失败。

## 试点范围

启用 Headscale 后，Web 后台的分配和暂停同步到组网规则。视频在 Moonlight 窗口中播放。正式发行签名和公证、自动重连及跨国 4K60 仍需实机验收。
