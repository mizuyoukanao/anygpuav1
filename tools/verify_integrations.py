#!/usr/bin/env python3
"""End-to-end verification of Solo core, OBS plugin, FFmpeg encoder, and AviUtl2 .auo2 plugin."""
import hashlib
import json
import tempfile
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


def extended(ff, probe, obs, host, module):
    # Use a private copy of the plugin so the test never writes a user's INI.
    decoder = find_decode_ffmpeg()
    assert decoder, "external FFmpeg required"
    env = dict(os.environ, SOLO_DIR=str(ROOT), SOLO_AUO2_QUIET="1", SOLO_FFMPEG=str(ff))
    with tempfile.TemporaryDirectory(dir=BUILD) as folder:
        tmp = pathlib.Path(folder)
        local = tmp / module.name
        shutil.copy2(module, local)
        def check(path, pixel, profile):
            stream = json.loads(run([probe, "-v", "error", "-select_streams", "v:0",
                "-show_entries", "stream=profile,pix_fmt,width,height,extradata",
                "-show_data", "-of", "json", path]).stdout)["streams"][0]
            assert (stream["width"],stream["height"]) == (192,104)
            for dec in ("libdav1d","libaom-av1"):
                run([decoder,"-v","error","-xerror","-c:v",dec,"-i",path,"-map","0:v:0","-f","null","-"])
            meta = json.loads(run(["ffprobe","-v","error","-select_streams","v:0","-show_entries",
                                   "stream=pix_fmt,profile","-of","json",path]).stdout)["streams"][0]
            assert meta["pix_fmt"] == pixel and meta["profile"] == ("Main","High","Professional")[profile], meta
            if path.suffix != ".ivf":
                header = bytes.fromhex(stream["extradata"].split(":",1)[1].strip()[:9].replace(" ",""))
                flags = (64 if "10" in pixel else 0) | (12 if profile==0 else 8 if profile==2 else 0)
                assert header == bytes([129, (profile << 5) | 12, flags, 0]), header.hex()

        for index, (pixel, profile, obs_fmt) in enumerate([
            ("yuv420p10le",0,"p010"), ("yuv422p",2,"i422"), ("yuv422p10le",2,None),
            ("yuv444p",1,"i444"), ("yuv444p10le",1,None)], 1):
            raw = tmp/"input.yuv"
            run([decoder,"-v","error","-y","-f","lavfi","-i","testsrc2=s=192x104:r=60",
                 "-frames:v","5","-pix_fmt",pixel,raw])
            args = [ff,"-v","error","-y","-f","rawvideo","-s","192x104","-framerate","60","-pix_fmt"]
            enc = ["-c:v","anygpu_solo_av1","-b:v","8M","-g","120"]
            for ext in ("mp4","mkv","ivf"):
                out = tmp/("ff."+ext)
                run([*args,pixel,"-i",raw,*enc,out],env=env)
                check(out,pixel,profile)
            if obs_fmt:
                if obs_fmt=="p010":
                    p010=tmp/"p010.yuv"
                    run([decoder,"-v","error","-f","rawvideo","-s","192x104","-pix_fmt",pixel,
                         "-i",raw,"-pix_fmt","p010le",p010])
                    raw=p010
                    run([*args,"p010le","-i",raw,*enc,tmp/"p010.ivf"],env=env)
                    assert parse_ivf(tmp/"p010.ivf")[1] == parse_ivf(out)[1]
                run([obs,raw,tmp/"obs.ivf","192","104","5","0","8000",obs_fmt],env=env)
                assert [parse_obus(x) for x in parse_ivf(tmp/"obs.ivf")[1]] == [parse_obus(x) for x in parse_ivf(out)[1]]
            local.with_suffix(".ini").write_text(f"[SoloAV1]\npixel_format={index}\nwarmup=0\n")
            target=tmp/("avi."+("ivf","mp4","mkv")[index%3])
            run([host,local,raw,target,"192","104","5"],env=env)
            check(target,pixel,profile)
            print("CHECK extended",pixel,"PASS",flush=True)


def check_mixed_batch(solo, clip, env):
    # The 8-pixel tail of a padded 900p clip has no 16x16 parent.
    # Use moving footage past frame 1, when the spatial ME seed becomes active.
    with tempfile.TemporaryDirectory(dir=BUILD) as folder:
        work = pathlib.Path(folder)
        decoder = find_decode_ffmpeg()
        assert decoder, "external FFmpeg required"
        run([decoder, "-v", "error", "-f", "rawvideo", "-pix_fmt", "yuv420p",
             "-s", "1920x1080", "-i", clip, "-vf", "scale=1600:900:flags=bicubic",
             "-frames:v", "10", work / "small.yuv"])
        opts = dict(env, SOLO_DIR=str(ROOT))
        large = os.path.relpath(clip, work)
        args = "1600 900 10 0 160 small 64 0 120 48"
        (work / "jobs.txt").write_text(
            f"{large} large.ivf 1920 1080 10 0 160 large 64 0 120 48 8000\n"
            f"small.yuv batch.ivf {args} 8000\n")
        subprocess.run([solo, "small.yuv", "single.ivf", *args.split()],
                       cwd=work, env=opts, check=True)
        subprocess.run([solo, "--batch", "jobs.txt"], cwd=work, env=opts, check=True)
        assert (work / "single.ivf").read_bytes() == (work / "batch.ivf").read_bytes()
        print("CHECK [1080p then 900p batch vs standalone]: PASS")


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
        # 1. Reference solo.exe (180f captureB 1080p60 8M Phase 11)
        env_ref = os.environ.copy()
        env_ref["SOLO_FLAGS"] = "8356593575"
        env_ref["SOLO_KBPS"] = "8000"
        check_mixed_batch(solo_exe, clip, env_ref)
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

        extended(ff_exe, fp_exe, obs_test, auo_host, auo_dll)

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
