#!/bin/bash
# Two separate processes. Only the sender's own animated window is captured.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
export DESK_LAB_PORT=29878
d=$(mktemp -d "$PWD/.build/benchmark.XXXXXXXX")
echo "$d"
openssl rand 32 >"$d/secret"
trap 'unlink "$d/secret"; if [[ -n ${pid:-} ]]; then kill "$pid" 2>/dev/null || true; fi' EXIT
for ((i=1;i<=${1:-1};i++)); do
 args=(--binary "${DESK_RTC_TEST_HELPER:-.build/release/DeskRTC}" --key "$d/secret" --seconds "${2:-30}")
 python3 pair.py window --listen "${args[@]}" >"$d/send-$i.log" 2>&1 &
 pid=$!
 python3 pair.py view "${args[@]}" >"$d/view-$i.log" 2>&1
 wait "$pid"
 pid=
done
python3 compare.py "$d"/view-*.log
