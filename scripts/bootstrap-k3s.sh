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
#
# Environment:
#   INSTALL_K3S_VERSION   k3s release to install (default pinned below; override to upgrade deliberately)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REGION="cn"
DOMAIN=""
TLS_CERT=""
TLS_KEY=""
CONFIG_DIR=""
TLS_SECRET=""
K3S_VERSION="${INSTALL_K3S_VERSION:-v1.31.4+k3s1}"
# STUN is exposed through NodePort 3478 (Service desk-derp-stun), so the NodePort range must include it.
K3S_NODE_PORT_RANGE="3478-32767"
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
  --tls-cert <fullchain.pem>    涵盖 <domain> / mesh.<domain> 的 TLS 证书链路径
  --tls-key <privkey.pem>       TLS 私钥路径
  --tls-secret <name>           Ingress TLS Secret 名称（默认 desk-<region>-tls；证书会写入该 Secret）
  --config-dir <dir>            生成的 Kustomize 配置输出目录（默认 local/k3s-<region>）
  --local-image                 在本机直接用 server/Dockerfile 构建镜像并导入 k3s containerd
  --stun-port <端口>             公网 UDP 端口，须映射到运行 desk-stun 的节点 UDP 3478，-1 禁用
  --skip-sysctl                 跳过 Linux 内核网络/文件句柄参数调优
  --skip-k3s-install            已安装好 k3s/Kubernetes 时跳过 k3s 安装步骤
  --dry-run                     仅渲染配置并输出将要执行的步骤，不改动宿主机或集群

透传给 render-k3s-config.mjs 的参数:
  --rtc-stun <stun:主机:端口,…>  2.0 视频直连使用的 STUN（自带的 desk-stun 只服务 1.x 组网）
  --mesh-domain / --stun-domain / --extra-stun / --base-domain / --replicas / --image
  --icp / --psb / --mail-from / --mail-webhook-url / --mail-webhook-token
  --s3-endpoint / --s3-uri / --s3-access-key / --s3-secret-key / --backup-age-recipient
  （对象存储密钥等敏感值也可通过环境变量 DESK_S3_ACCESS_KEY / DESK_S3_SECRET_KEY / DESK_MAIL_WEBHOOK_TOKEN 传入，
   避免出现在 shell 历史中；需配合 sudo -E 或 sudo VAR=... 使用）

环境变量:
  INSTALL_K3S_VERSION           安装的 k3s 版本（默认 v1.31.4+k3s1）
EOF
}

while [[ $# -gt 0 ]]; do
  # Every option except the boolean flags takes a value; fail clearly instead of tripping `set -u` on "$2".
  case "$1" in
    --local-image|--skip-sysctl|--skip-k3s-install|--dry-run|--help|-h|--derp-insecure-tls) ;;
    *)
      if [[ $# -lt 2 ]]; then
        echo "错误: 选项 $1 缺少取值（使用 --help 查看说明）" >&2
        exit 1
      fi
      ;;
  esac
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
    --tls-secret)
      TLS_SECRET="$2"
      RENDER_ARGS+=("$1" "$2")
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
    --image|--mesh-domain|--stun-domain|--extra-stun|--stun-ipv4|--rtc-stun|--derp-domain|--extra-derp|--https-port|--stun-port|--derp-ipv4|--base-domain|--replicas|--icp|--psb|--mail-from|--mail-webhook-url|--mail-webhook-token|--s3-endpoint|--s3-uri|--s3-access-key|--s3-secret-key|--backup-age-recipient|--allow-self-signup)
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
RENDER_RESULT="$(node "$REPO_ROOT/scripts/render-k3s-config.mjs" "${RENDER_ARGS[@]}" --output "$CONFIG_DIR")"
printf '%s\n' "$RENDER_RESULT"
# Use the renderer's final decision, including environment overrides, saved registry
# settings and legacy default-tag upgrades. Do not source the secret-bearing env file.
IMAGE_TAG="$(node -p 'JSON.parse(require("node:fs").readFileSync(0,"utf8")).image' <<<"$RENDER_RESULT")"
STUN_PORT="$(node -p 'JSON.parse(require("node:fs").readFileSync(0,"utf8")).stunPort' <<<"$RENDER_RESULT")"
if [[ "$LOCAL_IMAGE" -eq 1 && "$IMAGE_TAG" == *@* ]]; then
  echo "错误: --local-image 需要可构建的 --image 仓库:标签，不能使用已有的摘要。" >&2
  exit 1
fi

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
      grep -q 'to 10.42.0.0/16 lookup main' <<<"$(ip rule show)" || ip rule add pref 100 to 10.42.0.0/16 lookup main
      grep -q 'to 10.43.0.0/16 lookup main' <<<"$(ip rule show)" || ip rule add pref 101 to 10.43.0.0/16 lookup main
    fi
  fi
else
  echo "==> [2/7] 已跳过 sysctl 内核调优。"
fi

if [[ "$SKIP_K3S_INSTALL" -eq 0 ]]; then
  echo "==> [3/7] 检查 / 安装单机多 Pod k3s 集群（k3s ${K3S_VERSION}）"
  K3S_DROPIN="/etc/rancher/k3s/config.yaml.d/90-desk-remote.yaml"
  K3S_DROPIN_CONTENT="# Managed by desk-remote scripts/bootstrap-k3s.sh
service-node-port-range: \"${K3S_NODE_PORT_RANGE}\"
"
  K3S_DROPIN_CHANGED=0
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] write $K3S_DROPIN (service-node-port-range: ${K3S_NODE_PORT_RANGE})"
  elif [[ ! -f "$K3S_DROPIN" ]] || [[ "$(cat "$K3S_DROPIN")" != "$(printf '%s' "$K3S_DROPIN_CONTENT")" ]]; then
    mkdir -p "$(dirname "$K3S_DROPIN")"
    printf '%s' "$K3S_DROPIN_CONTENT" > "$K3S_DROPIN"
    K3S_DROPIN_CHANGED=1
  fi

  if [[ "$DRY_RUN" -eq 0 ]] && command -v k3s >/dev/null 2>&1 && systemctl is-active --quiet k3s; then
    echo "    检测到 k3s 已在运行，复用当前集群。"
    if [[ "$K3S_DROPIN_CHANGED" -eq 1 ]]; then
      echo "    已更新 NodePort 端口范围（${K3S_NODE_PORT_RANGE}），重启 k3s 使其生效..."
      systemctl restart k3s
    fi
  else
    if [[ "$REGION" == "cn" ]]; then
      K3S_INSTALLER_URL="https://rancher-mirror.rancher.cn/k3s/k3s-install.sh"
      K3S_INSTALL_ENV=(INSTALL_K3S_MIRROR=cn "INSTALL_K3S_VERSION=${K3S_VERSION}")
      echo "    使用国内镜像源安装 k3s（INSTALL_K3S_MIRROR=cn）..."
    else
      K3S_INSTALLER_URL="https://get.k3s.io"
      K3S_INSTALL_ENV=("INSTALL_K3S_VERSION=${K3S_VERSION}")
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
      echo "[dry-run] curl -fsSL --proto =https --tlsv1.2 -o <tmp>/k3s-install.sh ${K3S_INSTALLER_URL}"
      echo "[dry-run] env ${K3S_INSTALL_ENV[*]} sh <tmp>/k3s-install.sh --write-kubeconfig-mode 600"
    else
      # Download to a private temp file first (no curl | sh): a truncated download can never be half-executed.
      K3S_INSTALLER_DIR="$(mktemp -d)"
      trap 'rm -rf "$K3S_INSTALLER_DIR"' EXIT
      curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$K3S_INSTALLER_DIR/k3s-install.sh" "$K3S_INSTALLER_URL"
      if ! grep -q '^#!/bin/sh' <<<"$(head -n 1 "$K3S_INSTALLER_DIR/k3s-install.sh")"; then
        echo "错误: 下载的 k3s 安装脚本格式异常（${K3S_INSTALLER_URL}）" >&2
        exit 1
      fi
      env "${K3S_INSTALL_ENV[@]}" sh "$K3S_INSTALLER_DIR/k3s-install.sh" --write-kubeconfig-mode 600
    fi
  fi
else
  echo "==> [3/7] 已跳过 k3s 安装。"
  echo "    提示: STUN 使用 NodePort 3478，请确认 kube-apiserver 的 --service-node-port-range 包含 3478（例如 ${K3S_NODE_PORT_RANGE}）。"
fi

# A standalone kubectl does not read the k3s admin kubeconfig by itself (under sudo it would look for
# /root/.kube/config); point it there explicitly, and fall back to the kubectl embedded in k3s.
if [[ -z "${KUBECONFIG:-}" && -r /etc/rancher/k3s/k3s.yaml ]]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi
KUBECTL=(kubectl)
if [[ "$DRY_RUN" -eq 0 ]] && ! command -v kubectl >/dev/null 2>&1 && command -v k3s >/dev/null 2>&1; then
  KUBECTL=(k3s kubectl)
fi

if [[ "$LOCAL_IMAGE" -eq 1 ]]; then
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

echo "==> [5/7] 创建命名空间、TLS 证书并部署 PostgreSQL / Redis / Headscale / STUN / API"
run_cmd "${KUBECTL[@]}" apply -f "$REPO_ROOT/deploy/k8s/base/namespace.yaml"

# Old controllers publish permanent ACLs every 30 seconds. Even a healthy
# rolling deployment would let old replicas overwrite a new lease withdrawal.
# Require an explicit maintenance window for the first transition only.
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] 确认不存在旧版常驻授权的 desk-api 副本，拒绝与租约策略混跑。"
else
  prior_spec="$("${KUBECTL[@]}" -n desk-remote get deployment desk-api --ignore-not-found \
    -o 'jsonpath={.spec.replicas}{"/"}{.spec.template.metadata.labels.desk\.remote/session-policy}')"
  prior_pods="$("${KUBECTL[@]}" -n desk-remote get pods \
    -l 'app.kubernetes.io/name=desk-api,desk.remote/session-policy!=leases-v1' \
    --field-selector='status.phase!=Succeeded,status.phase!=Failed' -o name)"
  if [[ -n "$prior_pods" || ( -n "$prior_spec" && "$prior_spec" != 0/* && "$prior_spec" != */leases-v1 ) ]]; then
    echo "错误: 旧版 desk-api 可重写长期网络授权。请先备份，在维护窗口停用旧副本并等待退出，再重新部署。详见 docs/desktop-rollout.md。" >&2
    exit 1
  fi
fi

TLS_SECRET_NAME="${TLS_SECRET:-desk-${REGION}-tls}"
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

# An apply does not prune obsolete workloads. Stop the previous relay before
# switching maps. Keep its state and credentials untouched for rollback.
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] 检查 desk-derp，若存在则缩容至 0。无法确认旧中继已停止时中止部署。"
else
  if ! legacy_relay="$("${KUBECTL[@]}" -n desk-remote get deployment desk-derp --ignore-not-found -o name)"; then
    echo "错误: 无法查询旧版 desk-derp 状态，已停止部署。" >&2
    exit 1
  fi
  if [[ -n "$legacy_relay" ]]; then
    "${KUBECTL[@]}" -n desk-remote scale deployment/desk-derp --replicas=0
    "${KUBECTL[@]}" -n desk-remote rollout status deployment/desk-derp --timeout=180s
  fi
  # Deployment rollout status can succeed while old pods are still terminating.
  # Also catch orphaned relay pods left by a previous manual cleanup.
  legacy_pods="$("${KUBECTL[@]}" -n desk-remote get pods -l app.kubernetes.io/name=desk-derp -o name)"
  if [[ -n "$legacy_pods" ]]; then
    "${KUBECTL[@]}" -n desk-remote wait --for=delete pod -l app.kubernetes.io/name=desk-derp --timeout=180s
  fi
fi
run_cmd "${KUBECTL[@]}" apply -k "$CONFIG_DIR"
# IfNotPresent will not restart unchanged tags after a local import. Restart only
# after apply so a node cannot restart the obsolete API with its previous spec.
if [[ "$LOCAL_IMAGE" -eq 1 ]]; then
  run_cmd "${KUBECTL[@]}" -n desk-remote rollout restart deployment/desk-api
  if [[ "$STUN_PORT" -ne -1 ]]; then
    run_cmd "${KUBECTL[@]}" -n desk-remote rollout restart deployment/desk-stun
  fi
fi
if [[ "$STUN_PORT" -ne -1 ]]; then
  run_cmd "${KUBECTL[@]}" -n desk-remote rollout status deployment/desk-stun --timeout=180s
else
  echo "    已禁用 STUN，desk-stun 副本数为 0。"
fi

echo "==> [6/7] 自动初始化 Headscale API 密钥，仅使用 STUN 探测公网地址"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] kubectl -n desk-remote rollout status statefulset/desk-postgres statefulset/desk-redis statefulset/desk-headscale --timeout=180s"
  echo "[dry-run] 自动签发 Headscale API Key 写入 Secret/desk-secrets 并重启 deployment/desk-api"
else
  "${KUBECTL[@]}" -n desk-remote rollout status statefulset/desk-postgres --timeout=180s
  "${KUBECTL[@]}" -n desk-remote rollout status statefulset/desk-redis --timeout=180s
  "${KUBECTL[@]}" -n desk-remote rollout status statefulset/desk-headscale --timeout=180s

  # Required by the API for authenticated device enrollment.
  hs() { "${KUBECTL[@]}" -n desk-remote exec statefulset/desk-headscale -- headscale "$@"; }
  infra_user_id() {
    hs users list -o json | node -e '
      let s = ""; process.stdin.on("data", d => s += d); process.stdin.on("end", () => {
        const list = JSON.parse(s || "[]");
        const u = list.find(x => x.name === "desk-infra");
        if (u && u.id !== undefined) process.stdout.write(String(u.id));
      });
    '
  }
  INFRA_USER_ID="$(infra_user_id)"
  if [[ -z "$INFRA_USER_ID" ]]; then
    hs users create desk-infra >/dev/null
    INFRA_USER_ID="$(infra_user_id)"
  fi
  if [[ -z "$INFRA_USER_ID" ]]; then
    echo "错误: 无法在 Headscale 中创建系统用户 desk-infra。" >&2
    exit 1
  fi

  # Auto-mint Headscale API key on first bootstrap if still set to placeholder
  if grep -q "PENDING_HEADSCALE_BOOTSTRAP" "$CONFIG_DIR/credentials.env"; then
    HS_KEY="$("${KUBECTL[@]}" -n desk-remote exec statefulset/desk-headscale -- headscale apikeys create --expiration 365d | tail -n 1 | tr -d '\r\n ')"
    if [[ -n "$HS_KEY" ]]; then
      DESK_HEADSCALE_API_KEY="$HS_KEY" node "$REPO_ROOT/scripts/render-k3s-config.mjs" "${RENDER_ARGS[@]}" --output "$CONFIG_DIR" >/dev/null
      "${KUBECTL[@]}" apply -f "$CONFIG_DIR/desk-secrets.yaml"
      "${KUBECTL[@]}" -n desk-remote rollout restart deployment/desk-api
      echo "    已自动签发 Headscale API Key 并同步至 desk-secrets。"
    fi
  fi

fi

echo "==> [7/7] 等待 desk-api 多副本滚动就绪并输出验收信息"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] kubectl -n desk-remote rollout status deployment/desk-api --timeout=180s"
  echo "[dry-run] 核验所有 desk-api 副本均来自支持直连策略的镜像"
else
  "${KUBECTL[@]}" -n desk-remote rollout status deployment/desk-api --timeout=180s
  # A custom registry may have reused a tag. Test every running replica,
  # including its policy publisher and the retired unauthenticated routes.
  api_pods="$("${KUBECTL[@]}" -n desk-remote get pods -l app.kubernetes.io/name=desk-api --field-selector=status.phase=Running -o name)"
  if [[ -z "$api_pods" ]]; then
    echo "错误: 未找到可验证的 desk-api 副本。" >&2
    exit 1
  fi
  while IFS= read -r pod; do
    "${KUBECTL[@]}" -n desk-remote exec -i "$pod" -c api -- node --input-type=module - \
      --url http://127.0.0.1:8787 --service-only < "$REPO_ROOT/server/scripts/check-desktop.mjs"
  done <<<"$api_pods"
  "${KUBECTL[@]}" -n desk-remote get pods -o wide
fi

cat <<EOF

========================================================================
Desk Remote (${REGION}) k3s 集群引导完成！
凭据文件（0600 权限，请立即备份至密码库并妥善保管）:
  ${CONFIG_DIR}/credentials.env

上线后实机冒烟与并发压测验收命令:
  set -a && source "${CONFIG_DIR}/credentials.env" && set +a
  # DESK_ADMIN_KEY / DESK_METRICS_TOKEN are read from the environment (keeps them out of the process list).
  node "${REPO_ROOT}/scripts/loadtest-hosted.mjs" --url "https://${DOMAIN}" --devices 50 --sessions 20
========================================================================
EOF
