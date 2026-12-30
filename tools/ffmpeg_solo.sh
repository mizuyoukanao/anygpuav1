#!/usr/bin/env bash
# Native MinGW64 binaries. Keep object files separate from old MSVC builds.
set -euo pipefail
export PATH="$PWD/deps/nasm-2.16.03:/mingw64/bin:/usr/bin:$PATH"
root="$(cygpath -m "$PWD")"
sdk="$(cygpath -m "$VULKAN_SDK")"
src_dir="$root/build/ffmpeg-solo-src"
bld_dir="$root/build/ffmpeg-mingw"
dav="$root/build/dav2d-mingw"
mkdir -p "$bld_dir" "$root/build/ffmpeg-solo"
nasm -v
setup=()
if [[ -f "$dav/build.ninja" ]]; then setup+=(--reconfigure); fi
CC=gcc meson setup "${setup[@]}" "$dav" deps/dav2d --buildtype=release --default-library=static \
    -Denable_asm=true -Denable_tests=false -Denable_tools=false -Dxxhash_muxer=disabled
ninja -C "$dav" -j10
cd "$bld_dir"
for core in solo_core solo_av2_core solo_av2_dec; do
    warnings=()
    if [[ "$core" == solo_av2_* ]]; then warnings=(-Wall -Wextra -Werror); fi
    g++ -std=c++17 -O2 "${warnings[@]}" -I"$root/src" -isystem "$sdk/Include" -c "$root/src/$core.cpp" -o "$core.o"
    ar rcs "lib$core.a" "$core.o"
done
if [[ ! -f ffbuild/config.mak || "${1:-}" == configure ]] || ! grep -q "^#define CONFIG_ANYGPU_SOLO_AV2_DEC_DECODER 1" config_components.h; then
    bash "$src_dir/configure" --arch=x86_64 --target-os=mingw32 --cc=gcc \
      --disable-autodetect --disable-doc --disable-debug --disable-network --disable-x86asm \
      --disable-everything --disable-avdevice --enable-sdl2 --enable-ffplay \
      --enable-ffmpeg --enable-ffprobe --enable-protocol=file,pipe \
      --enable-demuxer=rawvideo,yuv4mpegpipe,ivf,mov,matroska,wav,av2 \
      --enable-decoder=rawvideo,wrapped_avframe,av1,libdav2d,anygpu_solo_av2_dec,pcm_s16le,pcm_f32le,aac \
      --enable-encoder=anygpu_solo_av1,anygpu_solo_av2,rawvideo,aac,pcm_s16le \
      --enable-muxer=ivf,mp4,matroska,webm,null,av2,md5,rawvideo \
      --enable-parser=av1,aac --enable-bsf=av1_metadata,extract_extradata \
      --enable-filter=buffer,buffersink,format,null,scale,abuffer,abuffersink,aformat,anull,aresample,transpose,hflip,vflip,rotate,crop \
      --extra-cflags="-I../../src -I../../deps/dav2d/include" \
      --extra-ldflags="-L. -L../dav2d-mingw/src" \
      --extra-libs="-lsolo_core -lsolo_av2_core -lsolo_av2_dec -ldav2d -lstdc++ -lvulkan-1" > configure.log 2>&1
fi
# Re-link after changes to either static core.
touch "$src_dir/libavcodec/anygpu_solo_enc.c" "$src_dir/libavcodec/anygpu_solo_av2_enc.c"
make -j12 ffmpeg.exe ffprobe.exe ffplay.exe > make.log 2>&1
dest="$root/build/ffmpeg-solo"
cp ffmpeg.exe ffprobe.exe ffplay.exe "$dest/"
cp /mingw64/bin/{SDL2,libgcc_s_seh-1,libstdc++-6,libwinpthread-1}.dll "$dest/"
cp "$root"/build/{solo_v2.spv,solo_v2_dp4a.spv,solo_v2_ext.spv,av1_tables_v2_ext.bin,av1_tables_v2.bin,solo_av2.spv,solo_av2_dec.spv,av2_tables.bin} "$dest/"
"$dest/ffmpeg.exe" -hide_banner -encoders | grep anygpu_solo
"$dest/ffmpeg.exe" -hide_banner -decoders | grep libdav2d
"$dest/ffmpeg.exe" -hide_banner -decoders | grep anygpu_solo_av2_dec
