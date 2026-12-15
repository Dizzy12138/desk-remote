#!/usr/bin/env bash
# Builds the Rust stream core (desk-stream-ffi) as static libraries for Apple platforms and packages
# stream/build/DeskStream.xcframework (header desk_stream.h + module map, Clang module `DeskStreamC`).
# Package.swift picks the framework up as the binary target DeskStreamC.
#
#   stream/build-apple.sh                 # macOS universal (arm64 + x86_64); iOS slices too if their targets are installed
#   DESK_STREAM_IOS=1 stream/build-apple.sh   # require iOS device + simulator slices
#   DESK_STREAM_IOS=0 stream/build-apple.sh   # macOS only
#
# Needs macOS with Xcode command line tools (xcodebuild, lipo) and rustup. Required rustup targets, added to the
# toolchain pinned by stream/rust-toolchain.toml (run `rustup target add` inside stream/):
#   macOS: aarch64-apple-darwin x86_64-apple-darwin
#   iOS:   aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
# Idempotent: rebuilds incrementally (cargo) and replaces the framework atomically. Env: PROFILE (release|debug).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here"
build="$here/build"
profile=${PROFILE:-release}
ios_mode=${DESK_STREAM_IOS:-auto}
macos_targets=(aarch64-apple-darwin x86_64-apple-darwin)
ios_device_targets=(aarch64-apple-ios)
ios_sim_targets=(aarch64-apple-ios-sim x86_64-apple-ios)
# Keep in step with Package.swift `platforms` so the linker does not warn about newer objects.
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-14.0}
export IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET:-17.0}

log() { printf '[build-apple] %s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

log "rustup targets used: macOS ${macos_targets[*]}; iOS (optional) ${ios_device_targets[*]} ${ios_sim_targets[*]}"
log "install with (inside stream/, for its pinned toolchain): rustup target add ${macos_targets[*]} ${ios_device_targets[*]} ${ios_sim_targets[*]}"

[[ "$(uname -s)" == Darwin ]] || die "this script runs on macOS (it needs xcodebuild and lipo)"
for tool in cargo rustup xcodebuild lipo; do
  command -v "$tool" >/dev/null || die "$tool not found"
done
[[ "$profile" == release || "$profile" == debug ]] || die "PROFILE must be release or debug"
case "$ios_mode" in auto|0|1) ;; *) die "DESK_STREAM_IOS must be auto, 0 or 1" ;; esac

installed=$(rustup target list --installed)
has_targets() {
  local t
  for t in "$@"; do grep -qx "$t" <<<"$installed" || return 1; done
}
has_targets "${macos_targets[@]}" || die "missing rustup targets; run: rustup target add ${macos_targets[*]}"
with_ios=0
if [[ "$ios_mode" != 0 ]]; then
  if has_targets "${ios_device_targets[@]}" "${ios_sim_targets[@]}"; then
    with_ios=1
  elif [[ "$ios_mode" == 1 ]]; then
    die "missing iOS rustup targets; run: rustup target add ${ios_device_targets[*]} ${ios_sim_targets[*]}"
  else
    log "iOS targets not installed: building the macOS slice only"
  fi
fi

# One staticlib per target. `cargo rustc --crate-type staticlib` skips the cdylib/rlib the crate also declares.
build_target() {
  local target=$1
  local flags=(--locked -p desk-stream-ffi --lib --crate-type staticlib --target "$target")
  [[ "$profile" == release ]] && flags+=(--release)
  log "cargo rustc ($profile) for $target"
  local out="$build/cargo-$target.log"
  if ! cargo rustc "${flags[@]}" -- --print native-static-libs 2>"$out"; then
    cat "$out" >&2
    die "cargo failed for $target"
  fi
  # The system libraries the staticlib needs (Package.swift links them for DeskStream).
  sed -n 's/.*native-static-libs: /[build-apple]   links: /p' "$out" >&2
  [[ -f "target/$target/$profile/libdesk_stream.a" ]] || die "no staticlib for $target"
}

mkdir -p "$build"
targets=("${macos_targets[@]}")
(( with_ios )) && targets+=("${ios_device_targets[@]}" "${ios_sim_targets[@]}")
for target in "${targets[@]}"; do build_target "$target"; done

staging=$(mktemp -d "$build/.staging.XXXXXX")
trap 'rm -rf "$staging"' EXIT

# Headers: the generated C header plus a module map so Swift can `import DeskStreamC`.
mkdir -p "$staging/include"
cp crates/desk-stream-ffi/include/desk_stream.h "$staging/include/"
cat >"$staging/include/module.modulemap" <<'EOF'
module DeskStreamC {
    header "desk_stream.h"
    export *
}
EOF

lib_for() { printf '%s' "target/$1/$profile/libdesk_stream.a"; }
fat() { # fat <output dir> <targets...>
  local out=$1; shift
  local libs=() t
  for t in "$@"; do libs+=("$(lib_for "$t")"); done
  mkdir -p "$out"
  lipo -create "${libs[@]}" -output "$out/libdesk_stream.a"
  lipo -info "$out/libdesk_stream.a" >&2
}

fat "$staging/macos" "${macos_targets[@]}"
args=(-library "$staging/macos/libdesk_stream.a" -headers "$staging/include")
if (( with_ios )); then
  fat "$staging/ios" "${ios_device_targets[@]}"
  fat "$staging/ios-sim" "${ios_sim_targets[@]}"
  args+=(-library "$staging/ios/libdesk_stream.a" -headers "$staging/include")
  args+=(-library "$staging/ios-sim/libdesk_stream.a" -headers "$staging/include")
fi

xcodebuild -create-xcframework "${args[@]}" -output "$staging/DeskStream.xcframework" >&2
# Replace the previous framework in one step.
rm -rf "$build/DeskStream.xcframework.old"
[[ -d "$build/DeskStream.xcframework" ]] && mv "$build/DeskStream.xcframework" "$build/DeskStream.xcframework.old"
mv "$staging/DeskStream.xcframework" "$build/DeskStream.xcframework"
rm -rf "$build/DeskStream.xcframework.old"

abi=$(sed -n 's/^#define DS_ABI_VERSION \([0-9]*\)$/\1/p' crates/desk-stream-ffi/include/desk_stream.h)
log "built $build/DeskStream.xcframework (ABI $abi, $profile, slices: macOS$( (( with_ios )) && printf ', iOS, iOS simulator'))"
