#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 022

default_server="${DESK_DEFAULT_SERVER:-}"
enroll_on_launch="${DESK_ENROLL_ON_LAUNCH:-0}"
profile="${DESK_ENROLLMENT_PROFILE:-}"
controller_profile="${DESK_CONTROLLER_PROFILE:-}"
vendor="${DESK_VENDOR_DIR:-}"
if [[ -n "$profile" && -n "$controller_profile" ]]; then
    printf '%s\n' '构建只能预授权一个设备角色。' >&2
    exit 1
fi
if [[ -n "$profile" ]]; then
    profile_server="$(/usr/bin/plutil -extract server raw -expect string "$profile")"
    if [[ -n "$default_server" && "$default_server" != "$profile_server" ]]; then
        printf '%s\n' '注册配置中的管理地址与 DESK_DEFAULT_SERVER 不一致。' >&2
        exit 1
    fi
    default_server="$profile_server"
    enroll_on_launch=1
fi
if [[ -n "$controller_profile" ]]; then
    default_server="$(/usr/bin/plutil -extract server raw -expect string "$controller_profile")"
fi
server_pattern='^(https://(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.-]+)|http://127\.0\.0\.1)(:[0-9]{1,5})?/?$'
if [[ -n "$default_server" && ! "$default_server" =~ $server_pattern ]]; then
    printf '%s\n' 'DESK_DEFAULT_SERVER 需要 HTTPS 管理地址。本机测试可用 http://127.0.0.1:8787。' >&2
    exit 1
fi
if [[ "$enroll_on_launch" != 0 && "$enroll_on_launch" != 1 ]] ||
   [[ "$enroll_on_launch" == 1 && -z "$default_server" ]]; then
    printf '%s\n' 'DESK_ENROLL_ON_LAUNCH 只能是 0 或 1。设为 1 时必须提供 DESK_DEFAULT_SERVER。' >&2
    exit 1
fi

swift build "$@"
bin_path="$(swift build --show-bin-path "$@")"
bundle="${DESK_APP_OUTPUT:-$PWD/local/Desk Remote.app}"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$bin_path/DeskController" "$bundle/Contents/MacOS/DeskController"
install -m 755 "$bin_path/desk-agent" "$bundle/Contents/Resources/desk-agent"
install -m 755 scripts/install-agent.sh "$bundle/Contents/Resources/install-agent.sh"
install -m 644 assets/DeskRemote.icns assets/desk-remote-mark.png "$bundle/Contents/Resources/"
if [[ -n "$profile" ]]; then
    install -m 600 "$profile" "$bundle/Contents/Resources/enrollment.json"
else
    rm -f "$bundle/Contents/Resources/enrollment.json"
fi
if [[ -n "$controller_profile" ]]; then
    install -m 600 "$controller_profile" "$bundle/Contents/Resources/controller-enrollment.json"
else
    rm -f "$bundle/Contents/Resources/controller-enrollment.json"
fi
if [[ -n "$vendor" ]]; then
    mkdir -p "$bundle/Contents/Resources/Vendor"
    for component in Sunshine Moonlight; do
        /usr/bin/codesign --verify --deep --strict "$vendor/$component.app"
        # ditto merges into an existing tree; start clean so files removed upstream do not break the nested seal.
        rm -rf "$bundle/Contents/Resources/Vendor/$component.app"
        /usr/bin/ditto "$vendor/$component.app" "$bundle/Contents/Resources/Vendor/$component.app"
    done
    install -m 644 scripts/THIRD-PARTY.txt "$bundle/Contents/Resources/Vendor/THIRD-PARTY.txt"
else
    # The output bundle is reused between builds: never ship vendor apps left over from an earlier vendored build.
    rm -rf "$bundle/Contents/Resources/Vendor"
fi
info="$bundle/Contents/Info.plist"
install -m 644 scripts/controller-info.plist "$info"
if [[ -n "$default_server" ]]; then
    /usr/bin/plutil -insert DeskDefaultServer -string "$default_server" "$info"
fi
if [[ -n "$profile" ]] && [[ "$(/usr/bin/plutil -extract deployment raw -expect bool "$profile" 2>/dev/null || true)" == true ]]; then
    /usr/bin/plutil -insert DeskUnifiedEnrollment -bool YES "$info"
fi
if [[ "$enroll_on_launch" == 1 ]]; then
    /usr/bin/plutil -insert DeskEnrollOnLaunch -bool YES "$info"
fi
if [[ -n "${DESK_SPARKLE_FEED_URL:-}" ]]; then
    /usr/bin/plutil -insert SUFeedURL -string "$DESK_SPARKLE_FEED_URL" "$info"
fi
if [[ -n "${DESK_SPARKLE_PUBLIC_KEY:-}" ]]; then
    /usr/bin/plutil -insert SUPublicEDKey -string "$DESK_SPARKLE_PUBLIC_KEY" "$info"
fi
commit="$(git rev-parse --short HEAD 2>/dev/null || true)"
if [[ -n "$commit" ]]; then
    /usr/bin/plutil -insert DeskBuildCommit -string "$commit" "$info"
fi
/usr/bin/plutil -lint "$info"
# The legacy login Keychain prompts for the user's password after every ad-hoc rebuild; secrets live in
# 0600 files instead (#15). Refuse to ship a binary that still reads the old Keychain item.
for binary in "$bundle/Contents/MacOS/DeskController" "$bundle/Contents/Resources/desk-agent"; do
    if /usr/bin/grep -aq 'DeskRemote.Controller' "$binary"; then
        printf '%s\n' "$binary 仍引用旧钥匙串项 DeskRemote.Controller，已停止构建。" >&2
        exit 1
    fi
done
sign_identity="${DESK_CODESIGN_IDENTITY:--}"
if [[ "$sign_identity" == "-" ]]; then
    /usr/bin/codesign --force --sign - "$bundle/Contents/Resources/desk-agent"
    /usr/bin/codesign --force --sign - "$bundle"
else
    /usr/bin/codesign --force --options runtime --timestamp --sign "$sign_identity" "$bundle/Contents/Resources/desk-agent"
    /usr/bin/codesign --force --options runtime --timestamp --sign "$sign_identity" "$bundle"
    /usr/bin/codesign --verify --deep --strict "$bundle"
fi
install -m 755 "$bundle/Contents/Resources/desk-agent" "$PWD/local/desk-agent"
installed_agent="$HOME/Library/Application Support/DeskRemote/desk-agent"
if [[ -z "${DESK_APP_OUTPUT:-}" && -f "$installed_agent" ]]; then
    install -m 700 "$bundle/Contents/Resources/desk-agent" "$installed_agent.new"
    mv -f "$installed_agent.new" "$installed_agent"
    /bin/launchctl kickstart -k "gui/$(id -u)/local.deskremote.agent" >/dev/null 2>&1 || true
fi
printf '%s\n' "$bundle" "$PWD/local/desk-agent"
