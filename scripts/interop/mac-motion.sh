#!/bin/bash
# Full-screen motion source on the Mac host for fps-soak.py win-to-mac. No capture, network or input.
# Usage: scripts/interop/mac-motion.sh <seconds> <new csv path>
set -euo pipefail
umask 077
[[ $# -eq 2 && ! -e "$2" ]] || { echo "usage: $0 <seconds> <new csv path>" >&2; exit 2; }
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
work="$(mktemp -d /private/tmp/desk-mac-motion.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$work/modules" \
    mac-motion.swift -o "$work/motion"
"$work/motion" "$1" "$2"
