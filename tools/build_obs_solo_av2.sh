#!/usr/bin/env bash
# Build OBS Studio Solo AV2 plugin (anygpuav2_solo.so) on Linux x86-64.
# Requires: libobs-dev (or OBS headers), libvulkan-dev, g++.
set -euo pipefail
cd "$(dirname "$0")/.."
bash tools/build_solo_av2_core.sh

OBS_CFLAGS="${OBS_CFLAGS:-$(pkg-config --cflags libobs 2>/dev/null || echo -I/usr/include/obs)}"
OBS_LIBS="${OBS_LIBS:-$(pkg-config --libs libobs 2>/dev/null || echo -lobs)}"

mkdir -p build/obs-solo-av2
"${CXX:-g++}" -std=c++17 -O2 -fPIC -shared -Wall -Wextra -Werror -D_FILE_OFFSET_BITS=64 -pthread \
    -Isrc $OBS_CFLAGS \
    integrations/obs/solo_av2_obs.cpp build/libsolo_av2_core.a \
    -o build/obs-solo-av2/anygpuav2_solo.so \
    $OBS_LIBS -lvulkan -ldl

cp integrations/obs/record_av2.lua build/solo_av2.spv build/av2_tables.bin build/obs-solo-av2/
echo "Built build/obs-solo-av2/anygpuav2_solo.so"
echo "Install to: ~/.config/obs-studio/plugins/anygpuav2_solo/bin/64bit/anygpuav2_solo.so"
echo "Copy the Lua script, shader and table with the plugin. For MP4 set SOLO_AV2_FFMPEG or install anygpuav2_ffmpeg/ffmpeg beside it."
