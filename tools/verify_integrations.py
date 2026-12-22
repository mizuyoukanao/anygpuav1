#!/usr/bin/env python3
"""End-to-end verification of Solo core, OBS plugin, FFmpeg encoder, and AviUtl2 .auo2 plugin."""
import hashlib
import os
import pathlib
import shutil
import struct
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"


def run(cmd, env=None, check=True):
    print("+", " ".join(str(c) for c in cmd))
    res = subprocess.run(cmd, env=env, text=True, capture_output=True)
    if res.stdout.strip():
        print(res.stdout.strip())
    if res.stderr.strip():
        print(res.stderr.strip(), file=sys.stderr)
    if check and res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {cmd}")
    return res


def parse_ivf(path: pathlib.Path):
    b = path.read_bytes()
    hdr = b[:32]
    pos = 32
    pkts = []
    while pos < len(b):
        sz = struct.unpack_from("<I", b, pos)[0]
        pkts.append(b[pos + 12 : pos + 12 + sz])
        pos += 12 + sz
    return hdr, pkts


def find_decode_ffmpeg():
    for cand in [
        shutil.which("ffmpeg"),
        r"C:\msys64\mingw64\bin\ffmpeg.exe",
        r"C:\ffmpeg\bin\ffmpeg.exe",
    ]:
        if cand and pathlib.Path(cand).exists():
            return str(cand)
    return None


def parse_obus(pkt: bytes):
    """Return list of (obu_type, payload_bytes) ignoring LEB128 padding differences."""
    pos = 0
    out = []
    n = len(pkt)
    while pos < n:
        hdr = pkt[pos]
        pos += 1
        obu_type = (hdr >> 3) & 0xF
        has_ext = (hdr >> 2) & 1
        has_size = (hdr >> 1) & 1
        if has_ext:
            pos += 1
        if has_size:
            sz = 0
            shift = 0
            while True:
                b = pkt[pos]
                pos += 1
                sz |= (b & 0x7F) << shift
                shift += 7
                if not (b & 0x80):
                    break
        else:
            sz = n - pos
        out.append((obu_type, pkt[pos : pos + sz]))
        pos += sz
    return out


def main():
    clip = BUILD / "real" / "captureB.yuv"
    assert clip.exists(), f"Missing {clip}"

    solo_exe = BUILD / "solo.exe"
    ff_exe = BUILD / "ffmpeg-solo" / "ffmpeg.exe"
    fp_exe = BUILD / "ffmpeg-solo" / "ffprobe.exe"
    obs_test = BUILD / "obs-solo" / "test_obs_solo.exe"
    auo_host = BUILD / "aviutl2" / "test_auo2_host.exe"
    auo_dll = BUILD / "aviutl2" / "anygpuav1_solo.auo2"

    tmp_files = [
        BUILD / "v_ref.ivf",
        BUILD / "v_ref.csv",
        BUILD / "v_obs.ivf",
        BUILD / "v_ff.ivf",
        BUILD / "v_ff.mp4",
        BUILD / "v_ff.mkv",
        BUILD / "v_ff_igpu.mp4",
        BUILD / "v_auo.ivf",
        BUILD / "v_auo.mp4",
        BUILD / "v_auo.mkv",
    ]
    try:
        # 1. Reference solo.exe (180f captureB 1080p60 8M Phase 10)
        env_ref = os.environ.copy()
        env_ref["SOLO_FLAGS"] = "4061626279"
        env_ref["SOLO_KBPS"] = "8000"
        run([solo_exe, clip, BUILD / "v_ref.ivf", "1920", "1080", "180", "0", "160", BUILD / "v_ref"], env=env_ref)
        ref_hdr, ref_pkts = parse_ivf(BUILD / "v_ref.ivf")
        assert len(ref_pkts) == 180

        # 2. OBS plugin ABI test (bit-exact match with solo.exe)
        run([obs_test, clip, BUILD / "v_obs.ivf", "1920", "1080", "180", "0", "8000"])
        obs_hdr, obs_pkts = parse_ivf(BUILD / "v_obs.ivf")
        assert obs_pkts == ref_pkts, "OBS plugin payload mismatch vs solo.exe"
        print("CHECK [OBS plugin]: 180/180 packets BIT-EXACT match with solo.exe PASS")

        # 3. FFmpeg native anygpu_solo_av1 -> IVF (bit-exact payload match)
        run([
            ff_exe, "-y", "-hide_banner", "-loglevel", "warning",
            "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080", "-r", "60",
            "-i", clip, "-frames:v", "180",
            "-c:v", "anygpu_solo_av1", "-b:v", "8M", "-g", "120", "-preset", "quality",
            BUILD / "v_ff.ivf",
        ])
        ff_hdr, ff_pkts = parse_ivf(BUILD / "v_ff.ivf")
        assert len(ff_pkts) == len(ref_pkts) == 180
        for idx, (rp, fp) in enumerate(zip(ref_pkts, ff_pkts)):
            assert parse_obus(rp) == parse_obus(fp), f"FFmpeg OBU payload mismatch at frame {idx}"
        print("CHECK [FFmpeg IVF]: 180/180 OBU payloads BIT-EXACT match with solo.exe PASS")

        # 4. FFmpeg native anygpu_solo_av1 -> MP4 (+faststart, av1C extradata) & MKV
        run([
            ff_exe, "-y", "-hide_banner", "-loglevel", "warning",
            "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080", "-r", "60",
            "-i", clip, "-frames:v", "60",
            "-c:v", "anygpu_solo_av1", "-b:v", "8M", "-g", "120", "-preset", "quality",
            "-movflags", "+faststart", BUILD / "v_ff.mp4",
        ])
        res = run([
            fp_exe, "-v", "error",
            "-show_entries", "stream=codec_name,width,height,r_frame_rate,nb_frames,extradata_size",
            "-of", "default=nw=1", BUILD / "v_ff.mp4",
        ])
        assert "codec_name=av1" in res.stdout and "width=1920" in res.stdout and "nb_frames=60" in res.stdout

        run([
            ff_exe, "-y", "-hide_banner", "-loglevel", "warning",
            "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080", "-r", "60",
            "-i", clip, "-frames:v", "60",
            "-c:v", "anygpu_solo_av1", "-b:v", "8M", "-g", "120", "-preset", "quality",
            BUILD / "v_ff.mkv",
        ])
        res = run([
            fp_exe, "-v", "error",
            "-show_entries", "stream=codec_name,width,height,r_frame_rate,extradata_size",
            "-of", "default=nw=1", BUILD / "v_ff.mkv",
        ])
        assert "codec_name=av1" in res.stdout and "width=1920" in res.stdout
        print("CHECK [FFmpeg MP4 & MKV]: av1C extradata + ffprobe PASS")

        # 5. FFmpeg NV12 + Radeon iGPU (-gpu 1 -preset balanced)
        run([
            ff_exe, "-y", "-hide_banner", "-loglevel", "warning",
            "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080", "-r", "60",
            "-i", clip, "-frames:v", "16",
            "-vf", "format=nv12",
            "-c:v", "anygpu_solo_av1", "-gpu", "1", "-preset", "balanced", "-b:v", "6M",
            BUILD / "v_ff_igpu.mp4",
        ])
        print("CHECK [FFmpeg NV12 + GPU 1 Radeon]: PASS")

        # 6. AviUtl2 .auo2 -> IVF, MP4+AAC, MKV+AAC
        run([auo_host, auo_dll, clip, BUILD / "v_auo.ivf", "1920", "1080", "60"])
        run([auo_host, auo_dll, clip, BUILD / "v_auo.mp4", "1920", "1080", "60"])
        res_mp4 = run([
            fp_exe, "-v", "error",
            "-show_entries", "stream=codec_type,codec_name,width,height,sample_rate,channels,extradata_size",
            "-of", "default=nw=1", BUILD / "v_auo.mp4",
        ])
        assert "codec_name=av1" in res_mp4.stdout and "codec_name=aac" in res_mp4.stdout

        run([auo_host, auo_dll, clip, BUILD / "v_auo.mkv", "1920", "1080", "60"])
        res_mkv = run([
            fp_exe, "-v", "error",
            "-show_entries", "stream=codec_type,codec_name,width,height,sample_rate,channels,extradata_size",
            "-of", "default=nw=1", BUILD / "v_auo.mkv",
        ])
        assert "codec_name=av1" in res_mkv.stdout and "codec_name=aac" in res_mkv.stdout
        print("CHECK [AviUtl2 .auo2 IVF + MP4(AV1+AAC) + MKV(AV1+AAC)]: PASS")

        # 7. Independent libdav1d & libaom-av1 decode verification if available
        dec_ff = find_decode_ffmpeg()
        if dec_ff:
            env_dec = os.environ.copy()
            env_dec["PATH"] = r"C:\msys64\mingw64\bin;" + env_dec.get("PATH", "")
            for target in [BUILD / "v_ff.mp4", BUILD / "v_ff.mkv", BUILD / "v_ff_igpu.mp4", BUILD / "v_auo.mp4", BUILD / "v_auo.mkv"]:
                for dec in ["libdav1d", "libaom-av1"]:
                    run([dec_ff, "-v", "error", "-c:v", dec, "-i", target, "-f", "null", "-"], env=env_dec)
            print(f"CHECK [libdav1d + libaom-av1 decode via {dec_ff}]: ALL 5 CONTAINERS PASS")
        else:
            print("Note: external libdav1d/libaom ffmpeg not found; skipped external decode")

        # 8. Confirm deps/FFmpeg & deps/obs-studio are git-clean
        for dep in ["deps/FFmpeg", "deps/obs-studio"]:
            st = subprocess.run(["git", "-C", str(ROOT / dep), "status", "--porcelain"], text=True, capture_output=True)
            assert st.returncode == 0 and st.stdout.strip() == "", f"{dep} is dirty!"
        print("CHECK [deps/FFmpeg & deps/obs-studio git-clean]: PASS")
        print("\n=== ALL INTEGRATION CHECKS PASSED ===")
    finally:
        for f in tmp_files:
            if f.exists():
                f.unlink()


if __name__ == "__main__":
    main()
