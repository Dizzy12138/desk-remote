#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

lan_ip="${1:-$(/usr/sbin/ipconfig getifaddr en0 || true)}"
if [[ ! "$lan_ip" =~ ^(10\.[0-9]{1,3}|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]{1,3}\.[0-9]{1,3}$ ]] ||
   ! /sbin/ifconfig | awk -v ip="$lan_ip" '$1 == "inet" && $2 == ip { found = 1 } END { exit !found }'; then
    printf '%s\n' '请提供这台 Mac 当前的局域网 IPv4，例如 scripts/start-lan-pilot.sh 192.168.1.20。' >&2
    exit 1
fi

root="${DESK_LAN_DATA:-$PWD/local/lan-pilot}"
mkdir -p "$root" local
root="$(cd "$root" && pwd)"
headscale="${DESK_HEADSCALE_BINARY:-$PWD/local/headscale/headscale_0.29.8_darwin_arm64}"
if [[ ! -x "$headscale" ]]; then
    printf '%s\n' '请准备 Headscale v0.29.8，并通过 DESK_HEADSCALE_BINARY 指定可执行文件。' >&2
    exit 1
fi
for port in 8787 8843 8443; do
    if lsof -nP -iTCP:"$port" -sTCP:LISTEN -t >/dev/null; then
        printf '端口 %s 已占用。请退出旧 Desk Remote 后台或测试服务。\n' "$port" >&2
        exit 1
    fi
done

# The pilot certificates are short-lived (30 days): re-issue them when they are about to expire instead of letting
# a long-running pilot fail TLS one month later. A new CA has to be trusted again on the client machines.
ca_cert="$root/Desk Remote 试点 CA.cer"
expiring() { [[ ! -s "$1" ]] || ! openssl x509 -checkend 86400 -noout -in "$1" >/dev/null 2>&1; }
if expiring "$ca_cert"; then
    if [[ -s "$ca_cert" ]]; then
        printf '%s\n' '试点 CA 证书即将过期，已重新签发；请在 Windows / Mac 客户端重新信任新的 CA 证书。' >&2
    fi
    rm -f "$root/server.pem"
    openssl req -new -newkey rsa:3072 -nodes -x509 -sha256 -days 30 \
        -subj '/CN=Desk Remote LAN Pilot' -addext 'basicConstraints=critical,CA:TRUE' \
        -addext 'keyUsage=critical,keyCertSign,cRLSign' \
        -keyout "$root/ca.key" -out "$root/Desk Remote 试点 CA.cer"
fi
if [[ "$(cat "$root/cert-ip" 2>/dev/null || true)" != "$lan_ip" ]] || expiring "$root/server.pem"; then
    openssl req -new -newkey rsa:2048 -nodes -subj '/CN=Desk Remote LAN' \
        -keyout "$root/server.key" -out "$root/server.csr"
    printf 'subjectAltName=IP:%s\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:FALSE\n' "$lan_ip" > "$root/server.ext"
    openssl x509 -req -sha256 -days 30 -in "$root/server.csr" -CA "$root/Desk Remote 试点 CA.cer" \
        -CAkey "$root/ca.key" -CAcreateserial -extfile "$root/server.ext" -out "$root/server.pem"
    printf '%s\n' "$lan_ip" > "$root/cert-ip"
fi

export DESK_PILOT_DATA="$root" DESK_PILOT_IP="$lan_ip"
node --input-type=module <<'JS'
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
const directory = process.env.DESK_PILOT_DATA;
const ip = process.env.DESK_PILOT_IP;
const config = {
  server_url: `https://${ip}:8443`,
  listen_addr: `${ip}:8443`,
  grpc_listen_addr: '127.0.0.1:50443',
  metrics_listen_addr: '',
  tls_cert_path: join(directory, 'server.pem'),
  tls_key_path: join(directory, 'server.key'),
  noise: { private_key_path: join(directory, 'noise.key') },
  prefixes: { v4: '100.64.0.0/10' },
  derp: {
    urls: [], paths: [join(directory, 'map.yaml')], auto_update_enabled: false,
    server: { enabled: false },
  },
  database: { type: 'sqlite', sqlite: { path: join(directory, 'mesh.sqlite'), write_ahead_log: true } },
  policy: { mode: 'database' },
  dns: { magic_dns: false, override_local_dns: false },
  disable_check_updates: true,
  unix_socket: join(directory, 'mesh.sock'),
  unix_socket_permission: '0600',
};
writeFileSync(join(directory, 'map.yaml'), `regions:
  999:
    regionid: 999
    regioncode: desk-lan
    regionname: Desk Remote LAN
    nodes:
      - name: desk-lan-1
        regionid: 999
        hostname: "${ip}"
        ipv4: "${ip}"
        stunonly: true
        stunport: 3478
`);
writeFileSync(join(directory, 'headscale.json'), JSON.stringify(config));
JS

"$headscale" -c "$root/headscale.json" serve > "$root/headscale.log" 2>&1 &
mesh_pid=$!
DESK_STUN_BIND="$lan_ip" DESK_STUN_PORT=3478 node server/stun.mjs > "$root/stun.log" 2>&1 &
stun_pid=$!
api_pid=
cleanup() {
    if [[ -n "$api_pid" ]]; then kill "$api_pid" 2>/dev/null || true; fi
    kill "$stun_pid" 2>/dev/null || true
    kill "$mesh_pid" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM
mesh_url="https://$lan_ip:8443"
for _ in {1..30}; do
    if curl -fsS --connect-timeout 1 --cacert "$root/Desk Remote 试点 CA.cer" "$mesh_url/health" >/dev/null 2>&1; then break; fi
    kill -0 "$mesh_pid" 2>/dev/null || { tail -15 "$root/headscale.log" >&2; exit 1; }
    sleep 1
done
curl -fsS --cacert "$root/Desk Remote 试点 CA.cer" "$mesh_url/health" >/dev/null
kill -0 "$stun_pid"
if [[ ! -s "$root/headscale.key" ]]; then
    "$headscale" -c "$root/headscale.json" apikeys create --expiration 30d > "$root/headscale.key"
fi
if [[ ! -s local/admin.key ]]; then openssl rand -hex 32 > local/admin.key; fi
DESK_ADMIN_KEY="$(cat local/admin.key)"
export DESK_ADMIN_KEY
export DESK_HEADSCALE_URL="$mesh_url"
DESK_HEADSCALE_API_KEY="$(cat "$root/headscale.key")"
export DESK_HEADSCALE_API_KEY
export DESK_LAN_TLS_BIND="$lan_ip"
export DESK_LAN_TLS_CERT="$root/server.pem"
export DESK_LAN_TLS_KEY="$root/server.key"
export NODE_EXTRA_CA_CERTS="$root/Desk Remote 试点 CA.cer"
printf '跨机后台 https://%s:8843/admin\n仅将此公用证书交给 Windows 使用 %s\n' "$lan_ip" "$NODE_EXTRA_CA_CERTS"
export DATABASE_URL="${DATABASE_URL:-postgres://desk:desk@127.0.0.1:5432/desk}"
(cd server && npm ci --omit=dev --silent)
node server/server.mjs &
api_pid=$!
wait "$api_pid"
