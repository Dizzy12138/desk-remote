#!/bin/bash
# Two fresh userspace nodes. No system VPN, existing user profile, or production API.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mesh="${DESK_TEST_HEADSCALE:-$PWD/local/headscale/headscale_0.29.8_darwin_arm64}"
net="${DESK_MAC_NETWORK_DIR:-$PWD/local/direct-mac}"
work="$(mktemp -d /private/tmp/desk-mesh.XXXXXX)"
pids=()
cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait || true
    rm -rf "$work"
}
trap cleanup EXIT
export HOME="$work"
export DESK_STUN_PORT=18526
export DESK_STUN_BIND=127.0.0.1
export TEST_ROOT="$work"
export NO_PROXY=127.0.0.1,localhost
node --input-type=module <<'JS'
import { writeFileSync } from 'node:fs';
const dir = process.env.TEST_ROOT;
writeFileSync(dir+'/map.yaml', JSON.stringify({regions:{901:{
  regionid:901,regioncode:'desk-test',regionname:'Discovery',
  nodes:[{name:'desk-test-1',regionid:901,hostname:'127.0.0.1',ipv4:'127.0.0.1',stunonly:true,stunport:18526}],
}}}).replace('"901":', '901: '));
writeFileSync(dir+'/config.json', JSON.stringify({
  server_url:'http://127.0.0.1:18525',listen_addr:'127.0.0.1:18525',metrics_listen_addr:'',
  grpc_listen_addr:'127.0.0.1:18527',disable_check_updates:true,
  noise:{private_key_path:dir+'/noise.key'},prefixes:{v4:'100.64.0.0/10'},
  derp:{server:{enabled:false},urls:[],paths:[dir+'/map.yaml'],auto_update_enabled:false},
  database:{type:'sqlite',sqlite:{path:dir+'/mesh.sqlite'}},
  policy:{mode:'database'},dns:{magic_dns:false,override_local_dns:false},
  unix_socket:dir+'/mesh.sock',unix_socket_permission:'0600'
}));
JS
hs() { "$mesh" -c "$work/config.json" "$@"; }
cli() { local name="$1"; shift; "$net/tailscale" --socket="$work/$name.sock" "$@"; }
node server/stun.mjs > "$work/stun.log" 2>&1 &
pids+=("$!")
"$mesh" -c "$work/config.json" serve > "$work/headscale.log" 2>&1 &
pids+=("$!")
for _ in {1..60}; do
    if ! kill -0 "${pids[1]}" 2>/dev/null; then break; fi
    if [[ -S "$work/mesh.sock" ]] && curl -fsS --connect-timeout 1 http://127.0.0.1:18525/health >/dev/null 2>&1; then break; fi
    sleep 0.2
done
for pid in "${pids[@]}"; do
    if ! kill -0 "$pid" 2>/dev/null; then
        tail -6 "$work/headscale.log" "$work/stun.log"
        exit 1
    fi
done
user_id="$(hs users create desk-test -o json | node -pe 'JSON.parse(fs.readFileSync(0)).id')"
# The production v0.23 CLI takes a username. Newer versions use a numeric ID.
if [[ "$("$mesh" version)" == v0.23.* ]]; then user_id=desk-test; fi
for name in first second; do
    hs preauthkeys create --user "$user_id" --expiration 2m > "$work/$name.key"
    "$net/tailscaled" --socket="$work/$name.sock" --statedir="$work/$name" --tun=userspace-networking \
        --no-logs-no-support --port=0 > "$work/$name.log" 2>&1 &
    pids+=("$!")
    for _ in {1..60}; do [[ -S "$work/$name.sock" ]] && break; sleep 0.2; done
    cli "$name" up --login-server=http://127.0.0.1:18525 --auth-key="file:$work/$name.key" \
        --hostname="desk-$name" --accept-dns=false --timeout=20s >/dev/null
    cli "$name" status --json --peers=false | node -e '
      const status=JSON.parse(require("fs").readFileSync(0));
      if(status.BackendState!=="Running" || !status.TailscaleIPs.length || status.Self.Relay) process.exit(1);'
    cli "$name" version --daemon --json | node -e '
      const v=JSON.parse(require("fs").readFileSync(0));
      if(!v.long?.endsWith("-deskremote-direct-only") || !v.daemonLong?.endsWith("-deskremote-direct-only"))process.exit(1);'
    echo "$name: Running, no relay"
done
for name in first second; do
    peer=first
    if [[ "$name" == first ]]; then peer=second; fi
    ip="$(cli "$peer" ip -4)"
    for _ in {1..30}; do
        if grep -Fq "$ip" <<<"$(cli "$name" status)"; then break; fi
        sleep 0.25
    done
    result="$(cli "$name" ping --c=5 --timeout=2s "$ip")"
    if ! grep -Eq 'via (\[|[0-9])' <<<"$result" || grep -Eqi 'DERP|relay' <<<"$result"; then
        echo 'No verified direct endpoint.' >&2
        exit 1
    fi
    tsmp="$(cli "$name" ping --tsmp --c=2 --timeout=3s "$ip")"
    grep -q 'pong from' <<<"$tsmp"
    echo "$name -> $peer: direct UDP + encrypted TSMP ok"
done
