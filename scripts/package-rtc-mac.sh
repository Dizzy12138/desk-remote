#!/bin/bash
# Standalone RTC Mac package. Never run the old mesh installer or embed enrollment credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
unset DESK_VENDOR_DIR DESK_ENROLLMENT_PROFILE DESK_CONTROLLER_PROFILE DESK_REQUIRE_NATIVE_PLAYER
export DESK_RTC2=1 DESK_BUILD_MODE="${DESK_BUILD_MODE:-test}" DESK_CODESIGN_IDENTITY="${DESK_CODESIGN_IDENTITY:--}"
sign=(--sign "$DESK_CODESIGN_IDENTITY")
pkg_sign=()
flavor=Preview
case "$DESK_BUILD_MODE" in
  release)
    [[ "$DESK_CODESIGN_IDENTITY" == "Developer ID Application: "* && "${DESK_INSTALLER_IDENTITY:-}" == "Developer ID Installer: "* && "${DESK_MAC_ARCHS:-arm64 x86_64}" == "arm64 x86_64" ]] || {
      echo "正式构建需要 Developer ID Application、Installer 和双架构。" >&2; exit 1;
    }
    [[ "${DESK_CODESIGN_IDENTITY##* (}" == "${DESK_INSTALLER_IDENTITY##* (}" ]] || exit 1
    sign+=(--options runtime --timestamp)
    pkg_sign=(--sign "$DESK_INSTALLER_IDENTITY" --timestamp)
    flavor=Candidate
    ;;
  test) ;;
  *) exit 1 ;;
esac
export DESK_DEFAULT_SERVER="${DESK_DEFAULT_SERVER:-http://127.0.0.1:8787}"
export DESK_ENROLL_ON_LAUNCH="${DESK_ENROLL_ON_LAUNCH:-0}"
mkdir -p local/rtc2
stage=$(mktemp -d "$PWD/local/rtc2/package.XXXXXXXX")
root="$stage/root"
name="Desk Remote"
identifier=com.deskremote.app
flags=(-Xswiftc -DDESK_RTC2)
if [[ ${DESK_RTC_LAB:-0} == 1 ]]; then
    [[ "$DESK_BUILD_MODE" == test ]] || exit 1
    flavor=Lab
    name="Desk Remote Lab"
    identifier=com.deskremote.rtc2lab
    flags+=(-Xswiftc -DDESK_RTC_LAB)
    export DESK_ENROLL_ON_LAUNCH=0
    DESK_DEFAULT_SERVER=$(python3 -I scripts/desktop-origin.py "$(cat deploy/rtc2/origin)" release)
    grep -Fq "let defaultServer = \"$DESK_DEFAULT_SERVER\"" Sources/DeskCore/DeskAPI.swift
fi
export DESK_APP_OUTPUT="$root/$name.app"
[[ -d rtc-mac/Vendor/WebRTC.xcframework ]] || rtc-mac/fetch.sh
bash scripts/build-mac.sh -c release "${flags[@]}" --scratch-path "$PWD/.build/rtc-client-$flavor"
app="$DESK_APP_OUTPUT/Contents"
if [[ $flavor == Lab ]]; then
    for key in CFBundleDisplayName CFBundleName; do
        plutil -replace "$key" -string "$name" "$app/Info.plist"
    done
    plutil -replace CFBundleIdentifier -string "$identifier" "$app/Info.plist"
    if plutil -extract CFBundleURLTypes xml1 -o - "$app/Info.plist" >/dev/null 2>&1; then
        plutil -remove CFBundleURLTypes "$app/Info.plist"
    fi
    sed -i '' 's@Application Support/DeskRemote"@Application Support/DeskRemoteRTC2Lab"@;s/local\.deskremote\.agent/local.deskremote.rtc2lab.agent/g' "$app/Resources/install-agent.sh"
fi
read -r -a archs <<< "${DESK_MAC_ARCHS:-arm64 x86_64}"
slices=()
for arch in "${archs[@]}"; do
    swift build --package-path rtc-mac --arch "$arch" -c release --product DeskRTC
    bin=$(swift build --package-path rtc-mac --arch "$arch" -c release --show-bin-path)
    slices+=("$bin/DeskRTC")
done
helper="$app/MacOS/DeskRTC"
if [[ ${#slices[@]} == 1 ]]; then
    install -m 755 "${slices[0]}" "$helper"
else
    lipo -create "${slices[@]}" -output "$helper"
fi
mkdir -p "$app/Frameworks"
framework="$app/Frameworks/WebRTC.framework"
ditto rtc-mac/Vendor/WebRTC.xcframework/macos-x86_64_arm64/WebRTC.framework "$framework"
cp rtc-mac/Vendor/WebRTC.xcframework/LICENSE "$app/Resources/WebRTC-LICENSE.txt"
install_name_tool -add_rpath @executable_path/../Frameworks "$helper"
plutil -replace CFBundleShortVersionString -string 2.0.0 "$app/Info.plist"
plutil -replace CFBundleVersion -string 2000 "$app/Info.plist"
plutil -insert NSScreenCaptureUsageDescription -string '仅向已授权的连接方共享所选屏幕。' "$app/Info.plist"
plutil -insert NSAudioCaptureUsageDescription -string '仅在你主动开启共享声音后传输 Mac 的系统音频。' "$app/Info.plist"
for file in "$framework" "$helper" "$DESK_APP_OUTPUT"; do
    codesign --force "${sign[@]}" "$file"
done
codesign --verify --strict --deep "$DESK_APP_OUTPUT"
for file in "$framework/WebRTC" "$helper" "$app/MacOS/DeskController" "$app/Resources/desk-agent"; do
    lipo "$file" -verify_arch "${archs[@]}"
done
pkg="$stage/Desk-Remote-2.0.0-Mac-$flavor.pkg"
pkgbuild --analyze --root "$root" "$stage/components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/components.plist"
plutil -replace 0.BundleOverwriteAction -string upgrade "$stage/components.plist"
component="$stage/application.pkg"
pkgbuild --root "$root" --component-plist "$stage/components.plist" --install-location /Applications \
    --identifier "$identifier.rtc" --version 2.0.0 "$component"
packages=(--package "$component")
if [[ $flavor != Lab ]]; then
    # The uninstaller lives outside the application, where only root can change it. The Lab build must not touch the
    # regular installation, so it has none.
    python3 -I scripts/mac-installer/stage-scripts.py scripts/network-package "$stage/hooks" 2.0.0 2000
    install -d -m 755 "$stage/maintenance/PrivilegedHelperTools" "$stage/scripts"
    install -m 755 "$stage/hooks/maintenance.sh" "$stage/maintenance/PrivilegedHelperTools/local.deskremote.maintenance"
    install -m 755 "$stage/hooks/maintenance.sh" scripts/rtc-package/postinstall "$stage/scripts/"
    pkgbuild --root "$stage/maintenance" --install-location /Library --ownership recommended --scripts "$stage/scripts" \
        --identifier "$identifier.rtc.maintenance" --version 2.0.0 "$stage/maintenance.pkg"
    packages+=(--package "$stage/maintenance.pkg")
fi
mkdir "$stage/resources"
cat >"$stage/resources/welcome.html" <<'HTML'
<html lang="zh"><meta charset="utf-8"><style>body{font:14px -apple-system;line-height:1.65}h2{font-size:21px}</style>
<h2>Desk Remote 2.0</h2>
<p>这台 Mac 可以控制其他设备，也可以接收连接。直连组件已全部包含，无需另装 VPN 或播放器。</p>
<p>升级前请结束远程会话并退出 Desk Remote。安装会替换「应用程序」中的旧版本，保留已有设备数据。</p>
<p>仅在共享这台 Mac 的屏幕时需要录屏授权。键鼠控制和系统声音可在共享时单独开启。</p></html>
HTML
if [[ "$flavor" == Preview ]]; then
    sed -i '' 's|<h2>|<p>内部测试版本，仅用于隔离环境。</p><h2>|' "$stage/resources/welcome.html"
fi
cat >"$stage/resources/conclusion.html" <<'HTML'
<html lang="zh"><meta charset="utf-8"><style>body{font:14px -apple-system;line-height:1.7}</style>
<h2>打开「应用程序」中的 Desk Remote</h2>
<p>两台 Mac 登录同一个 2.0 服务，从设备列表选择对方，或输入九位设备码和连接密码。</p>
<p>要让对方连接这台 Mac，请绑定设备并开启接收。共享时，点菜单栏「正在共享屏幕」即可管理权限和断开连接。</p></html>
HTML
if [[ $flavor == Lab ]]; then
    sed -i '' 's/Desk Remote/Desk Remote Lab/g; s|<p>升级前.*|<p>独立安装，与正式版分开保存设备和账号。打开后登录或注册即可，无需配置服务器。</p>|' "$stage/resources/"*.html
fi
productbuild --synthesize "${packages[@]}" "$stage/distribution.xml"
sed -i '' '/<installer-gui-script/a\
<title>Desk Remote 2.0</title><welcome file="welcome.html"/><conclusion file="conclusion.html"/><allowed-os-versions><os-version min="14.0"/></allowed-os-versions>
' "$stage/distribution.xml"
productbuild --distribution "$stage/distribution.xml" --resources "$stage/resources" --package-path "$stage" ${pkg_sign[@]+"${pkg_sign[@]}"} "$pkg"
if [[ "$flavor" == Candidate ]]; then
    pkgutil --check-signature "$pkg"
    echo "签名候选包仍需公证与装订，禁止直接分发。"
fi
shasum -a 256 "$pkg"
