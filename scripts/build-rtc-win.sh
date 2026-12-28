#!/bin/bash
# Builds the 2.0 media program for Windows into local/rtc-win: DeskRTC.exe and NOTICES.txt.
# Needs Rust (rtc-win/rust-toolchain.toml picks the version) and mingw-w64, on any system.
set -euo pipefail
cd "$(dirname "$0")/../rtc-win"
output="${DESK_RTC_DIR:-$PWD/../local/rtc-win}"
target=x86_64-pc-windows-gnu
cargo build --locked --release --target "$target"
mkdir -p "$output"
python3 -I notices.py "$target" > "$output/NOTICES.txt"
cp "${CARGO_TARGET_DIR:-target}/$target/release/DeskRTC.exe" "$output/DeskRTC.exe"
printf '%s\n' "$output/DeskRTC.exe"
