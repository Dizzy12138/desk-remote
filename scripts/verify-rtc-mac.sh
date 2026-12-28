#!/bin/bash
# Read-only inspection of a self-contained package, without executing any of its payload.
set -euo pipefail
pkg=${1:?请提供 Desk Remote 2.0 的 pkg 文件}
[[ -f "$pkg" && ! -L "$pkg" ]]
temp=$(mktemp -d "${TMPDIR:-/tmp}/desk-rtc-verify.XXXXXXXX")
trap 'rm -rf "$temp"' EXIT
pkgutil --expand-full "$pkg" "$temp/pkg"
app="$temp/pkg/application.pkg/Payload/Desk Remote.app"
identifier=com.deskremote.app
if [[ -d "$temp/pkg/application.pkg/Payload/Desk Remote Lab.app" ]]; then
    app="$temp/pkg/application.pkg/Payload/Desk Remote Lab.app"
    identifier=com.deskremote.rtc2lab
    test "$(plutil -extract DeskDefaultServer raw "$app/Contents/Info.plist")" = "$(cat "$(dirname "$0")/../deploy/rtc2/origin")"
    grep -Fq "DeskRemoteRTC2Lab" "$app/Contents/Resources/install-agent.sh"
    grep -Fq "local.deskremote.rtc2lab.agent" "$app/Contents/Resources/install-agent.sh"
    ! plutil -extract CFBundleURLTypes xml1 -o - "$app/Contents/Info.plist" >/dev/null 2>&1 || exit 1
fi
test -d "$app"
test -f "$temp/pkg/Resources/welcome.html"
test -f "$temp/pkg/Resources/conclusion.html"
test ! -d "$temp/pkg/application.pkg/Scripts"
if [[ $identifier == com.deskremote.app ]]; then
    helper="$temp/pkg/maintenance.pkg/Payload/PrivilegedHelperTools/local.deskremote.maintenance"
    test -x "$helper"
    test -x "$temp/pkg/maintenance.pkg/Scripts/postinstall"
    cmp "$helper" "$temp/pkg/maintenance.pkg/Scripts/maintenance.sh"
    grep -qx "current_build=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" "$helper"
fi
test -s "$app/Contents/Resources/WebRTC-LICENSE.txt"
codesign --verify --strict --deep "$app"
for binary in MacOS/DeskController MacOS/DeskRTC Resources/desk-agent Frameworks/WebRTC.framework/WebRTC; do
    lipo "$app/Contents/$binary" -verify_arch arm64 x86_64
done
if find "$app" \( -iname '*tailscale*' -o -name 'Sunshine.app' -o -name 'Moonlight.app' \
     -o -name '*enrollment.json' -o -name 'agent.json' -o -name 'controller.json' \) -print | grep .; then
    echo "意外打包了旧组件或身份文件。" >&2
    exit 1
fi
info="$app/Contents/Info.plist"
test "$(plutil -extract CFBundleIdentifier raw "$info")" = "$identifier"
test "$(plutil -extract CFBundleShortVersionString raw "$info")" = 2.0.0
test "$(plutil -extract LSMinimumSystemVersion raw "$info")" = 14.0
for key in NSScreenCaptureUsageDescription NSAudioCaptureUsageDescription; do
    test -n "$(plutil -extract "$key" raw "$info")"
done
/usr/sbin/installer -showChoicesXML -pkg "$pkg" -target / >"$temp/choices.plist"
plutil -lint "$temp/choices.plist"
echo "安装结构、通用架构与代码完整性检查通过。此检查不代表已公证或完成真机升级。"
shasum -a 256 "$pkg"
