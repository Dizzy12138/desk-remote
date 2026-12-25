#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
dest=$(mktemp -d "$PWD/.build/rtc-lab.XXXXXXXX")
cp .build/release/DeskRTC pair.py compare.py "$dest"
ditto .build/release/WebRTC.framework "$dest/WebRTC.framework"
cp Vendor/WebRTC.xcframework/LICENSE "$dest/WebRTC-LICENSE"
cd "$dest"
codesign --force -s - WebRTC.framework
codesign --verify --deep --strict WebRTC.framework
codesign --verify DeskRTC
COPYFILE_DISABLE=1 tar -czf ../DeskRTC-lab.tar.gz DeskRTC pair.py compare.py WebRTC.framework WebRTC-LICENSE
shasum -a 256 ../DeskRTC-lab.tar.gz
