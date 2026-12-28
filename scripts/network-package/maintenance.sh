#!/bin/bash -p
# Also sourced from the trusted installer Scripts archive. Never execute an
# application-bundle or home-directory script as root.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

base="/Library/Application Support/DeskRemoteNetwork"
helpers=/Library/PrivilegedHelperTools
daemons=/Library/LaunchDaemons
daemon=local.deskremote.network
operator=local.deskremote.operator
maintenance=local.deskremote.maintenance
cli="$helpers/local.deskremote.tailscale"
app="/Applications/Desk Remote.app"
access="$base/state/access.uids"
# package-mac.sh writes the build of the app in this package here.
current_build=@DESK_BUILD@

fail() { printf '%s\n' "$1" >&2; exit 1; }
console_access=0

# Check each parent separately. A link at a known name must never redirect a
# privileged copy, chmod, log write, or command into a user's directory.
check_path() {
    local path="$1" type="$2" mode
    [[ ! -L "$path" ]] || fail "检测到替代路径，请检查 $path"
    [[ -e "$path" ]] || return 0
    if [[ "$type" == d ]]; then
        [[ -d "$path" ]] || fail "目录类型异常 $path"
    else
        [[ -f "$path" && "$(/usr/bin/stat -f %l "$path")" == 1 ]] || fail "文件类型异常 $path"
    fi
    mode="$(/usr/bin/stat -f %Lp "$path")"
    [[ -O "$path" && "$mode" =~ ^[0-7]+$ ]] && (( (8#$mode & 022) == 0 )) || fail "安装路径归属或权限异常 $path"
}

check_paths() {
    local path
    for path in /Library "/Library/Application Support" "$helpers" "$daemons" "$base" "$base/state" "$base/socket"; do
        check_path "$path" d
    done
    for path in "$cli" "${cli}d" "$helpers/$operator" "$helpers/$maintenance" \
                "$daemons/$daemon.plist" "$daemons/$operator.plist" "$base/LICENSE" \
                "$base/state/operator.uid" "$base/state/operator.uid.new" "$base/state/operator.ready" \
                "$access" "$access.new" "$base/state/network.log"; do
        check_path "$path" f
    done
    path="$base/socket/tailscaled.sock"
    [[ ! -L "$path" && ( ! -e "$path" || ( -S "$path" && -O "$path" ) ) ]] || fail "组网服务套接字异常。"
}

check_app() {
    local info="$app/Contents/Info.plist" build
    [[ "$current_build" =~ ^[1-9][0-9]*$ ]] || fail "安装包未写入构建号，请使用 scripts/package-mac.sh 重新生成。"
    [[ ! -L "$app" ]] || fail "安装目标不能是符号链接。"
    [[ -e "$app" ]] || return 0
    [[ -d "$app" && ! -L "$app/Contents" && -f "$info" && ! -L "$info" &&
       "$(/usr/bin/plutil -extract CFBundleExecutable raw "$info")" == DeskController ]] ||
        fail "目标位置由其他应用占用，已停止。"
    case "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$info")" in
        com.deskremote.app)
            build="$(/usr/bin/plutil -extract CFBundleVersion raw "$info")"
            [[ "$build" =~ ^[0-9]+$ && "$build" -le "$current_build" ]] || fail "已安装较新版本或版本未知，请使用最新安装包。"
            ;;
        local.deskremote.controller) [[ "$1" == install ]] || fail "请先完成旧版本升级。" ;;
        *) fail "目标位置由其他应用占用，已停止。" ;;
    esac
}

stop_service() {
    local target="$1"
    if /bin/launchctl print "$target" >/dev/null 2>&1; then
        /bin/launchctl bootout "$target" >/dev/null 2>&1 || true
        for _ in {1..40}; do
            /bin/launchctl print "$target" >/dev/null 2>&1 || return 0
            /bin/sleep 0.25
        done
        fail "无法停止 $target，请退出远程连接后重试。"
    fi
}

stop_network() {
    stop_service "system/$operator"
    stop_service "system/$daemon"
    /bin/rm -f "$base/state/operator.ready"
}

# Who may reach the private control socket. tailscaled itself gives write
# access to root, members of the admin group and one configured operator, and
# read-only access to everybody else who can reach the socket (see ipnauth
# IsReadonlyConn). The socket directory is never searchable by all users:
# administrators reach it through a group ACL, and standard accounts only
# after an administrator approved them (installation or repair while that
# account is signed in). Approved accounts are listed by uid in $access.
is_admin() {
    /usr/sbin/dseditgroup -o checkmember -m "$1" admin >/dev/null 2>&1
}

apply_access() {
    local uid user
    /bin/chmod -N "$base/socket"
    /bin/chmod +a "group:admin allow search" "$base/socket"
    # Upgrades from 1.0.1 recorded only the first account.
    if [[ ! -s "$access" && -s "$base/state/operator.uid" ]]; then
        /bin/cp "$base/state/operator.uid" "$access.new"
        /bin/mv -f "$access.new" "$access"
    fi
    [[ -s "$access" ]] || return 0
    while read -r uid; do
        [[ "$uid" =~ ^[1-9][0-9]*$ && "$uid" -ge 501 ]] || continue
        # Skip accounts deleted since they were approved.
        user="$(/usr/bin/id -un "$uid")" || continue
        [[ -n "$user" && "$user" != Guest && "$user" != _* ]] || continue
        /bin/chmod +a "user:$user allow search" "$base/socket" || true
    done < "$access"
}

# Approve the account signed in at the console. Fails (without side effects
# on other accounts) when nobody suitable is signed in.
grant_console_user() {
    local uid user
    uid="$(/usr/bin/stat -f %u /dev/console)"
    [[ "$uid" =~ ^[1-9][0-9]*$ && "$uid" -ge 501 ]] || return 1
    user="$(/usr/bin/id -un "$uid")" || return 1
    [[ "$user" != Guest && "$user" != _* && "$user" != loginwindow && "$user" != root ]] || return 1
    [[ "$(/usr/bin/id -u "$user")" == "$uid" ]] || return 1
    if ! { [[ -f "$access" ]] && /usr/bin/grep -qx "$uid" "$access"; }; then
        { if [[ -f "$access" ]]; then /bin/cat "$access"; fi; printf '%s\n' "$uid"; } > "$access.new" || return 1
        /bin/mv -f "$access.new" "$access" || return 1
    fi
    # Called in a condition, where errexit is off: check every step.
    /bin/chmod +a "user:$user allow search" "$base/socket" || return 1
    # Administrators already have write access. tailscaled keeps a single
    # operator, so give it to the most recently approved standard account
    # (or to the first account, as 1.0.1 did).
    if [[ ! -s "$base/state/operator.uid" ]] || ! is_admin "$user"; then
        "$cli" --socket="$base/socket/tailscaled.sock" set --operator="$user" || return 1
        printf '%s\n' "$uid" > "$base/state/operator.uid.new" || return 1
        /bin/mv -f "$base/state/operator.uid.new" "$base/state/operator.uid" || return 1
    fi
    printf '%s\n' "$uid" > "$base/state/operator.ready" || return 1
}

start_network() {
    local item version long daemon_long uid
    for item in "$cli" "${cli}d" "$helpers/$operator" "$daemons/$daemon.plist" "$daemons/$operator.plist"; do
        [[ -f "$item" ]] || fail "组网组件缺失，请覆盖安装最新的 Desk Remote 安装包。"
    done
    stop_network
    /usr/bin/install -d -o root -g wheel -m 755 "$base"
    /usr/bin/install -d -o root -g wheel -m 700 "$base/state" "$base/socket"
    /bin/chmod -N "$base/socket"
    /bin/launchctl bootstrap system "$daemons/$daemon.plist"
    # An old socket can survive a failed upgrade. Check the active daemon and
    # its matching direct-only CLI before giving any account access.
    for _ in {1..120}; do
        if [[ -S "$base/socket/tailscaled.sock" ]] &&
           version="$("$cli" --socket="$base/socket/tailscaled.sock" version --daemon --json 2>/dev/null)" &&
           long="$(/usr/bin/plutil -extract long raw -o - - <<< "$version" 2>/dev/null)" &&
           daemon_long="$(/usr/bin/plutil -extract daemonLong raw -o - - <<< "$version" 2>/dev/null)" &&
           [[ "$long" == *-deskremote-direct-only && "$long" == "$daemon_long" ]]; then
            apply_access
            # The administrator who authorized this installation or repair
            # approves the signed-in account. Access problems never fail the
            # installation: the operator job, a later login or 修复组件 finish it.
            console_access=0
            uid="$(/usr/bin/stat -f %u /dev/console)"
            if [[ "$uid" -ge 501 ]]; then
                if grant_console_user; then
                    console_access=1
                else
                    printf '%s\n' "当前登录账户暂未获得组网服务访问权限，可稍后在 Desk Remote 的「帮助与诊断」中修复组件。" >&2
                fi
            fi
            /bin/launchctl bootstrap system "$daemons/$operator.plist"
            /bin/launchctl print "system/$operator" >/dev/null
            return 0
        fi
        /bin/sleep 0.25
    done
    fail "未检测到匹配的直连服务，请覆盖安装最新的 Desk Remote 安装包。"
}

maintenance_main() {
    [[ "$EUID" == 0 && "$0" == "$helpers/$maintenance" ]] || fail "请通过 Desk Remote 的设置执行此操作。"
    [[ $# == 1 && ( "$1" == repair || "$1" == uninstall ) ]] || fail "请选择 repair 或 uninstall。"
    local uid user agent receipt other
    check_paths
    check_app "$1"
    # Any administrator may authorize this. It acts for the signed-in account.
    uid="$(/usr/bin/stat -f %u /dev/console)"
    [[ "$uid" =~ ^[1-9][0-9]*$ && "$uid" -ge 501 ]] || fail "请先登录要使用 Desk Remote 的 Mac 账户。"
    user="$(/usr/bin/id -un "$uid")"
    [[ "$user" != Guest && "$user" != _* && "$(/usr/bin/id -u "$user")" == "$uid" ]] ||
        fail "无法核对当前登录账户。"
    agent="gui/$uid/local.deskremote.agent"
    if [[ "$1" == repair ]]; then
        start_network
        [[ "$console_access" == 1 ]] || fail "组网服务已重启，但未能为当前账户开放访问权限。"
        # Do not enable an absent or disabled login item.
        if /bin/launchctl print "$agent" >/dev/null 2>&1; then
            /bin/launchctl kickstart -k "$agent"
        fi
        printf '%s\n' '已重启专属组网服务并允许当前账户使用，原设备身份和登录项设置已保留。'
        return 0
    fi
    [[ ! -e "$app" || -O "$app" ]] || fail "应用归属异常，请检查安装路径。"
    stop_service "$agent"
    # Drop privileges before touching the login user's files. Do not remove
    # credentials, downloads or other users' login items.
    /usr/bin/sudo -H -u "$user" /bin/bash -p -c '
        set -eu
        cd "$HOME"
        for d in Library "Library/Application Support" "Library/Application Support/DeskRemote" Library/LaunchAgents; do
            [[ ! -L "$d" && ( ! -e "$d" || -d "$d" ) ]] || exit 78
        done
        /bin/rm -f Library/LaunchAgents/local.deskremote.agent.plist "Library/Application Support/DeskRemote/desk-agent"
    ' || fail "无法移除当前用户的登录项，请检查访达中的用户资源库。"
    # Other signed-in accounts keep their files, but their agents must not
    # keep running without the application.
    if [[ -s "$access" ]]; then
        while read -r other; do
            [[ "$other" =~ ^[1-9][0-9]*$ && "$other" != "$uid" ]] || continue
            stop_service "gui/$other/local.deskremote.agent"
        done < "$access"
    fi
    stop_network
    /bin/rm -f "$daemons/$daemon.plist" "$daemons/$operator.plist" "$helpers/$operator" "$cli" "${cli}d" "$base/LICENSE"
    /bin/rm -rf "$app"
    for receipt in com.deskremote.app com.deskremote.app.rtc com.deskremote.app.rtc.maintenance com.deskremote.network-agent local.deskremote.app local.deskremote.network-agent; do
        if /usr/sbin/pkgutil --pkg-info "$receipt" >/dev/null 2>&1; then
            /usr/sbin/pkgutil --forget "$receipt" >/dev/null
        fi
    done
    /bin/rm -f "$helpers/$maintenance"
    printf '%s\n' 'Desk Remote 和专属服务已卸载。设备身份、设置、网络状态文件及下载文件已保留。'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    maintenance_main "$@"
fi
