#!/usr/bin/env bash
# Run in a UCRT64 login shell, with the pristine source archive extracted.
set -euo pipefail
[[ ${MSYSTEM:-} == UCRT64 ]] || { echo "Requires MSYS2 UCRT64" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
source_root=$(cd "${1:?Sunshine source directory}" && pwd)
ffmpeg=$(realpath "${2:?Windows-AMD64-ffmpeg.tar.gz}")
npm=$(cygpath -m "${3:?native Windows npm.cmd}")
cd "$source_root"
test -f "$npm"
echo "ee79a7a295e8fbd24305a3f4ec94a06f550e0b52f49cb1c4535f649e2dd8b234  $ffmpeg" | sha256sum -c -
build=cmake-build-win
mkdir -p "$build/prepared"
tar -xzf "$ffmpeg" -C "$build/prepared"
test -s "$build/prepared/ffmpeg/lib/libavcodec.a"
if git apply --check "$here/windows-desktop.patch"; then
    git apply "$here/windows-desktop.patch"
else
    git apply --reverse --check "$here/windows-desktop.patch"
fi
export BRANCH=desk-desktop BUILD_VERSION=2026.914.233613 COMMIT=63d35f702ee9e362e43263742981836ec0710384
cmake -S . -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DDOTNET_EXECUTABLE:FILEPATH=OFF -DNPM="$npm" -DSUNSHINE_ASSETS_DIR=assets \
    -DBUILD_DOCS=OFF -DBUILD_TESTS=OFF -DSUNSHINE_ENABLE_TRAY=OFF \
    -DFFMPEG_PREPARED_BINARIES="$(cygpath -am "$build/prepared/ffmpeg")"
cmake --build "$build" --target sunshine --parallel "${DESK_BUILD_JOBS:-4}"
sha256sum "$build/sunshine.exe"
