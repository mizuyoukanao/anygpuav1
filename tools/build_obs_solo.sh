#!/usr/bin/env bash
# Build OBS Studio Solo AV1 plugin (anygpuav1_solo.so) on Linux x86-64.
# Requires: libobs-dev (or OBS headers), libvulkan-dev, g++.
set -euo pipefail
cd "$(dirname "$0")/.."
bash tools/build_solo_core.sh

OBS_CFLAGS="${OBS_CFLAGS:-$(pkg-config --cflags libobs 2>/dev/null || echo -I/usr/include/obs)}"
OBS_LIBS="${OBS_LIBS:-$(pkg-config --libs libobs 2>/dev/null || echo -lobs)}"

mkdir -p build/obs-solo
g++ -std=c++17 -O2 -fPIC -shared -Wall -Wextra \
    -Isrc $OBS_CFLAGS \
    integrations/obs/solo_obs.cpp build/libsolo_core.a \
    -o build/obs-solo/anygpuav1_solo.so \
    $OBS_LIBS -lvulkan -ldl

echo "Built build/obs-solo/anygpuav1_solo.so"
echo "Install to: ~/.config/obs-studio/plugins/anygpuav1_solo/bin/64bit/anygpuav1_solo.so"
echo "Copy build/solo_v2.spv, build/solo_v2_dp4a.spv and build/av1_tables_v2.bin into the same directory."
