#!/bin/bash
# Optional macOS integration check. Requires this project's pinned local
# Headscale and Go source cache, plus initdb/pg_ctl and Node on PATH.
# Add --streams to test live TCP/UDP through two isolated userspace nodes.
# --streams-acl-only deliberately leaves accepted host sockets open. It can
# fail with DELAYED > 0 when an old TCP segment is retransmitted on re-grant.
set -euo pipefail
umask 077
[[ $# == 0 || ( $# == 1 && ( "$1" == --streams || "$1" == --streams-acl-only || "$1" == --upgrade ) ) ]] || exit 2
cd "$(dirname "$0")/../../.."
scratch="$(mktemp -d /private/tmp/desk-hs-check.XXXXXXXX)"
cleanup() {
    if [[ -e "$scratch/pg/postmaster.pid" ]]; then pg_ctl -D "$scratch/pg" -m fast -w stop; fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT
env -i PATH="$PATH" HOME="$scratch" TMPDIR="$scratch" LC_ALL=C MODE="${1:-}" /bin/bash -seu <<'INNER'
set -o pipefail
root=$PWD
if [[ "$MODE" == --upgrade ]]; then
  mkdir "$HOME/old"
  git archive 47334e56b6ecaba0cbc0a66c80a41e36d94dbcf9 server/src server/package.json server/migrations |
    tar -xf - -C "$HOME/old"
  ln -s "$root/server/node_modules" "$HOME/old/server/node_modules"
fi
tool="$root/local/go-toolchain"
export GOROOT="$tool/go" GOMODCACHE="$tool/modcache" GOCACHE="$HOME/buildcache"
export GOENV=off GOTOOLCHAIN=local GOWORK=off GOPROXY=off GOSUMDB=off GOTELEMETRY=off
source_dir="$GOMODCACHE/tailscale.com@v1.106.4"
probe=filter
tags=ts_omit_logtail,ts_omit_portmapper,ts_omit_useproxy
if [[ -n "$MODE" ]]; then
  probe=streams
  tags+=,ts_omit_cloud,ts_omit_captiveportal,ts_omit_clientupdate,ts_omit_netlog,ts_omit_syspolicy,ts_omit_portlist,ts_omit_relayserver,ts_omit_osrouter
  ditto "$source_dir" "$HOME/src"
  source_dir="$HOME/src"
  chmod -R u+w "$source_dir"
  python3 server/test/headscale-acl/loopback.py "$source_dir"
fi
(
  cd "$source_dir"
  "$GOROOT/bin/go" build -mod=readonly -p 3 -trimpath -tags "$tags" \
    -o "$HOME/check" "$root/server/test/headscale-acl/$probe.go"
)
initdb -D "$HOME/pg" --locale=C --encoding=UTF8 --auth-host=reject --auth-local=trust -U desk >"$HOME/init.log"
pg_ctl -D "$HOME/pg" -l "$HOME/pg.log" -o "-h '' -p 19631 -k $HOME -F" -w start
node server/test/headscale-acl/check.mjs "$root/local/headscale/headscale_0.29.8_darwin_arm64" "$MODE"
INNER
