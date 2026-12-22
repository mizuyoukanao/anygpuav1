#!/usr/bin/env python3
"""Idempotently patch an external FFmpeg source tree to add ff_anygpu_solo_av1_encoder.
Never run this against deps/FFmpeg; pass a separate working copy (e.g. build/ffmpeg-solo-src).
"""
import pathlib
import shutil
import sys


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: apply_ffmpeg_patch.py <ffmpeg-source-dir>", file=sys.stderr)
        return 2
    src_dir = pathlib.Path(sys.argv[1]).resolve()
    repo_root = pathlib.Path(__file__).resolve().parents[2]
    deps_ff = (repo_root / "deps" / "FFmpeg").resolve()
    if src_dir == deps_ff:
        print("ERROR: refusing to modify deps/FFmpeg in place; use a working copy!", file=sys.stderr)
        return 1

    enc_src = repo_root / "integrations" / "ffmpeg" / "anygpu_solo_enc.c"
    shutil.copy2(enc_src, src_dir / "libavcodec" / "anygpu_solo_enc.c")

    # 1. Register in libavcodec/allcodecs.c
    allcodecs = src_dir / "libavcodec" / "allcodecs.c"
    text = allcodecs.read_text(encoding="utf-8")
    decl = "extern const FFCodec ff_anygpu_solo_av1_encoder;\n"
    if decl not in text:
        anchor = "extern const FFCodec ff_apng_encoder;\n"
        if anchor not in text:
            raise RuntimeError("anchor not found in libavcodec/allcodecs.c")
        text = text.replace(anchor, decl + anchor, 1)
        with open(allcodecs, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)

    # 2. Add object rule to libavcodec/Makefile
    makefile = src_dir / "libavcodec" / "Makefile"
    mtext = makefile.read_text(encoding="utf-8")
    rule = "OBJS-$(CONFIG_ANYGPU_SOLO_AV1_ENCODER) += anygpu_solo_enc.o\n"
    if rule not in mtext:
        manchor = "OBJS-$(CONFIG_APNG_ENCODER)"
        idx = mtext.find(manchor)
        if idx < 0:
            raise RuntimeError("anchor not found in libavcodec/Makefile")
        mtext = mtext[:idx] + rule + mtext[idx:]
        with open(makefile, "w", encoding="utf-8", newline="\n") as f:
            f.write(mtext)

    print(f"Patched FFmpeg tree at {src_dir} with anygpu_solo_av1 encoder.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
