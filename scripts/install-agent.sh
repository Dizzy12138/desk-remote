#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

source_binary="${DESK_AGENT_BINARY:-$PWD/local/desk-agent}"
support_dir="$HOME/Library/Application Support/DeskRemote"
launch_dir="$HOME/Library/LaunchAgents"
destination="$support_dir/desk-agent"
identity="$support_dir/agent.json"
# The installer and its LaunchAgent must always operate on the same per-user identity.
unset DESK_AGENT_USE_KEYCHAIN
if [[ -n "${DESK_AGENT_STATE:-}" && "$DESK_AGENT_STATE" != "$identity" ]]; then
    printf '%s\n' '检测到自定义身份文件路径。请先核对现有设备身份，取消 DESK_AGENT_STATE 后再安装。' >&2
    exit 78
fi
unset DESK_AGENT_STATE
label="local.deskremote.agent"
plist="$launch_dir/$label.plist"
domain="gui/$(id -u)"
service="$domain/$label"

if [[ ! -f "$source_binary" || ! -x "$source_binary" || -L "$source_binary" ]]; then
    printf '%s\n' '请先运行 scripts/build-mac.sh。' >&2
    exit 1
fi

# The 2.0 application runs as its own login item, so that macOS lists the screen permission as "Desk Remote".
executable="$destination"
contents="${source_binary%/Resources/desk-agent}"
if [[ "$source_binary" == /Applications/*.app/Contents/Resources/desk-agent && -x "$contents/MacOS/DeskRTC" &&
      -x "$contents/MacOS/DeskController" ]]; then
    executable="$contents/MacOS/DeskController"
fi

# Check before chmod, copying or launching. A dangling link is not an absent identity.
reject_path() {
    printf '%s\n' "安装路径异常，已保留原文件。请检查文件类型、归属和链接：$1" >&2
    exit 78
}
for folder in "$HOME/Library" "$HOME/Library/Application Support" "$support_dir" "$launch_dir"; do
    [[ ! -L "$folder" && ( ! -e "$folder" || -d "$folder" ) ]] || reject_path "$folder"
done
for file in "$identity" "$support_dir/controller.json" "$support_dir/agent.log" "$destination" "$plist"; do
    [[ ! -L "$file" ]] || reject_path "$file"
    if [[ -e "$file" ]]; then
        [[ -f "$file" && -O "$file" && "$(/usr/bin/stat -f %l "$file")" == 1 ]] || reject_path "$file"
    fi
done

upgrade=0
legacy_environment=0
executable_changed=0
if [[ "${1:-}" == --upgrade-existing ]]; then
    # Never create an identity or a missing startup job during an application upgrade.
    [[ -f "$identity" && -f "$plist" ]] || exit 0
    upgrade=1
    if /usr/bin/plutil -extract EnvironmentVariables.DESK_AGENT_USE_KEYCHAIN xml1 -o - "$plist" >/dev/null 2>&1; then
        legacy_environment=1
    fi
fi
umask 077
mkdir -p "$support_dir" "$launch_dir"
chmod 700 "$support_dir"
for secret_file in "$identity" "$support_dir/controller.json"; do
    if [[ -f "$secret_file" ]]; then chmod 600 "$secret_file"; fi
done
# Upgrades never enroll, enable a login item or require a successful heartbeat.
# Keep the old job alive until both files are staged. Use flags set *before*
# the corresponding operation so TERM between a rename and its return is safe.
agent_enabled() {
    local jobs disabled
    if ! jobs="$(/bin/launchctl print-disabled "$domain" 2>/dev/null)"; then return 2; fi
    jobs="${jobs//[[:space:]]/}"
    if [[ "$jobs" == *"\"$label\"=>disabled"* || "$jobs" == *"\"$label\"=>true"* ]]; then return 1; fi
    disabled="$(/usr/bin/plutil -extract Disabled raw "$plist" 2>/dev/null || true)"
    [[ "$disabled" != true && "$disabled" != 1 ]]
}

loaded() { /bin/launchctl print "$service" >/dev/null 2>&1; }
# bootout returns before launchd has necessarily removed the old label.
# Do not mistake a terminating job for a successful restart or rollback.
wait_for_unload() {
    local attempt
    for ((attempt=0; attempt<50; attempt++)); do
        if ! loaded; then return 0; fi
        /bin/sleep 0.2
    done
    if loaded; then
        printf '%s\n' '原设备心跳服务尚未退出，已停止替换。' >&2
        return 1
    fi
}
bootstrap() { /bin/launchctl bootstrap "$domain" "$plist" >/dev/null 2>&1 && loaded; }

finish_upgrade() {
    local result=$? failed=0
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    if [[ "$committed" != 1 ]]; then
        # A signal can arrive just as bootout returns, before the normal wait.
        if [[ "$stopping" == 1 && "$starting" == 0 && "$result" -ge 128 ]]; then
            wait_for_unload || failed=1
        fi
        if [[ "$starting" == 1 ]] && loaded; then
            /bin/launchctl bootout "$service" >/dev/null 2>&1 && wait_for_unload || failed=1
        fi
        if [[ "$replaced_binary" == 1 ]]; then
            if [[ -f "$backup/old" ]]; then mv -f "$backup/old" "$destination" || failed=1
            else rm -f "$destination" || failed=1
            fi
        fi
        if [[ "$replaced_plist" == 1 ]]; then mv -f "$backup/old.plist" "$plist" || failed=1; fi
        if [[ "$stopping" == 1 && "$failed" == 0 ]] && ! loaded; then
            if agent_enabled; then bootstrap || failed=1
            elif [[ $? != 1 ]]; then failed=1
            fi
        fi
    fi
    if [[ "$failed" != 0 ]]; then
        printf '%s\n' '未能完整恢复原有设备心跳服务。已保留升级备份，请检查登录项后重试。' >&2
        exit 1
    fi
    rm -f "$backup/old" "$backup/old.plist" "$backup/new" "$backup/new.plist"
    rmdir "$backup"
    exit "$result"
}

binary_changed=0
if [[ ! -x "$destination" ]] || ! cmp -s "$source_binary" "$destination"; then binary_changed=1; fi
if [[ "$upgrade" == 1 ]]; then
    [[ -s "$identity" ]] || exit 0
    registered="$(/usr/bin/plutil -extract ProgramArguments.0 raw "$plist")"
    [[ "$(/usr/bin/plutil -extract Label raw "$plist")" == "$label" &&
       ( "$registered" == "$destination" || "$registered" == "$executable" ) &&
       "$(/usr/bin/plutil -extract ProgramArguments.1 raw "$plist")" == run ]] || reject_path "$plist"
    program="$(/usr/bin/plutil -extract Program raw "$plist" 2>/dev/null)" || program=""
    [[ -z "$program" || "$program" == "$registered" ]] || reject_path "$plist"
    if [[ "$registered" != "$executable" ]]; then executable_changed=1; fi
    enabled=1
    if agent_enabled; then :
    elif [[ $? == 1 ]]; then enabled=0
    else
        printf '%s\n' '无法确认登录项是否已关闭，本次升级已暂停。' >&2
        exit 1
    fi
    was_loaded=0
    if [[ "$enabled" == 1 ]] && loaded; then was_loaded=1; fi
    if [[ "$binary_changed" == 0 && "$legacy_environment" == 0 && "$executable_changed" == 0 ]] &&
       [[ "$was_loaded" == 1 || "$enabled" == 0 ]]; then exit 0; fi

    stopping=0 starting=0 committed=0 replaced_binary=0 replaced_plist=0
    backup="$(mktemp -d "$support_dir/.desk-upgrade.XXXXXX")"
    trap finish_upgrade EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if [[ "$binary_changed" == 1 ]]; then
        if [[ -f "$destination" ]]; then cp -p "$destination" "$backup/old"; fi
        install -m 700 "$source_binary" "$backup/new"
    fi
    if [[ "$legacy_environment" == 1 || "$executable_changed" == 1 ]]; then
        cp -p "$plist" "$backup/old.plist"
        cp "$plist" "$backup/new.plist"
        if [[ "$executable_changed" == 1 ]]; then
            # "plutil -replace" inserts when the key path ends in an array index.
            /usr/bin/plutil -remove ProgramArguments.0 "$backup/new.plist"
            /usr/bin/plutil -insert ProgramArguments.0 -string "$executable" "$backup/new.plist"
            if [[ -n "$program" ]]; then /usr/bin/plutil -replace Program -string "$executable" "$backup/new.plist"; fi
        fi
        if [[ "$legacy_environment" == 1 ]]; then
            /usr/bin/plutil -remove EnvironmentVariables.DESK_AGENT_USE_KEYCHAIN "$backup/new.plist"
        fi
        if [[ "$legacy_environment" == 1 && -z "$(/usr/bin/plutil -extract EnvironmentVariables raw "$backup/new.plist")" ]]; then
            /usr/bin/plutil -remove EnvironmentVariables "$backup/new.plist"
        fi
        if ! /usr/bin/plutil -extract KeepAlive xml1 -o - "$backup/new.plist" >/dev/null 2>&1; then
            /usr/bin/plutil -insert KeepAlive -dictionary "$backup/new.plist"
            /usr/bin/plutil -insert KeepAlive.SuccessfulExit -bool NO "$backup/new.plist"
        fi
        /usr/bin/plutil -lint -s "$backup/new.plist"
    fi
    if [[ "$was_loaded" == 1 ]]; then
        stopping=1
        /bin/launchctl bootout "$service"
        wait_for_unload
    fi
    if [[ "$binary_changed" == 1 ]]; then
        replaced_binary=1
        mv -f "$backup/new" "$destination"
    fi
    if [[ "$legacy_environment" == 1 || "$executable_changed" == 1 ]]; then
        replaced_plist=1
        mv -f "$backup/new.plist" "$plist"
    fi
    if [[ "$enabled" == 1 ]]; then
        if agent_enabled; then
            starting=1
            if ! bootstrap; then
                printf '%s\n' '无法加载更新后的设备心跳服务，正在恢复原版本。' >&2
                exit 1
            fi
        elif [[ $? != 1 ]]; then exit 1
        fi
    fi
    committed=1
    exit 0
fi

if [[ "$binary_changed" == 1 ]]; then
    staging="$(mktemp "$support_dir/.desk-agent.XXXXXX")"
    install -m 700 "$source_binary" "$staging"
    mv -f "$staging" "$destination"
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
else
    # A failed heartbeat can indicate connectivity or a preserved legacy identity, never permission to
    # replace an existing enrollment. Propagate the original error and exit code to the caller.
    if [[ ! -e "$identity" && ! -L "$identity" ]]; then "$destination" enroll; fi
    "$destination" once
fi

temp_plist="$(mktemp "$launch_dir/$label.XXXXXX")"
trap 'rm -f "$temp_plist"' EXIT
/usr/bin/plutil -create xml1 "$temp_plist"
/usr/bin/plutil -insert Label -string "$label" "$temp_plist"
/usr/bin/plutil -insert ProgramArguments -array "$temp_plist"
/usr/bin/plutil -insert ProgramArguments.0 -string "$executable" "$temp_plist"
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
    /bin/launchctl bootout "$service" >/dev/null 2>&1 || ! loaded
    wait_for_unload
fi
mv -f "$temp_plist" "$plist"
if ! /bin/launchctl bootstrap "gui/$(id -u)" "$plist" >/dev/null 2>&1 &&
   ! /bin/launchctl print "$service" >/dev/null 2>&1; then
    printf '%s\n' '无法启动设备心跳服务（launchctl bootstrap 失败），请重新登录后再试。' >&2
    exit 1
fi
/bin/launchctl kickstart -k "$service" >/dev/null 2>&1 || true
printf '%s\n' '设备心跳已设为随用户登录启动。'
