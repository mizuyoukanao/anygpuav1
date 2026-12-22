#!/usr/bin/env bash
# Build native FFmpeg with anygpu_solo_av1 encoder on Linux x86-64.
# Usage: bash tools/build_ffmpeg_solo.sh /path/to/ffmpeg-source [build-dir]
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
FFMPEG_SRC="${1:-$ROOT/build/ffmpeg-solo-src}"
BUILD_DIR="${2:-$ROOT/build/ffmpeg-solo}"

if [[ ! -d "$FFMPEG_SRC" ]]; then
    if [[ -d "$ROOT/deps/FFmpeg" ]]; then
        git clone --quiet --shared "$ROOT/deps/FFmpeg" "$FFMPEG_SRC"
    else
        echo "Provide an FFmpeg source directory as argument 1." >&2
        exit 2
    fi
fi

bash tools/build_solo_core.sh
python3 integrations/ffmpeg/apply_ffmpeg_patch.py "$FFMPEG_SRC"

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"
"$FFMPEG_SRC/configure" \
    --disable-doc --disable-debug --disable-ffplay --disable-avdevice \
    --enable-ffmpeg --enable-ffprobe \
    --enable-encoder=anygpu_solo_av1 \
    --extra-cflags="-I$ROOT/src" \
    --extra-ldflags="-L$ROOT/build" \
    --extra-libs="-lsolo_core -lvulkan -lstdc++ -ldl"
make -j"$(nproc)" ffmpeg ffprobe
./ffmpeg -hide_banner -encoders | grep anygpu_solo_av1
