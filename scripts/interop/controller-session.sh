#!/bin/bash
# Run on macOS with the Swift 6 toolchain. No app build, installation, VPN or user credentials.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d /private/tmp/desk-controller.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
args=()
if [[ $# -ne 0 ]]; then
    [[ $# -ge 2 && $# -le 4 && "$2" = /* && -f "$2/pair-once.txt" ]] || exit 2
    args=("$1" "$2/pair-once.txt" "$root/local/vendor/Moonlight.app/Contents/MacOS/Moonlight")
    case "$1" in
        --live-loss) [[ $# -eq 2 && ! -e "$2/native-1080p60.ready" ]] || exit 2 ;;
        --live-native)
            # Optional fourth argument: the fixed tier for fps-soak.py (the Windows desktop stays native 1080p).
            duration="${3:-180}" tier="${4:-1080p60}"
            [[ $# -le 4 && -f "$2/native-1080p60.ready" && "$duration" =~ ^[1-9][0-9]{1,2}$ ]] || exit 2
            [[ "$tier" =~ ^(1080p60|1440p60|2160p60)$ ]] || exit 2
            (( duration >= 60 && duration <= 420 )) || exit 2
            args+=("$duration" "$tier") ;;
        *) exit 2 ;;
    esac
fi
cd "$work"
export HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work"
flags=(-swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$work/modules")
swiftc "${flags[@]}" -module-name DeskCore -emit-module -emit-library -static \
    "$root"/Sources/DeskCore/*.swift -o libDeskCore.a
swiftc "${flags[@]}" -I . -L . -lDeskCore \
    "$root"/Sources/DeskController/{ControllerModel,HostAgentClient,NativePlayer}.swift \
    "$root/scripts/interop/controller-session.swift" -o controller-test
env -i PATH=/usr/bin:/bin HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work" \
    NO_PROXY=127.0.0.1,localhost python3 -I "$root/scripts/interop/controller-session.py" ./controller-test ${args[@]+"${args[@]}"}
