#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
CXX="${CXX:-g++}"
AR="${AR:-ar}"
$CXX -std=c++17 -O2 -fPIC -Wall -Wextra -Isrc -c src/solo_core.cpp -o build/solo_core.o
$AR rcs build/libsolo_core.a build/solo_core.o
echo "Built build/libsolo_core.a"
