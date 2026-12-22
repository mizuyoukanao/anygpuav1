#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
mkdir -p build
rebuild=0
case "$*" in
    "") ;;
    --rebuild-shaders) rebuild=1 ;;
    *) echo "usage: bash tools/build_solo.sh [--rebuild-shaders]" >&2; exit 2 ;;
esac

if [[ -z ${CXX:-} ]]; then
    if command -v g++ >/dev/null; then CXX=g++; else CXX=clang++; fi
fi
hints() {
    cat >&2 <<'EOF'
Install a C++17 compiler, Vulkan headers and loader:
  apt install g++ libvulkan-dev
  dnf install gcc-c++ vulkan-headers vulkan-loader-devel
  pacman -S gcc vulkan-headers vulkan-icd-loader
EOF
    exit 1
}
command -v "$CXX" >/dev/null || hints
probe=$(mktemp build/solo-probe.XXXXXXXX)
trap 'rm -f -- "$probe"' EXIT
"$CXX" -std=c++17 -x c++ - -o "$probe" -lvulkan <<'CPP' || hints
#include <vulkan/vulkan.h>
int main() { uint32_t count=0; return vkEnumerateInstanceLayerProperties(&count,nullptr); }
CPP

for file in build/{solo.spv,solo_v2.spv,solo_v2_dp4a.spv,av1_tables.bin,av1_tables_v2.bin}; do
    if [[ ! -s "$file" ]]; then rebuild=1; fi
done
if (( rebuild )); then
    for tool in python3 glslc spirv-val; do
        command -v "$tool" >/dev/null || {
            echo "Missing $tool. Install Python 3.9+, glslc (shaderc) and spirv-tools." >&2
            exit 1
        }
    done
    python3 tools/solo_tables.py --v1-only
    python3 tools/solo_v2_tables.py
fi
"$CXX" -std=c++17 -O3 -Wall -Wextra tools/solo.cpp -o build/solo -lvulkan -pthread
echo "Built build/solo with $CXX"
