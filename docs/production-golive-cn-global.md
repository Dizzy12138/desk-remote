# Desk Remote 托管版实机上线操作手册（`cn` 国内跨境机房物理机 k3s + `global` 海外云主机）

本手册面向已确定的生产基础设施拓扑：

- **`cn` 区（中国大陆区）**：部署在国内跨境机房物理机上的 **k3s 单机多 Pod 集群**（默认 3 副本 `desk-api` + PostgreSQL 17 + Redis 7 + Headscale + 自建鉴权 DERP + 每日加密备份推往**境内异地对象存储**，境内客户数据不出境）。
- **`global` 区（海外区）**：部署在香港 / 新加坡 / 日本云主机上的独立 **k3s 集群**（默认 2 副本 `desk-api` + 独立数据库与海外对象存储备份）。

---

## 1. 上线前准备清单（DNS、端口与证书）

### 1.1 域名解析（以 `cn` 区主域 `deskremote.cn` 为例）

| 用途 | 示例记录 | 指向目标 | 备注 |
|---|---|---|---|
| 控制面 / 管理后台 / 移动工作台 | `cn.deskremote.cn` | 国内物理机公网 IP | `cn` 区必须已完成 **ICP 备案** 与公安联网备案 |
| 租户专属子域（可选） | `*.deskremote.cn` | 国内物理机公网 IP | 配合 `--base-domain deskremote.cn` 自动识别租户登录页 |
| Headscale 组网协调面 | `mesh.cn.deskremote.cn` | 国内物理机公网 IP | 需保持 WebSocket / gRPC 长连接不缓冲 |
| 自建鉴权 DERP 中继 | `derp.cn.deskremote.cn` | 国内物理机公网 IP | 需同时放行 TCP `443` 与 UDP `3478` |
| 境内异地备用 DERP（推荐） | `derp2.cn.deskremote.cn` | 国内另一运营商/地域云主机 | 防止单物理机链路抖动，传入 `--extra-derp` |

### 1.2 机房防火墙 / 安全组入站放行最小集合

| 协议 | 端口 | 用途 |
|---|---|---|
| TCP | `80`, `443` | HTTPS 后台、API、SSE 实时推送、Headscale 协调、DERP HTTPS 中继 |
| UDP | `3478` | 自建 DERP STUN 端口（辅助两端 P2P 打洞直连；集群内以 NodePort `3478` + `externalTrafficPolicy: Local` 暴露以保留客户端源 IP，引导脚本会把 k3s NodePort 范围调整为 `3478-32767`） |
| TCP | 运维 SSH 端口 | 建议仅限企业办公网 / 堡垒机源 IP 访问 |

> PostgreSQL（`5432`）、Redis（`6379`，启用 `requirepass` 密码）与 Headscale 管理接口均只在 k3s 集群内部 ClusterIP 暴露，**严禁映射公网端口**。Ingress 只对外发布 Headscale 客户端协调路径（`/ts2021`、`/key`、`/machine`、`/register`、`/noise`、`/health`、`/verify`、`/windows`、`/apple`），**不发布** Headscale 管理 REST API（`/api/*`）与 `/swagger`；`desk-api` 通过集群内地址 `http://desk-headscale:8080` 调用管理 API。命名空间默认拒绝所有入站流量（`NetworkPolicy`），并启用 Pod Security `baseline` 强制 / `restricted` 告警。

### 1.3 TLS 证书

准备覆盖以下域名的 PEM 证书链（`fullchain.pem`）与私钥（`privkey.pem`）：

- `cn.deskremote.cn`（以及泛域名 `*.deskremote.cn`，若启用租户子域）
- `mesh.cn.deskremote.cn`
- `derp.cn.deskremote.cn`

---

## 2. 国内物理机一键引导部署（`cn` 区）

将代码同步到物理机（例如 `/opt/desk-remote`，确保已安装 Node.js 22+；若机房拉取 `ghcr.io` 较慢可加 `--local-image` 使用跨境运维线路或本机直接从 `server/Dockerfile` 构建导入 k3s）：

```bash
cd /opt/desk-remote

# 可先用 --dry-run 预检生成的配置与将要执行的步骤（无需 root）：
scripts/bootstrap-k3s.sh \
  --region cn \
  --domain cn.deskremote.cn \
  --base-domain deskremote.cn \
  --icp "粤ICP备XXXXXXXX号-1" \
  --psb "粤公网安备 XXXXXXXXXXXXXX号" \
  --s3-endpoint "https://cos.ap-guangzhou.myqcloud.com" \
  --s3-uri "s3://desk-remote-backups-cn/postgres" \
  --dry-run

# 确认无误后执行实机一键安装与集群引导：
sudo scripts/bootstrap-k3s.sh \
  --region cn \
  --domain cn.deskremote.cn \
  --base-domain deskremote.cn \
  --tls-cert /etc/ssl/desk/fullchain.pem \
  --tls-key  /etc/ssl/desk/privkey.pem \
  --icp "粤ICP备XXXXXXXX号-1" \
  --psb "粤公网安备 XXXXXXXXXXXXXX号" \
  --mail-webhook-url "https://your-mail-hook.internal/send" \
  --mail-webhook-token "<发信Webhook密钥>" \
  --s3-endpoint "https://cos.ap-guangzhou.myqcloud.com" \
  --s3-uri "s3://desk-remote-backups-cn/postgres" \
  --s3-access-key "<境内对象存储AK>" \
  --s3-secret-key "<境内对象存储SK>" \
  --local-image
```

### 引导脚本自动完成的 7 个步骤

1. **生成生产配置与高强度随机密钥**（[`scripts/render-k3s-config.mjs`](../scripts/render-k3s-config.mjs)）：在 `local/k3s-cn/`（`0700` 目录、`0600` 文件）生成 `DESK_ADMIN_KEY`、`DESK_DATA_KEY`、`POSTGRES_PASSWORD`、`REDIS_PASSWORD`、`DESK_METRICS_TOKEN`、`DESK_BILLING_WEBHOOK_SECRET`、`DESK_BACKUP_PASSPHRASE`，以及关闭公共 DERP、强制 `policy.mode: database` 的 `headscale-config.yaml`。重复执行会**自动保留已有密钥**，不会误轮换加密主密钥；对象存储 AK/SK、发信 Webhook 令牌、ICP/公安备案号、`--base-domain` 等运维传入值同样写入 `credentials.env` 并在重复执行时自动沿用（也可用 `DESK_S3_ACCESS_KEY`、`DESK_S3_SECRET_KEY`、`DESK_MAIL_WEBHOOK_TOKEN` 等环境变量传入，避免出现在 shell 历史中）。
2. **调优物理机内核参数**：写入 `/etc/sysctl.d/90-desk-remote.conf`（放大 UDP Socket 缓冲区提升串流与打洞吞吐、放大 `inotify` 与文件描述符上限支撑多 Pod SSE 长连接、开启 `vm.overcommit_memory=1` 保障 Redis 持久化）。
3. **安装 k3s**：固定安装版本 `v1.31.4+k3s1`（可用环境变量 `INSTALL_K3S_VERSION` 覆盖），安装脚本先下载到临时文件校验后再执行（不使用 `curl | sh`）；`--region cn` 自动启用 Rancher 国内镜像源（`INSTALL_K3S_MIRROR=cn`），kubeconfig 权限收紧为 `0600`。
4. **构建并导入服务端镜像**（`--local-image` 时）：直接本机打包 `desk-remote-server:1.0.0` 并导入 k3s `containerd`。
5. **下发 TLS 证书与全部工作负载**：部署 PostgreSQL、Redis、Headscale、自建 DERP（带 `tailscaled` 鉴权边车）、3 副本 `desk-api` 及每日异地加密备份 `CronJob`。
6. **自动完成 Headscale 密钥握手与 DERP `-verify-clients` 鉴权绑定**：首次启动自动在 `desk-headscale` 内签发 API Key 回写 `Secret/desk-secrets`，并签发一枚可复用、带 `tag:desk-derp` 标签的预授权密钥写入 `desk-secrets`（`DERP_TS_AUTHKEY`），`desk-derp` 的 `tailscaled` 边车以此加入 `desk-infra` 组网身份，节点状态持久化在 `Secret/desk-derp-tailscale-state` 中，Pod 重启无需重新登录；登录失败会直接中止引导脚本，防止外部未授权节点盗用中继带宽。
7. **等待 3 副本滚动就绪**并输出核心凭据路径 `local/k3s-cn/credentials.env`。

> **重要**：引导完成后，请立即将 `local/k3s-cn/credentials.env`（尤其是 `DESK_DATA_KEY` 与 `DESK_BACKUP_PASSPHRASE`）离线备份到企业密码管理器！
>
> **备份加密**：推荐使用 `age` 公钥加密——在离线环境执行 `age-keygen -o backup-key.txt`，将输出的公钥通过 `--backup-age-recipient age1...` 传入，私钥只保存在离线密码库；未配置 age 时回退到已弃用的 `DESK_BACKUP_PASSPHRASE` 口令加密，两者都未配置时备份任务拒绝上传对象存储。`desk-headscale-backup` CronJob 每日同时备份 Headscale 的 `db.sqlite` 与 `noise_private.key`。
>
> **从旧版本升级**：Headscale 现以非 root（UID `65532`）运行，若数据卷由旧版（root）写入，请在升级前一次性将卷内文件属主改为 `65532:65532`。

---

## 3. 海外区云主机部署（`global` 区）

在海外云主机上执行同一套脚本，仅切换 `--region global` 与海外域名/对象存储桶，与 `cn` 区物理隔离：

```bash
cd /opt/desk-remote
sudo scripts/bootstrap-k3s.sh \
  --region global \
  --domain global.deskremote.com \
  --base-domain deskremote.com \
  --tls-cert /etc/ssl/desk/fullchain.pem \
  --tls-key  /etc/ssl/desk/privkey.pem \
  --s3-uri "s3://desk-remote-backups-global/postgres" \
  --s3-access-key "<海外S3_AK>" \
  --s3-secret-key "<海外S3_SK>" \
  --local-image
```

---

## 4. 上线冒烟、并发压测与灾备恢复验收

### 4.1 一键冒烟与多租户并发压测（[`scripts/loadtest-hosted.mjs`](../scripts/loadtest-hosted.mjs)）

引导完成后，在物理机或运维工作站运行实机验收工具（压测在独立临时组织内运行，结束后自动彻底清理压测租户，不污染生产数据）：

```bash
set -a && source local/k3s-cn/credentials.env && set +a

node scripts/loadtest-hosted.mjs \
  --url "$DESK_PUBLIC_URL" \
  --admin-key "$DESK_ADMIN_KEY" \
  --metrics-token "$DESK_METRICS_TOKEN" \
  --devices 100 \
  --sessions 30 \
  --heartbeat-rounds 3 \
  --concurrency 20
```

验收通过标准：
- `/healthz`、`/readyz`（PostgreSQL + Redis）、`/v1/public/status`、`/admin`、`/mobile`、`/status`、`/metrics` 全部返回 `200` 且严格 CSP 头生效；
- `unexpectedErrors === 0`（0 错误率），p95 响应延迟低于阈值（默认 `1200 ms`，同机房内通常 `< 150 ms`）。

### 4.2 手动触发一次异地加密备份与恢复演练

上线对外开放注册前，立即触发一次备份任务验证对象存储连通性与解密恢复：

```bash
kubectl -n desk-remote create job --from=cronjob/desk-postgres-backup desk-backup-initial-verify
kubectl -n desk-remote logs -f job/desk-backup-initial-verify
kubectl -n desk-remote create job --from=cronjob/desk-headscale-backup desk-headscale-backup-initial-verify
kubectl -n desk-remote logs -f job/desk-headscale-backup-initial-verify
```

### 4.3 监控告警接入

在 `local/k3s-<region>/kustomization.yaml` 中加入可选 Component [`deploy/k8s/components/monitoring`](../deploy/k8s/components/monitoring)（`PrometheusRule` 告警规则 + 允许 `monitoring` 命名空间抓取的 NetworkPolicy，需已安装 Prometheus Operator / kube-prometheus-stack），并在 Scrape 配置中携带 `credentials.env` 中的 `DESK_METRICS_TOKEN` Bearer 令牌抓取 `GET /metrics`。
