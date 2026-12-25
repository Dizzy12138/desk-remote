#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p Vendor
tmp=$(mktemp -d "$PWD/Vendor/tmp.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
if [[ $# == 0 ]]; then
  curl --fail --location --retry 3 https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159.xcframework.zip -o "$tmp/rtc.zip"
else
  cp "$1" "$tmp/rtc.zip"
fi
(cd "$tmp"; echo '34c3be7fbb40818e1f56215d58998811771692c8324d4583a1237ecc6fbaffa7  rtc.zip' | shasum -a256 -c -)
ditto -x -k "$tmp/rtc.zip" "$tmp"
test ! -e Vendor/WebRTC.xcframework
mv "$tmp/WebRTC.xcframework" Vendor/
