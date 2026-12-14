#!/bin/bash
# One local synthetic HEVC encode/decode test. No GUI, capture, external service, or recording.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
work="$(mktemp -d /private/tmp/desk-video-codec.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -O -swift-version 5 -module-cache-path "$work/modules" video-codec.swift -o "$work/codec"
"$work/codec"
