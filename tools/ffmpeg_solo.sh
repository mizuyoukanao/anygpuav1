#!/usr/bin/env bash
# Build static FFmpeg with native anygpu_solo_av1 encoder on Windows (MSYS2 + MSVC x64).
set -eu
export PATH="/usr/bin:$PATH"
root="$(cygpath -m "$PWD")"
vctools="$(cygpath -u "$VCToolsInstallDir")/bin/Hostx64/x64"
export PATH="$vctools:/usr/bin:$PATH"
export VSLANG=1033
export LIB="$(cygpath -w "$root/build");$VULKAN_SDK\Lib;$LIB"

src_dir="$root/build/ffmpeg-solo-src"
bld_dir="$root/build/ffmpeg-solo"
mkdir -p "$bld_dir"
cd "$bld_dir"

if [[ ! -f ffbuild/config.mak || "${1:-}" == configure ]]; then
    bash "$src_dir/configure" --toolchain=msvc --arch=x86_64 --target-os=win64 \
      --disable-autodetect --disable-doc --disable-debug --disable-network --disable-x86asm \
      --disable-everything --disable-ffplay --disable-avdevice \
      --enable-ffmpeg --enable-ffprobe \
      --enable-protocol=file,pipe \
      --enable-demuxer=rawvideo,yuv4mpegpipe,ivf,mov,matroska,wav \
      --enable-decoder=rawvideo,wrapped_avframe,av1,pcm_s16le,pcm_f32le,aac \
      --enable-encoder=anygpu_solo_av1,aac,pcm_s16le \
      --enable-muxer=ivf,mp4,matroska,webm,null \
      --enable-parser=av1,aac \
      --enable-bsf=av1_metadata,extract_extradata \
      --enable-filter=buffer,buffersink,format,null,scale,abuffer,abuffersink,aformat,anull,aresample \
      --extra-cflags="-MD -utf-8 -I$root/src" \
      --extra-libs="solo_core.lib vulkan-1.lib" > configure.log 2>&1
fi

make -j8 ffmpeg.exe ffprobe.exe > make.log 2>&1
./ffmpeg.exe -hide_banner -encoders | grep anygpu_solo_av1
