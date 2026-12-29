#!/bin/bash
# Host12 only. An HTTPS reverse proxy handles the public name. No production compose files are used.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
origin=$(python3 -I ../../scripts/desktop-origin.py "${1:?HTTPS origin required}" release)
bind=${2:-127.0.0.1}
case "$bind" in 127.0.0.1|10.0.6.12) ;; *) echo '仅允许本机或 host12 独立私网地址' >&2; exit 1;; esac
case "$origin" in *:44205) echo '禁止占用线上入口' >&2; exit 1;; esac
file="$HOME/.config/desk-rtc2-lab/secrets.env"
mkdir -p "$(dirname "$file")"
if [[ ! -e "$file" ]]; then
  tmp=$(mktemp "$file.XXXXXXXX")
  trap 'rm -f "$tmp"' EXIT
  for key in LAB_DB_PASSWORD LAB_ADMIN_KEY LAB_DATA_KEY; do
    secret=$(openssl rand -hex 32)
    printf '%s=%s\n' "$key" "$secret"
  done >"$tmp"
  ln "$tmp" "$file"
fi
export LAB_ORIGIN="$origin" LAB_BIND="$bind"
# These come from the file only, so that the next start does not lose them. LAB_STUN_URLS is an optional line in it.
unset LAB_DB_PASSWORD LAB_ADMIN_KEY LAB_DATA_KEY LAB_STUN_URLS
compose=(docker compose -p desk-rtc2-lab -f compose.yaml --env-file "$file")
if [[ ${LAB_TLS:-0} == 1 ]]; then
  [[ "$bind" == 127.0.0.1 ]]
  compose+=(-f https.yaml)
fi
"${compose[@]}" config -q
DOCKER_BUILDKIT=0 docker build --pull=false -t desk-rtc2-lab-coordinator:local -f Dockerfile ../..
"${compose[@]}" up --pull never --wait --wait-timeout 180
python3 -I verify.py "http://$bind:28787"
