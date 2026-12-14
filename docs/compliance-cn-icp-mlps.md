# 中国大陆区（`cn`）合规、跨境机房边界与等保 2.0 技术控制项对照清单

本文档面向 `cn` 区域（部署于国内跨境机房物理机 k3s 集群）的商业上线准备，梳理行政备案事项、数据不出境边界，以及**网络安全等级保护 2.0（二级 / 三级）**与仓库已实现技术控制项的一一映射。

---

## 一、上线前行政资质与备案清单（需运营主体办理）

1. **ICP 网站备案 & 公安联网备案**
   - `cn` 区所有对公网开放 80/443 的域名（如 `cn.desk.example.com`、`mesh.cn.desk.example.com`、`derp.cn.desk.example.com`）均须通过国内机房接入商完成工信部 ICP 备案，并在开通后 30 日内完成全国互联网安全管理服务平台公安联网备案。
   - 备案通过后，在 `cn` 区环境变量中配置：
     ```sh
     DESK_REGION=cn
     DESK_ICP_NUMBER="粤ICP备XXXXXXXX号-1"
     DESK_PSB_NUMBER="粤公网安备 440300XXXXXXXX号"
     ```
     管理后台登录页（`/admin`）与公开服务状态页（`/status`）页脚会自动展示备案号。
2. **增值电信业务经营合规**
   - 向企业客户按订阅/配额收费提供在线 SaaS 协调与中继服务，上线收费前需确认主体持有相应的增值电信业务经营许可证（如 ICP / B25 或国内互联网虚拟专用网/中继相关资质，请结合法务意见确认）。
3. **跨境机房网络与数据驻留边界（《个人信息保护法》/《数据安全法》）**
   - **`cn` 与 `global` 完全物理隔离**：两套独立的 PostgreSQL、Redis、Headscale 与对象存储备份桶，应用层与数据库层无任何跨区同步链路。
   - **跨境线路仅限运维与拉取镜像**：国内跨境机房的合法专线仅用于拉取容器镜像与内部运维，不得将 `cn` 区的数据库备份上传至境外对象存储（`deploy/k8s/overlays/cn/patch-cn.yaml` 已固定指向境内对象存储端点）。

---

## 二、等保 2.0（GB/T 22239-2019）安全通用要求技术落地对照表

| 等保控制域 | 控制点要求 | Desk Remote 已落地实现位置 |
| --- | --- | --- |
| **身份鉴别** | 口令复杂度、防暴力破解锁定、双因素鉴别、加密存储 | 密码最小 10 位校验与 `scrypt` 慢哈希（`server/src/crypto.mjs`）；连续失败 10 次锁定 15 分钟（`server/src/routes/account.mjs`）；支持全员强制 RFC 6238 TOTP 两步验证（`requireTotp`）与企业 OIDC 单点登录（`server/src/routes/oidc.mjs`） |
| **访问控制** | 最小权限原则、五角色分离、权限变更即时生效、会话空闲/绝对超时 | `owner` / `admin` / `operator` / `auditor` / `member` 细粒度 RBAC（`server/src/auth.mjs`）；Web 会话空闲 30 分钟、绝对 12 小时自动失效，状态变更强制校验 CSRF（`x-desk-csrf`）；撤销授权或暂停人员立即终止活跃远控租约并同步 Headscale 策略 |
| **安全审计** | 覆盖所有登录、管理变更、远控连接与跨组织协助，防篡改与可导出留存 | `audit_events` 与 `sessions_history` 表记录操作者、角色、来源 IP、目标对象及结束原因；跨组织协助在双方组织双重记录；支持审计员/管理员按时间范围导出 CSV/JSON（`GET /v1/admin/audit/export`、`GET /v1/admin/sessions/export`）供 SIEM / 日志审计系统归档 ≥ 180 天 |
| **通信保密性与网络隔离** | 传输加密、最小端口暴露、跨组织/被控端本地确认 | 管理面全站 HTTPS + 严格 CSP；数据面基于 WireGuard（Tailscale/Headscale），ACL 仅按活跃授权精确放行串流所需端口，Sunshine 本地管理端口不暴露；自建 DERP 开启 `-verify-clients` 防止未授权节点中继；支持组织强制被控端本机确认（跨组织协助始终强制本机确认）及托盘一键断开 |
| **数据保密性与备份恢复** | 敏感凭据落盘加密、异地加密备份与定期恢复演练 | TOTP 密钥与 OIDC Client Secret 使用 `DESK_DATA_KEY`（AES-256-GCM）加密存储；设备与控制端凭据、一次性票据仅存 SHA-256 摘要；Windows 使用 DPAPI。macOS 桌面端凭据使用 0700 目录与 0600 本地文件，未做应用层加密，仍需评估同用户读取风险；数据库每日定时执行 `scripts/backup-db.sh`（`pg_dump -Fc` + PBKDF2-AES-256 加密 + SHA-256 校验）上传境内异地对象存储，并由 `scripts/restore-db.sh` 验证单事务完整恢复 |
| **高可用与入侵防范** | SSRF 防护、输入 Schema 校验、分布式限流、多副本冗余与监控告警 | 全路由 JSON Schema 严格校验（禁 `coerceTypes`/`removeAdditional`）；OIDC 发现地址内置私网/元数据地址 SSRF 拦截（`assertSafeUrl`）；Redis 全集群限流；k3s 多 Pod 零停机滚动更新 + `/readyz` + Prometheus `/metrics` 与告警规则（`deploy/k8s/components/monitoring/prometheus-alerts.yaml`） |
