#!/bin/bash -p
# shellcheck disable=SC2154 # base, cli and access come from the sourced maintenance helper.
# Runs at every boot. Re-applies the approved accounts' socket access and, when
# the system installer ran at loginwindow (MDM), approves the first account
# that signs in. launchd retries a failed run (no console user yet) every 15 s.
set -euo pipefail
umask 077
helpers=/Library/PrivilegedHelperTools
shared="$helpers/local.deskremote.maintenance"
[[ "$EUID" == 0 && -f "$shared" && ! -L "$shared" && -O "$shared" ]] || exit 1
# shellcheck source=maintenance.sh
source "$shared"
check_paths
for path in "$base" "$base/socket" "$base/state" "$cli" "$base/socket/tailscaled.sock"; do
    [[ ! -L "$path" && -O "$path" ]] || exit 1
done
[[ -S "$base/socket/tailscaled.sock" ]] || exit 1
apply_access
# Approve the first signed-in account only on a fresh unattended install.
# Later accounts need an administrator (installation or 修复组件).
if [[ -s "$base/state/operator.ready" || -s "$access" ]]; then exit 0; fi
grant_console_user
