#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

source_binary="${DESK_AGENT_BINARY:-$PWD/local/desk-agent}"
support_dir="$HOME/Library/Application Support/DeskRemote"
launch_dir="$HOME/Library/LaunchAgents"
destination="$support_dir/desk-agent"
label="local.deskremote.agent"
plist="$launch_dir/$label.plist"
service="gui/$(id -u)/$label"

if [[ ! -x "$source_binary" ]]; then
    printf '%s\n' '请先运行 scripts/build-mac.sh。' >&2
    exit 1
fi

umask 077
mkdir -p "$support_dir" "$launch_dir"
# The support folder holds agent.json / controller.json with device and controller secrets:
# repair permissions that older builds or restores may have loosened.
chmod 700 "$support_dir"
for secret_file in "$support_dir/agent.json" "$support_dir/controller.json"; do
    if [[ -f "$secret_file" && ! -L "$secret_file" ]]; then
        chmod 600 "$secret_file"
    fi
done
# Copy to a new inode so an existing LaunchAgent can keep serving during the update.
binary_changed=0
if ! cmp -s "$source_binary" "$destination"; then
    install -m 700 "$source_binary" "$destination.new"
    mv -f "$destination.new" "$destination"
    binary_changed=1
fi

if [[ ${1:-} == --finish-registration ]]; then
    "$destination" finish-registration
elif [[ ${1:-} == --url && $# -le 2 ]]; then
    # The one-time enrollment ticket travels in DESK_SETUP_LINK (visible only to this user), not argv.
    DESK_SETUP_LINK="${2:-${DESK_SETUP_LINK:-}}" "$destination" setup-url -
elif [[ ${1:-} == --rebind-url && $# -le 2 ]]; then
    DESK_SETUP_LINK="${2:-${DESK_SETUP_LINK:-}}" "$destination" setup-url --rebind -
elif [[ ${1:-} == --managed ]]; then
    "$destination" setup-managed
elif [[ $# -gt 0 ]]; then
    "$destination" setup "$1"
elif ! "$destination" once; then
    "$destination" enroll
    "$destination" once
fi

temp_plist="$(mktemp "$launch_dir/$label.XXXXXX")"
trap 'rm -f "$temp_plist"' EXIT
/usr/bin/plutil -create xml1 "$temp_plist"
/usr/bin/plutil -insert Label -string "$label" "$temp_plist"
/usr/bin/plutil -insert ProgramArguments -array "$temp_plist"
/usr/bin/plutil -insert ProgramArguments.0 -string "$destination" "$temp_plist"
/usr/bin/plutil -insert ProgramArguments.1 -string run "$temp_plist"
/usr/bin/plutil -insert RunAtLoad -bool YES "$temp_plist"
# Restart only after a crash or transient failure. `desk-agent run` exits 0 when the device is not registered
# or its credential was revoked, so launchd does not hammer the server every few seconds.
/usr/bin/plutil -insert KeepAlive -dictionary "$temp_plist"
/usr/bin/plutil -insert KeepAlive.SuccessfulExit -bool NO "$temp_plist"
/usr/bin/plutil -insert ThrottleInterval -integer 30 "$temp_plist"
/usr/bin/plutil -insert StandardErrorPath -string "$support_dir/agent.log" "$temp_plist"
/usr/bin/plutil -lint -s "$temp_plist"
/bin/launchctl enable "$service" >/dev/null 2>&1 || true
if /bin/launchctl print "$service" >/dev/null 2>&1; then
    if [[ "$binary_changed" == 0 ]] && cmp -s "$temp_plist" "$plist"; then
        /bin/launchctl kickstart -k "$service" >/dev/null 2>&1 || true
        printf '%s\n' '设备心跳已就绪。'
        exit 0
    fi
    /bin/launchctl bootout "$service" >/dev/null 2>&1 || true
fi
mv -f "$temp_plist" "$plist"
if ! /bin/launchctl bootstrap "gui/$(id -u)" "$plist" >/dev/null 2>&1 &&
   ! /bin/launchctl print "$service" >/dev/null 2>&1; then
    printf '%s\n' '无法启动设备心跳服务（launchctl bootstrap 失败），请重新登录后再试。' >&2
    exit 1
fi
/bin/launchctl kickstart -k "$service" >/dev/null 2>&1 || true
printf '%s\n' '设备心跳已设为随用户登录启动。'
