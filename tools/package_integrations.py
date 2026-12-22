#!/usr/bin/env python3
"""Package verified Windows x64 OBS, FFmpeg, and AviUtl2 Solo AV1 plugins into reports/."""
import hashlib
import pathlib
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"
REPORTS = ROOT / "reports"

README_TXT = """AnyGPU Solo AV1 - Plugins Package (Windows x64)
================================================

Contents:
1. obs-studio/
   - anygpuav1_solo.dll, solo_v2.spv, solo_v2_dp4a.spv, av1_tables_v2.bin
   Copy all 3 files into OBS Studio's 64-bit plugins folder (e.g.
   C:\\Program Files\\obs-studio\\obs-plugins\\64bit\\ or
   %ProgramData%\\obs-studio\\plugins\\anygpuav1_solo\\bin\\64bit\\).

2. aviutl2/
   - anygpuav1_solo.auo2, solo_v2.spv, solo_v2_dp4a.spv, av1_tables_v2.bin
   Copy into AviUtl2's Plugins folder. For MP4/MKV + AAC output, also copy
   ffmpeg/ffmpeg.exe into the same folder (or ensure ffmpeg.exe is on PATH).

3. ffmpeg/
   - ffmpeg.exe, ffprobe.exe, solo_v2.spv, solo_v2_dp4a.spv, av1_tables_v2.bin
   Native FFmpeg build with -c:v anygpu_solo_av1 (MP4/MKV/IVF + AAC muxing).

4. ffmpeg-source-patch/
   - anygpu_solo_enc.c, apply_ffmpeg_patch.py, solo_api.h, solo_core.cpp
   Source files for building FFmpeg/OBS integrations on Windows or Linux.

5. docs/integrations.md
   Full setup, CLI, and troubleshooting guide.
"""


def main():
    REPORTS.mkdir(exist_ok=True)
    files = [
        # OBS Studio plugin
        (BUILD / "obs-solo" / "anygpuav1_solo.dll", "obs-studio/anygpuav1_solo.dll"),
        (BUILD / "solo_v2.spv", "obs-studio/solo_v2.spv"),
        (BUILD / "solo_v2_dp4a.spv", "obs-studio/solo_v2_dp4a.spv"),
        (BUILD / "av1_tables_v2.bin", "obs-studio/av1_tables_v2.bin"),
        # AviUtl2 plugin
        (BUILD / "aviutl2" / "anygpuav1_solo.auo2", "aviutl2/anygpuav1_solo.auo2"),
        (BUILD / "solo_v2.spv", "aviutl2/solo_v2.spv"),
        (BUILD / "solo_v2_dp4a.spv", "aviutl2/solo_v2_dp4a.spv"),
        (BUILD / "av1_tables_v2.bin", "aviutl2/av1_tables_v2.bin"),
        # FFmpeg native encoder build
        (BUILD / "ffmpeg-solo" / "ffmpeg.exe", "ffmpeg/ffmpeg.exe"),
        (BUILD / "ffmpeg-solo" / "ffprobe.exe", "ffmpeg/ffprobe.exe"),
        (BUILD / "solo_v2.spv", "ffmpeg/solo_v2.spv"),
        (BUILD / "solo_v2_dp4a.spv", "ffmpeg/solo_v2_dp4a.spv"),
        (BUILD / "av1_tables_v2.bin", "ffmpeg/av1_tables_v2.bin"),
        # Source & scripts for custom builds / Linux
        (ROOT / "src" / "solo_api.h", "ffmpeg-source-patch/solo_api.h"),
        (ROOT / "src" / "solo_core.cpp", "ffmpeg-source-patch/solo_core.cpp"),
        (ROOT / "integrations" / "ffmpeg" / "anygpu_solo_enc.c", "ffmpeg-source-patch/anygpu_solo_enc.c"),
        (ROOT / "integrations" / "ffmpeg" / "apply_ffmpeg_patch.py", "ffmpeg-source-patch/apply_ffmpeg_patch.py"),
        (ROOT / "integrations" / "obs" / "solo_obs.cpp", "ffmpeg-source-patch/solo_obs.cpp"),
        (ROOT / "tools" / "build_solo_core.sh", "ffmpeg-source-patch/build_solo_core.sh"),
        (ROOT / "tools" / "build_obs_solo.sh", "ffmpeg-source-patch/build_obs_solo.sh"),
        (ROOT / "tools" / "build_ffmpeg_solo.sh", "ffmpeg-source-patch/build_ffmpeg_solo.sh"),
        # Docs
        (ROOT / "docs" / "integrations.md", "docs/integrations.md"),
    ]
    for src, _ in files:
        if not src.exists():
            raise FileNotFoundError(f"Missing required artifact: {src}")

    h = hashlib.sha256()
    for src, arc in files:
        h.update(arc.encode("utf-8"))
        h.update(src.read_bytes())
    h.update(README_TXT.encode("utf-8"))
    short_hash = h.hexdigest()[:12]

    # Remove older Solo-Plugins-Windows-x64-*.zip if any
    for old in REPORTS.glob("Solo-Plugins-Windows-x64-*.zip"):
        old.unlink()

    out_zip = REPORTS / f"Solo-Plugins-Windows-x64-{short_hash}.zip"
    with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        zf.writestr("README.txt", README_TXT)
        for src, arc in files:
            zf.write(src, arc)

    zip_sha = hashlib.sha256(out_zip.read_bytes()).hexdigest()
    print(f"PACKAGED: {out_zip}")
    print(f"SIZE    : {out_zip.stat().st_size:,} bytes")
    print(f"SHA256  : {zip_sha}")


if __name__ == "__main__":
    main()
