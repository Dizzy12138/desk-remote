#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 022

default_server="${DESK_DEFAULT_SERVER:-}"
enroll_on_launch="${DESK_ENROLL_ON_LAUNCH:-0}"
profile="${DESK_ENROLLMENT_PROFILE:-}"
controller_profile="${DESK_CONTROLLER_PROFILE:-}"
vendor="${DESK_VENDOR_DIR:-}"
bundle="${DESK_APP_OUTPUT:-$PWD/local/Desk Remote.app}"
sign_identity="${DESK_CODESIGN_IDENTITY:--}"
if [[ "${DESK_BUILD_MODE:-test}" == release ]]; then
    if [[ "$sign_identity" != "Developer ID Application: "* || ( -z "$vendor" && "${DESK_RTC2:-0}" != 1 ) ||
          -n "$profile" || -n "$controller_profile" ]]; then
        echo '正式应用需要 Developer ID 签名和完整串流组件，禁止预置登记票据。' >&2
        exit 1
    fi
    if [[ -e "$bundle" || -L "$bundle" ]]; then
        echo '正式构建需要全新应用目录，以免夹带旧配置。请使用 package-mac.sh 的默认临时目录。' >&2
        exit 1
    fi
fi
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
if [[ "${DESK_BUILD_MODE:-test}" == release ]]; then
    default_server="$(python3 -I scripts/desktop-origin.py "$default_server" release)"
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

# Universal by default (Apple silicon and Intel). Build each architecture with
# SwiftPM's native build system, then merge. DESK_MAC_ARCHS=arm64 gives a
# faster single-architecture development build; package-mac.sh rejects it.
read -r -a archs <<< "${DESK_MAC_ARCHS:-arm64 x86_64}"
for arch in "${archs[@]}"; do
    case "$arch" in arm64|x86_64) ;; *) echo "DESK_MAC_ARCHS 只能包含 arm64 和 x86_64。" >&2; exit 1 ;; esac
done
products="$(mktemp -d "${TMPDIR:-/tmp}/desk-mac-products.XXXXXX")"
trap 'rm -rf "$products"' EXIT
# Product-specific builds can reuse a SwiftPM plan containing only the
# previous product. Build both executables together, once per architecture.
bins=()
for arch in "${archs[@]}"; do
    swift build --arch "$arch" "$@"
    bins+=("$(swift build --arch "$arch" --show-bin-path "$@")")
done
for product in DeskController desk-agent; do
    slices=()
    for bin in "${bins[@]}"; do
        slices+=("$bin/$product")
    done
    if (( ${#slices[@]} == 1 )); then
        cp "${slices[0]}" "$products/$product"
    else
        /usr/bin/lipo -create "${slices[@]}" -output "$products/$product"
    fi
    /usr/bin/lipo "$products/$product" -verify_arch "${archs[@]}"
done
mkdir -p "$PWD/local" "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$products/DeskController" "$bundle/Contents/MacOS/DeskController"
install -m 755 "$products/desk-agent" "$bundle/Contents/Resources/desk-agent"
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
        # ditto merges into an existing tree; start clean so files removed upstream do not break the nested seal.
        rm -rf "$bundle/Contents/Resources/Vendor/$component.app"
        /usr/bin/ditto "$vendor/$component.app" "$bundle/Contents/Resources/Vendor/$component.app"
        /usr/bin/codesign --verify --deep --strict "$bundle/Contents/Resources/Vendor/$component.app"
    done
    python3 scripts/verify-distribution.py mac-apps "$bundle/Contents/Resources/Vendor" --mode "${DESK_BUILD_MODE:-test}"
    python3 scripts/package-notices.py "${DESK_BUILD_MODE:-test}" "$bundle/Contents/Resources/Vendor/THIRD-PARTY.txt"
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
commit="$(git describe --always --dirty=-local --exclude='*' 2>/dev/null || true)"
if [[ -n "$commit" ]]; then
    /usr/bin/plutil -insert DeskBuildCommit -string "$commit" "$info"
fi
/usr/bin/plutil -lint "$info"
# The controller has one foreground recovery operation. Neither binary may
# mutate Keychain items. In particular even a dormant read in the agent fails.
for binary in "$bundle/Contents/MacOS/DeskController" "$bundle/Contents/Resources/desk-agent"; do
    imports="$(/usr/bin/xcrun nm -arch all -u "$binary")"
    if LC_ALL=C /usr/bin/grep -aEq 'DeskRemote\.Controller|DESK_AGENT_USE_KEYCHAIN' "$binary" ||
       LC_ALL=C /usr/bin/grep -Eq '_SecItem(Add|Update|Delete)|_SecKeychain' <<<"$imports"; then
        printf '%s\n' "$binary 引用了旧凭据开关或写入接口，已停止构建。" >&2
        exit 1
    fi
    if [[ "${binary##*/}" == desk-agent ]]; then
        if LC_ALL=C /usr/bin/grep -aFq 'com.deskremote.agent' "$binary" ||
           LC_ALL=C /usr/bin/grep -Fq '_SecItemCopyMatching' <<<"$imports"; then
            echo "后台代理不能访问登录钥匙串。" >&2
            exit 1
        fi
    elif ! LC_ALL=C /usr/bin/grep -Fq '_SecItemCopyMatching' <<<"$imports" ||
         ! LC_ALL=C /usr/bin/grep -aFq 'com.deskremote.agent' "$binary"; then
        echo "缺少前台旧登记恢复功能。" >&2
        exit 1
    fi
done
# Reject a second entry point, even if the binary already links the read API.
lookup_paths="$(/usr/bin/grep -lE 'SecItemCopyMatching|com\.deskremote\.agent' Sources/{DeskCore,DeskAgent,DeskAgentCLI,DeskController}/*.swift || true)"
if [[ "$lookup_paths" != "Sources/DeskController/HostIdentityRecoveryView.swift" ]]; then
    echo "旧登记读取只允许出现在用户主动打开的恢复界面内。" >&2
    exit 1
fi
if [[ "$sign_identity" == "-" ]]; then
    /usr/bin/codesign --force --sign - "$bundle/Contents/Resources/desk-agent"
    /usr/bin/codesign --force --sign - "$bundle"
else
    /usr/bin/codesign --force --options runtime --timestamp --sign "$sign_identity" "$bundle/Contents/Resources/desk-agent"
    /usr/bin/codesign --force --options runtime --timestamp --sign "$sign_identity" "$bundle"
    /usr/bin/codesign --verify --strict "$bundle/Contents/Resources/desk-agent"
    /usr/bin/codesign --verify --deep --strict "$bundle"
fi
# A build must never replace the running agent. Only an explicit installation
# may change the signed-in user's LaunchAgent or its credentials.
if [[ -z "${DESK_APP_OUTPUT:-}" ]]; then
    install -m 755 "$bundle/Contents/Resources/desk-agent" "$PWD/local/desk-agent"
fi
printf '%s\n' "$bundle"
