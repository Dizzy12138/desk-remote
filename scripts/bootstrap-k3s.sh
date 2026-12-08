#!/usr/bin/env bash
# Desk Remote Bare-Metal / Cloud VM One-Click k3s Production Bootstrap
# Supports Mainland China cross-border IDC physical machines (--region cn, automatic domestic k3s mirror)
# and overseas cloud VMs (--region global).
#
# Usage:
#   sudo scripts/bootstrap-k3s.sh \
#     --region cn \
#     --domain cn.deskremote.cn \
#     --tls-cert /etc/ssl/desk/fullchain.pem \
#     --tls-key  /etc/ssl/desk/privkey.pem \
#     [--base-domain deskremote.cn] \
#     [--icp "粤ICP备..."] \
#     [--psb "粤公网安备..."] \
#     [--s3-endpoint "https://cos.ap-guangzhou.myqcloud.com"] \
#     [--s3-uri "s3://desk-backups-cn/postgres"] \
#     [--local-image] \
#     [--dry-run]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REGION="cn"
DOMAIN=""
TLS_CERT=""
TLS_KEY=""
CONFIG_DIR=""
LOCAL_IMAGE=0
SKIP_SYSCTL=0
SKIP_K3S_INSTALL=0
DRY_RUN=0
RENDER_ARGS=()

usage() {
  cat <<'EOF'
用法: sudo scripts/bootstrap-k3s.sh --region <cn|global> --domain <主域名> [选项]

核心选项:
  --region <cn|global>          部署区域（cn 自动启用国内 k3s 镜像源，数据落盘本机）
  --domain <host>               控制面与后台主域名（例如 cn.deskremote.cn）
  --tls-cert <fullchain.pem>    涵盖 <domain> / mesh.<domain> / derp.<domain> 的 TLS 证书链路径
  --tls-key <privkey.pem>       TLS 私钥路径
  --config-dir <dir>            生成的 Kustomize 配置输出目录（默认 local/k3s-<region>）
  --local-image                 在本机直接用 server/Dockerfile 构建镜像并导入 k3s containerd
  --skip-sysctl                 跳过 Linux 内核网络/文件句柄参数调优
  --skip-k3s-install            已安装好 k3s/Kubernetes 时跳过 k3s 安装步骤
  --dry-run                     仅渲染配置并输出将要执行的步骤，不改动宿主机或集群

透传给 render-k3s-config.mjs 的参数:
  --mesh-domain / --derp-domain / --extra-derp / --base-domain / --replicas / --image
  --icp / --psb / --mail-from / --mail-webhook-url / --mail-webhook-token
  --s3-endpoint / --s3-uri / --s3-access-key / --s3-secret-key
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region)
      REGION="$2"
      RENDER_ARGS+=("--region" "$2")
      shift 2
      ;;
    --domain)
      DOMAIN="$2"
      RENDER_ARGS+=("--domain" "$2")
      shift 2
      ;;
    --tls-cert)
      TLS_CERT="$2"
      shift 2
      ;;
    --tls-key)
      TLS_KEY="$2"
      shift 2
      ;;
    --config-dir)
      CONFIG_DIR="$2"
      shift 2
      ;;
    --local-image)
      LOCAL_IMAGE=1
      shift
      ;;
    --skip-sysctl)
      SKIP_SYSCTL=1
      shift
      ;;
    --skip-k3s-install)
      SKIP_K3S_INSTALL=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --derp-insecure-tls)
      RENDER_ARGS+=("$1")
      shift
      ;;
    --mesh-domain|--derp-domain|--extra-derp|--https-port|--stun-port|--derp-ipv4|--base-domain|--replicas|--image|--tls-secret|--icp|--psb|--mail-from|--mail-webhook-url|--mail-webhook-token|--s3-endpoint|--s3-uri|--s3-access-key|--s3-secret-key|--allow-self-signup)
      RENDER_ARGS+=("$1" "$2")
      shift 2
      ;;
    *)
      echo "未知选项: $1（使用 --help 查看说明）" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$DOMAIN" ]]; then
  echo "错误: 必须指定 --domain <主域名>" >&2
  exit 1
fi

if [[ -z "$CONFIG_DIR" ]]; then
  CONFIG_DIR="$REPO_ROOT/local/k3s-$REGION"
fi

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] '
    printf '%q ' "$@"
    printf '\n'
  else
    "$@"
  fi
}

echo "==> [1/7] 渲染 ${REGION} 区 k3s Kustomize 清单与安全密钥 -> ${CONFIG_DIR}"
node "$REPO_ROOT/scripts/render-k3s-config.mjs" "${RENDER_ARGS[@]}" --output "$CONFIG_DIR"

# Validate rendered kustomization syntax when kubectl is present
if command -v kubectl >/dev/null 2>&1; then
  kubectl kustomize "$CONFIG_DIR" >/dev/null
  echo "    Kustomize 清单语法校验通过。"
fi

if [[ "$DRY_RUN" -eq 0 && "$(id -u)" -ne 0 ]]; then
  echo "错误: 实机引导需要 root 权限（请使用 sudo 运行，或加 --dry-run 预检）" >&2
  exit 1
fi

if [[ "$SKIP_SYSCTL" -eq 0 ]]; then
  echo "==> [2/7] 调优物理机 Linux 内核参数（UDP/WireGuard/STUN 缓冲、SSE 连接句柄、Redis 内存策略）"
  SYSCTL_FILE="/etc/sysctl.d/90-desk-remote.conf"
  SYSCTL_CONTENT="# Desk Remote k3s bare-metal production tuning
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
net.core.somaxconn = 4096
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288
fs.file-max = 1048576
vm.overcommit_memory = 1
"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] write $SYSCTL_FILE && sysctl --system"
  else
    printf '%s' "$SYSCTL_CONTENT" > "$SYSCTL_FILE"
    sysctl --system >/dev/null
    # Multi-NIC bare-metal servers often have Netplan source-routing rules (e.g. pref 200 from <host-ip> lookup 200)
    # that lack cni0 routes, causing k3s apiserver replies to Pod CIDR 10.42.0.0/16 to egress out the physical gateway.
    if command -v ip >/dev/null 2>&1; then
      ip rule show | grep -q 'to 10.42.0.0/16 lookup main' || ip rule add pref 100 to 10.42.0.0/16 lookup main
      ip rule show | grep -q 'to 10.43.0.0/16 lookup main' || ip rule add pref 101 to 10.43.0.0/16 lookup main
    fi
  fi
else
  echo "==> [2/7] 已跳过 sysctl 内核调优。"
fi

if [[ "$SKIP_K3S_INSTALL" -eq 0 ]]; then
  echo "==> [3/7] 检查 / 安装单机多 Pod k3s 集群"
  if [[ "$DRY_RUN" -eq 0 ]] && command -v k3s >/dev/null 2>&1 && systemctl is-active --quiet k3s; then
    echo "    检测到 k3s 已在运行，复用当前集群。"
  else
    if [[ "$REGION" == "cn" ]]; then
      echo "    使用国内镜像源安装 k3s（INSTALL_K3S_MIRROR=cn）..."
      if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[dry-run] curl -sfL https://rancher-mirror.rancher.cn/k3s/k3s-install.sh | INSTALL_K3S_MIRROR=cn sh -s - --write-kubeconfig-mode 600"
      else
        curl -sfL https://rancher-mirror.rancher.cn/k3s/k3s-install.sh | INSTALL_K3S_MIRROR=cn sh -s - --write-kubeconfig-mode 600
      fi
    else
      if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[dry-run] curl -sfL https://get.k3s.io | sh -s - --write-kubeconfig-mode 600"
      else
        curl -sfL https://get.k3s.io | sh -s - --write-kubeconfig-mode 600
      fi
    fi
  fi
else
  echo "==> [3/7] 已跳过 k3s 安装。"
fi

KUBECTL=(kubectl)
if [[ "$DRY_RUN" -eq 0 ]] && [[ -x /usr/local/bin/k3s ]] && [[ ! -f "${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}" ]]; then
  KUBECTL=(k3s kubectl)
fi

if [[ "$LOCAL_IMAGE" -eq 1 ]]; then
  IMAGE_TAG="ghcr.io/dizzy12138/desk-remote-server:1.0.0"
  echo "==> [4/7] 在本机构建 ${IMAGE_TAG} 并导入 k3s containerd"
  run_cmd docker build -f "$REPO_ROOT/server/Dockerfile" -t "$IMAGE_TAG" "$REPO_ROOT"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] docker save $IMAGE_TAG | k3s ctr -n k8s.io images import -"
  else
    docker save "$IMAGE_TAG" | k3s ctr -n k8s.io images import -
  fi
else
  echo "==> [4/7] 使用远端容器镜像（如需本机源码构建导入可加 --local-image）。"
fi

echo "==> [5/7] 创建命名空间、TLS 证书并部署 PostgreSQL / Redis / Headscale / DERP / API"
run_cmd "${KUBECTL[@]}" apply -f "$REPO_ROOT/deploy/k8s/base/namespace.yaml"

TLS_SECRET_NAME="desk-${REGION}-tls"
if [[ -n "$TLS_CERT" && -n "$TLS_KEY" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] kubectl -n desk-remote create secret tls $TLS_SECRET_NAME --cert=$TLS_CERT --key=$TLS_KEY --dry-run=client -o yaml | kubectl apply -f -"
  else
    "${KUBECTL[@]}" -n desk-remote create secret tls "$TLS_SECRET_NAME" \
      --cert="$TLS_CERT" --key="$TLS_KEY" --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -
  fi
else
  echo "    提示: 未传入 --tls-cert / --tls-key；请确认集群中已存在 Secret/${TLS_SECRET_NAME} 或由 cert-manager 自动签发。"
fi

run_cmd "${KUBECTL[@]}" apply -k "$CONFIG_DIR"

echo "==> [6/7] 自动初始化 Headscale API 密钥与自建鉴权 DERP 节点入网"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] kubectl -n desk-remote rollout status statefulset/desk-postgres statefulset/desk-redis statefulset/desk-headscale --timeout=180s"
  echo "[dry-run] 自动签发 Headscale API Key 写入 Secret/desk-secrets 并重启 deployment/desk-api"
  echo "[dry-run] 自动将 deployment/desk-derp 的 tailscaled sidecar 接入 Headscale 以启用 -verify-clients 鉴权"
else
  "${KUBECTL[@]}" -n desk-remote rollout status statefulset/desk-postgres --timeout=180s
  "${KUBECTL[@]}" -n desk-remote rollout status statefulset/desk-redis --timeout=180s
  "${KUBECTL[@]}" -n desk-remote rollout status statefulset/desk-headscale --timeout=180s

  # Auto-mint Headscale API key on first bootstrap if still set to placeholder
  if grep -q "PENDING_HEADSCALE_BOOTSTRAP" "$CONFIG_DIR/credentials.env"; then
    HS_KEY="$("${KUBECTL[@]}" -n desk-remote exec statefulset/desk-headscale -- headscale apikeys create --expiration 365d | tail -n 1 | tr -d '\r\n ')"
    if [[ -n "$HS_KEY" ]]; then
      node "$REPO_ROOT/scripts/render-k3s-config.mjs" "${RENDER_ARGS[@]}" --headscale-api-key "$HS_KEY" --output "$CONFIG_DIR" >/dev/null
      "${KUBECTL[@]}" apply -f "$CONFIG_DIR/desk-secrets.yaml"
      "${KUBECTL[@]}" -n desk-remote rollout restart deployment/desk-api
      echo "    已自动签发 Headscale API Key 并同步至 desk-secrets。"
    fi
  fi

  # Ensure DERP verify-clients sidecar is joined to Headscale under system user 'desk-infra'
  "${KUBECTL[@]}" -n desk-remote rollout status deployment/desk-derp --timeout=180s
  "${KUBECTL[@]}" -n desk-remote exec statefulset/desk-headscale -- headscale users create desk-infra >/dev/null 2>&1 || true
  DERP_PREAUTH="$("${KUBECTL[@]}" -n desk-remote exec statefulset/desk-headscale -- headscale preauthkeys create --user desk-infra --expiration 24h 2>/dev/null | tail -n 1 | tr -d '\r\n ' || true)"
  if [[ -z "$DERP_PREAUTH" ]]; then
    INFRA_USER_ID="$("${KUBECTL[@]}" -n desk-remote exec statefulset/desk-headscale -- headscale users list -o json | node -e '
      let s = ""; process.stdin.on("data", d => s += d); process.stdin.on("end", () => {
        const list = JSON.parse(s || "[]");
        const u = list.find(x => x.name === "desk-infra");
        if (u && u.id !== undefined) process.stdout.write(String(u.id));
      });
    ')"
    if [[ -n "$INFRA_USER_ID" ]]; then
      DERP_PREAUTH="$("${KUBECTL[@]}" -n desk-remote exec statefulset/desk-headscale -- headscale preauthkeys create --user "$INFRA_USER_ID" --expiration 24h | tail -n 1 | tr -d '\r\n ')"
    fi
  fi
  if [[ -n "$DERP_PREAUTH" ]]; then
    "${KUBECTL[@]}" -n desk-remote exec deployment/desk-derp -c tailscaled -- \
      tailscale --socket=/var/run/tailscale/tailscaled.sock up \
      --login-server="http://desk-headscale.desk-remote.svc.cluster.local:8080" \
      --authkey="$DERP_PREAUTH" --hostname="desk-derp-${REGION}" --accept-dns=false >/dev/null 2>&1 || true
    echo "    自建 DERP (-verify-clients) 节点已完成组网鉴权绑定。"
  fi
fi

echo "==> [7/7] 等待 desk-api 多副本滚动就绪并输出验收信息"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] kubectl -n desk-remote rollout status deployment/desk-api --timeout=180s"
else
  "${KUBECTL[@]}" -n desk-remote rollout status deployment/desk-api --timeout=180s
  "${KUBECTL[@]}" -n desk-remote get pods -o wide
fi

cat <<EOF

========================================================================
Desk Remote (${REGION}) k3s 集群引导完成！
凭据文件（0600 权限，请立即备份至密码库并妥善保管）:
  ${CONFIG_DIR}/credentials.env

上线后实机冒烟与并发压测验收命令:
  set -a && source "${CONFIG_DIR}/credentials.env" && set +a
  node "${REPO_ROOT}/scripts/loadtest-hosted.mjs" --url "https://${DOMAIN}" --admin-key "\$DESK_ADMIN_KEY" --devices 50 --sessions 20
========================================================================
EOF
