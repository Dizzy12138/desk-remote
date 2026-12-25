#!/bin/bash
# Run swift build first. Generates snapshots using synthetic data in a private home.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="${1:?supply an output directory}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
work="$(mktemp -d /private/tmp/desk-layout.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
cp "$root/assets/desk-remote-mark.png" "$work/"
export HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work"
python3 -I - "$root/Sources/DeskController" <<'PY'
from pathlib import Path
import sys
src = Path(sys.argv[1])
# Strip side effects in the temporary copy, never change release sources.
def omit(s, start, end):
    a = s.index(start)
    return s[:a] + s[s.index(end, a):]
v = omit((src/'DeskControllerApp.swift').read_text(), '@main\n', 'private struct PendingEnrollment')
v = omit(v, '        .task {\n            let show = openWindow', '        .onChange(of: model.settings, initial: true)')
assert 'await model.checkUpdate(serverHint: hostMonitor.hostServer)\n            if let profile' not in v
Path('Monitor.swift').write_text((src/'HostSessionMonitor.swift').read_text().replace("DeskReception().enabled", "true").replace('private(set) var', 'var'))
Path('View.swift').write_text(v.replace("DeskReception().enabled", "true").replace('private struct ControllerView:', 'struct ControllerView:').replace('private(set) var', 'var'))
Path('Settings.swift').write_text(omit((src/'SettingsView.swift').read_text(), '        .task(id: trimmedServer)', '        .onChange(of: trimmedAccount)'))
Path('Model.swift').write_text((src/'ControllerModel.swift').read_text().replace('private(set) var devices:', 'var devices:'))
PY
swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  -module-cache-path "$work/modules" -I "$root/.build/debug/Modules" \
  "$root"/.build/debug/DeskCore.build/*.swift.o View.swift Settings.swift Model.swift Monitor.swift \
  "$root"/Sources/DeskController/{HostAgentClient,HostIdentityRecoveryView,HostSetupView,NetworkCheckView,SupportView,DeskPrimaryButton,NativePlayer}.swift "$root"/scripts/interop/mac-layout.swift -o layout
env -i PATH=/usr/bin:/bin HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work" ./layout "$out"
