#!/bin/bash
# CLI only: the test bundle contains two counters, no real Desk agent, credentials or installer.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d /private/tmp/desk-recovery.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp"
contents="$work/HostRecovery.app/Contents"
mkdir -p "$HOME" "$TMPDIR" "$contents"/{MacOS,Resources}
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.example.DeskRecoveryFixture</string>
<key>CFBundleExecutable</key><string>HostRecovery</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
cat > "$contents/Resources/desk-agent" <<'AGENT'
#!/bin/sh
set -eu
echo "$*" >> "$HOME/calls"
# Hold the subprocess open so foreground, launch and polling tasks overlap.
case "$1" in registered-server|device-health) sleep .10 ;; esac
if [ "$(cat "$HOME/fail-at")" = "$1" ]; then exit 78; fi
case "$1" in
  registered-server) echo 'http://127.0.0.1:1' ;;
  get-connection-password) echo 'fixture-only' ;;
  device-health) echo '{"code":"123456789","statusDetail":"ready"}' ;;
  local-identity) echo '{"id":"host-fixture","server":"http://127.0.0.1:1","key":"fixture-only"}' ;;
  *) exit 99 ;;
esac
AGENT
cat > "$contents/Resources/install-agent.sh" <<'INSTALL'
#!/bin/bash
set -eu
echo "installer $1" >> "$HOME/calls"
[[ "$1" == --upgrade-existing ]] || exit 99
[[ "$(cat "$HOME/fail-at")" != installer ]] || exit 78
INSTALL
chmod +x "$contents/Resources/"{desk-agent,install-agent.sh}

# Compile the production monitor and setup helpers without the SwiftUI app entry point.
flags=(-swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$work/modules")
swiftc "${flags[@]}" -module-name DeskCore -emit-module -emit-library -static \
    "$root"/Sources/DeskCore/*.swift -o libDeskCore.a
swiftc "${flags[@]}" -I . -L . -lDeskCore \
    "$root"/Sources/DeskController/{HostAgentClient,HostSessionMonitor}.swift "$root/scripts/interop/host-recovery.swift" \
    -o "$contents/MacOS/HostRecovery"
env -i PATH=/usr/bin:/bin HOME="$HOME" CFFIXED_USER_HOME="$HOME" TMPDIR="$TMPDIR" \
    "$contents/MacOS/HostRecovery"
