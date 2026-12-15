#!/usr/bin/env bash
# C11 compile/link test of include/desk_stream.h against the desk-stream-ffi staticlib.
#
#   stream/crates/desk-stream-ffi/tests/c/run.sh                      # offline checks
#   stream/crates/desk-stream-ffi/tests/c/run.sh HOST PORT PIN SECS   # + pair and stream (see abi_smoke.c)
#
# Builds the staticlib (debug, or release with PROFILE=release), compiles abi_smoke.c with
# -std=c11 -pedantic -Werror, checks that the header also compiles as C++17, links with the
# native libraries rustc reports, and runs the binary with the given arguments.
# Env: CC (cc), CXX (c++), PROFILE (debug|release), OUT_DIR (target/c-smoke).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ffi_dir=$(cd "$here/../.." && pwd)
stream_dir=$(cd "$ffi_dir/../.." && pwd)
profile=${PROFILE:-debug}
out_dir=${OUT_DIR:-$stream_dir/target/c-smoke}
mkdir -p "$out_dir"

cargo_flags=(--quiet --color never --manifest-path "$stream_dir/Cargo.toml" -p desk-stream-ffi --lib --crate-type staticlib)
[[ "$profile" == release ]] && cargo_flags+=(--release)
# rustc prints the system libraries a staticlib needs; use them instead of guessing per OS.
# --color never: CARGO_TERM_COLOR=always (CI) would wrap the note in ANSI escapes and corrupt the last flag.
read -r -a native <<<"$(cargo rustc "${cargo_flags[@]}" -- --print native-static-libs 2>&1 \
  | sed -n 's/.*native-static-libs: //p' | tail -n 1)"
if (( ${#native[@]} == 0 )); then # cargo did not replay the note; fall back to the usual set
  if [[ "$(uname -s)" == Darwin ]]; then native=(-lSystem -lc -lm); else native=(-lpthread -ldl -lm -lrt -lutil); fi
fi
lib="$stream_dir/target/$profile/libdesk_stream.a"
[[ -f "$lib" ]] || { echo "staticlib not found: $lib" >&2; exit 1; }

"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -pedantic -I "$ffi_dir/include" \
  -o "$out_dir/abi_smoke" "$here/abi_smoke.c" "$lib" "${native[@]}"
# The header must stay valid C++ too (cpp_compat).
printf '#include "desk_stream.h"\nint main() { return ds_abi_version() >= DS_ABI_VERSION ? 0 : 1; }\n' \
  | "${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -pedantic -I "$ffi_dir/include" -x c++ -fsyntax-only -

"$out_dir/abi_smoke" "$@"
