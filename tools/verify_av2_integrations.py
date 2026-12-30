"""Exercise the exact installed Windows binaries. No GUI, network or OBS profiles."""
import argparse
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import wave

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"
CLIP = BUILD / "real/captureB.yuv"
FFDIR = BUILD / "ffmpeg-solo"
FF = FFDIR / "ffmpeg.exe"
PLAYER = BUILD / "av2-player"
DAV = BUILD / "dav2d/tools/dav2d.exe"
AVIDIR = BUILD / "aviutl2-av2"
OBSDIR = BUILD / "obs-solo-av2"
PD = Path(os.environ["ProgramData"])
AVI = PD / "aviutl2/Plugin"
OBS = PD / "obs-studio/plugins/anygpuav2_solo/bin/64bit"
SYSTEM = os.environ["SystemRoot"]
ENV = dict(os.environ, PATH=SYSTEM + r"\System32;" + SYSTEM, SOLO_AUO2_QUIET="1",
           SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
for key in ("SOLO_DIR", "SOLO_AV2_KBPS", "SOLO_AV2_TILES", "SOLO_AV2_FFMPEG", "SOLO_AV2_REQUIRE_GPU", "SOLO_AV2_FORCE_FALLBACK"):
    ENV.pop(key, None)


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def run(*args, env=ENV, timeout=180):
    cmd = [str(arg) for arg in args]
    p = subprocess.run(cmd, cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=timeout, encoding="utf-8", errors="replace")
    check(p.returncode == 0, f"{cmd}: {p.returncode}\n{p.stdout}\n{p.stderr[-3000:]}")
    return p.stdout + p.stderr


def same(file, ref):
    check(file.read_bytes() == ref.read_bytes(), f"mismatch: {file} vs {ref}")


def strict(path):
    md5 = work / "strict.md5"
    if md5.exists():
        md5.unlink()
    run(DAV, "--strict", 1, "-i", path, "-o", md5)
    return md5.read_text().strip()


def decode(path, ref, frames, audio=False):
    info = json.loads(run(PLAYER / "ffprobe.exe", "-v", "error", "-count_frames", "-show_streams",
                          "-of", "json", path))["streams"]
    video = next(s for s in info if s["codec_type"] == "video")
    check(video["codec_name"] == "av2" and int(video["nb_read_frames"]) == frames and
          (video["width"], video["height"]) == (1920, 1080), (path, video))
    if audio:
        a = next(s for s in info if s["codec_type"] == "audio")
        check(a["codec_name"] == "aac" and a["sample_rate"] == "48000" and
              a["channels"] == 2 and int(a["nb_read_frames"]) >= frames * 0.7, a)
        check(int(video["extradata_size"]) == 25, video)
        payload = path.read_bytes()
        if path.suffix == ".mp4":
            check(b"av2C" in payload and b"pixi" in payload and b"colr" in payload and b"av02" in payload[:64] and video["codec_tag_string"] == "av02", path)
        else:
            check(b"V_AV2" in payload, path)
    if path.name.startswith("libobs."):
        check(len(info) == 1 + int(audio) and int(video["extradata_size"]) == 25, info)
        if audio:
            check(int(a["extradata_size"]) >= 2, a)
        if path.suffix == ".mp4":
            check(int(video["nb_frames"]) == frames, video)
    md5 = run(PLAYER / "ffmpeg.exe", "-v", "error", "-xerror", "-c:v", "libdav2d", "-i", path, "-map", "0:v:0",
              "-fps_mode", "passthrough", "-f", "md5", "-").strip()
    for ext in (["obu", "ivf"] if audio else [path.suffix[1:]]):
        elementary = path
        if audio:
            elementary = work / ("extract." + ext)
            run(PLAYER / "ffmpeg.exe", "-v", "error", "-y", "-i", path, "-map", "0:v:0",
                "-c:v", "copy", elementary)
        if ext == "ivf":
            data = elementary.read_bytes()
            check(data[:4] == b"DKIF" and data[8:12] == b"AV02", path)
            packets = bytearray()
            pos = 32
            while pos < len(data):
                n = struct.unpack_from("<I", data, pos)[0]
                packets += data[pos+12:pos+12+n]
                pos += n + 12
            check(pos == len(data) and packets == ref.read_bytes(), f"IVF packet mismatch: {path}")
        else:
            same(elementary, ref)
        check(md5 == "MD5=" + strict(elementary), f"strict decoder mismatch: {path} {ext}")
    if path.name.startswith("ff."):
        # Compare decoded planes including every frame. Require actual Vulkan
        # work on each adapter, then exercise replay on a non-key picture.
        def pixels(device, force=None):
            options = dict(ENV, SOLO_AV2_GPU=str(device),
                           SOLO_AV2_DEC_CACHE=str(work / f"gpu{device}.cache"))
            if force is None:
                options["SOLO_AV2_REQUIRE_GPU"] = "1"
            else:
                options.pop("SOLO_AV2_REQUIRE_GPU", None)
                options["SOLO_AV2_FORCE_FALLBACK"] = str(force)
            yuv = work / "vulkan.yuv"
            log = run(FF, "-v", "warning", "-y", "-xerror", "-c:v", "anygpu_solo_av2_dec", "-i", path,
                      "-map", "0:v:0", "-fps_mode", "passthrough", "-c:v", "rawvideo", "-f", "rawvideo", yuv, env=options)
            check(("falling back to libdav2d" in log) == (force is not None), log)
            return digest(yuv)

        def digest(p):
            x = hashlib.sha256()
            with p.open("rb") as stream:
                for chunk in iter(lambda: stream.read(1 << 20), b""):
                    x.update(chunk)
            return x.hexdigest()

        raw = work / "strict.yuv"
        if not raw.exists():
            run(DAV, "--strict", 1, "-i", ref, "-o", raw)
        expected = digest(raw)
        for device in range(2):
            check(pixels(device) == expected, f"Vulkan GPU {device} differs: {path}")
        if path.suffix == ".mp4":
            check(pixels(0, 17) == expected, "mid-GOP replay mismatch")
        print(f"PASS {path.name} Vulkan GPU 0,1 SHA256={expected}", flush=True)
    print(f"PASS {path.name} {frames} frames {md5}", flush=True)
    return md5


def lua_syntax(obs_bin):
    # Parse the installed script with OBS's own Lua 5.1 runtime, without loading a profile.
    lua = ctypes.CDLL(str(obs_bin / "lua51.dll"))
    lua.luaL_newstate.restype = ctypes.c_void_p
    lua.luaL_loadbuffer.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p]
    lua.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
    lua.lua_tolstring.restype = ctypes.c_char_p
    lua.lua_close.argtypes = [ctypes.c_void_p]
    state = lua.luaL_newstate()
    check(state, "Lua startup failed")
    try:
        code = (OBS / "record_av2.lua").read_bytes()
        if lua.luaL_loadbuffer(state, code, len(code), b"record_av2.lua"):
            raise RuntimeError(lua.lua_tolstring(state, -1, None))
    finally:
        lua.lua_close(state)
    print("PASS OBS lua51.dll syntax", flush=True)


def packets(path):
    return json.loads(run(PLAYER / "ffprobe.exe", "-v", "error", "-show_packets", "-show_entries",
                          "packet=stream_index,pts_time,duration_time,pos,size,flags", "-of", "json", path))["packets"]


def obs_audio(path):
    entries = packets(path)
    video, audio = ([p for p in entries if p["stream_index"] == i] for i in (0, 1))
    lengths = []
    for stream, step in ((video, 1 / 60), (audio, 1024 / 48000)):
        pts = [float(p["pts_time"]) for p in stream]
        check(max(abs(t - pts[0] - i * step) for i, t in enumerate(pts)) <= .0011, path)
        lengths.append(pts[-1] + float(stream[-1]["duration_time"]) - pts[0])
    check(max(abs(v - 3) for v in lengths) < .1 and abs(lengths[0] - lengths[1]) < .1, lengths)
    check(float(entries[0]["pts_time"]) == 0 and
          abs(float(video[0]["pts_time"]) - float(audio[0]["pts_time"])) < .05, entries[:2])
    data = path.read_bytes()
    if path.suffix == ".mp4":
        check(0 < data.index(b"moov") < data.index(b"mdat") and
              not Path(str(path) + ".tmp.mkv").exists(), path)
    else:
        check(data.count(bytes.fromhex("1c53bb6b")) >= 2 and b"A_AAC" in data, path)
        seek = json.loads(run(PLAYER / "ffprobe.exe", "-v", "error", "-read_intervals", "2.5%+#1",
                              "-select_streams", "v", "-show_packets", "-of", "json", path))["packets"][0]
        check("K" in seek["flags"] and 2 <= float(seek["pts_time"]) < 2.1, seek)
    # This minimal FFmpeg build has a PCM encoder and MOV muxer but no WAV
    # or s16le muxer. Inspect only the decoded sample ranges reported by ffprobe.
    pcm = work / "audio.mov"
    run(PLAYER / "ffmpeg.exe", "-v", "error", "-xerror", "-y", "-i", path,
        "-map", "0:a:0", "-c:a", "pcm_s16le", pcm)
    data = pcm.read_bytes()
    samples = b"".join(data[int(p["pos"]):int(p["pos"]) + int(p["size"])] for p in packets(pcm))
    seconds = len(samples) / (4 * 48000)
    check(abs(seconds - 3) < .1, seconds)
    for channel in zip(*struct.iter_unpack("<hh", samples)):
        rms = math.sqrt(sum(x * x for x in channel) / len(channel)) / 32768
        check(.14 < rms < .21, rms)
        # Coherent amplitude at 440 Hz, checked independently for both channels.
        phase = 2 * math.pi * 440 / 48000
        amp = 2 * math.hypot(*(sum(x * f(i * phase) for i, x in enumerate(channel))
                               for f in (math.sin, math.cos))) / len(channel) / 32768
        check(.20 < amp < .30, amp)
    print(f"PASS {path.name} durations={lengths} PCM={seconds:.3f}s RMS={rms:.4f} 440Hz={amp:.4f}", flush=True)
    log = run(PLAYER / "ffplay.exe", "-autoexit", "-hide_banner", "-loglevel", "verbose",
              "-threads", 4, "-vcodec", "libdav2d", path, timeout=20)
    offsets = [abs(float(x)) for x in re.findall(r"(?:1|2)\.\d+ A-V:\s*([-+]?\d+\.\d+)", log)]
    check("Audio: aac" in log and "Video: av2 (libdav2d)" in log and "ffplay_buffer" in log and
          re.search(r"2\.9\d A-V:", log) and offsets and max(offsets) < .1 and
          not re.search(r"error (?:while )?decod|invalid data|corrupt|decode error", log, re.I), log[-2000:])
    print(f"PASS ffplay {path.name} max |A-V| after 1s={max(offsets):.3f}s", flush=True)


def verify_obs(args, ref):
    same(OBS / "record_av2.lua", ROOT / "integrations/obs/record_av2.lua")
    lua_syntax(args.obs_bin)
    for name in ("ffmpeg.exe", "SDL2.dll", "libgcc_s_seh-1.dll", "libstdc++-6.dll", "libwinpthread-1.dll"):
        same(OBS / "anygpuav2_ffmpeg" / name, PLAYER / name)
    mock = OBSDIR / "test_obs_solo_av2.exe"
    run(mock, CLIP, work / "mock.obu", 1920, 1080, 180)
    same(work / "mock.obu", ref)
    for num, den in ((60000, 1001), (30, 1)):
        path = work / f"mock-{num}.mkv"
        run(mock, CLIP, path, 1920, 1080, 180, 0, 8000, num, den)
        pts = [float(p["pts_time"]) for p in packets(path)]
        check(len(pts) == 180 and max(abs(t - i * den / num) for i, t in enumerate(pts)) <= .000501, path)
        print(f"PASS video-only MKV nonzero initial PTS {num}/{den}", flush=True)
    root = args.obs_bin.parent.parent
    module = root / "core/obs-ffmpeg/obs-ffmpeg.dll"
    if not module.exists():
        module = root / "obs-plugins/64bit/obs-ffmpeg.dll"
    cmd = [OBSDIR / "test_libobs_av2.exe", (OBS / "anygpuav2_solo.dll").as_posix(), CLIP]
    env = dict(ENV, PATH=str(args.obs_bin) + ";" + ENV["PATH"])
    expected = "MD5=" + strict(ref)
    for ext in ("obu", "mkv", "mp4"):
        path = work / ("libobs." + ext)
        audio = ext != "obu"
        log = run(*cmd, path, *([module.as_posix()] if audio else []), env=env)
        check(("ffmpeg_aac" in log) == audio, log[-1000:])
        print("PASS installed", next(line for line in log.splitlines() if line.startswith("libobs ")), flush=True)
        check(decode(path, ref, 180, audio) == expected, path)
        gpu = run(PLAYER / "ffmpeg.exe", "-v", "error", "-xerror", "-c:v", "anygpu_solo_av2_dec",
                  "-i", path, "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "md5", "-",
                  env=dict(ENV, SOLO_AV2_REQUIRE_GPU="1", SOLO_AV2_GPU="0",
                           SOLO_AV2_DEC_CACHE=str(work / "gpu0.cache"))).strip()
        check(gpu == expected, (path, gpu))
        print(f"PASS {path.name} Vulkan GPU 0 {gpu}", flush=True)
        if audio:
            obs_audio(path)
    multi = work / "six.mkv"
    run(*cmd, multi, module.as_posix(), "--all-mixes", env=env)
    for path in (multi, work / "incomplete.mkv"):
        streams = json.loads(run(PLAYER / "ffprobe.exe", "-v", "error", "-count_packets",
                                 "-show_streams", "-of", "json", path))["streams"]
        check([s["codec_name"] for s in streams] == ["av2"] + ["aac"] * 6, streams)
        check(int(streams[0]["nb_read_packets"]) == 180 and
              all(136 <= int(a["nb_read_packets"]) <= 145 for a in streams[1:]), streams)
        run(PLAYER / "ffmpeg.exe", "-v", "error", "-xerror", "-c:v", "libdav2d", "-i", path,
            "-map", "0", "-c:v", "rawvideo", "-c:a", "pcm_s16le", "-f", "null", "-")
    print("PASS all six AAC tracks before and after MKV finalization", flush=True)
    failed = work / "missing-remux.mp4"
    result = subprocess.run([*cmd, failed, module.as_posix()], cwd=work, timeout=90,
                            env=dict(env, SOLO_AV2_FFMPEG=str(work / "missing.exe")),
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    retained = Path(str(failed) + ".tmp.mkv")
    check(result.returncode == 1 and b"Preserved MKV" in result.stdout and not failed.exists(), result.stdout[-1500:])
    check(decode(retained, ref, 180, True) == expected, retained)
    print("PASS MP4 failure preserves playable MKV", flush=True)


def play(path, audio):
    args = ["-hide_banner", "-loglevel", "verbose", "-autoexit", "-t", "1"]
    for directory in (FFDIR, PLAYER):
        log = run(directory / "ffplay.exe", *args, "-vcodec", "libdav2d", path, timeout=20)
        check("Initialized software renderer" in log and "Video: av2 (libdav2d)" in log
              and "ffplay_buffer" in log and ("A-V:" if audio else "M-V:") in log and
              re.search(r"\b0\.9\d (?:A|M)-V:", log), log[-1500:])
        if audio:
            # ffplay explicitly disables video with -nodisp. Test this separately.
            log = run(directory / "ffplay.exe", *args, "-nodisp", path, timeout=20)
            check("Audio: aac" in log and "M-A:" in log, log[-1000:])
    if path.name.startswith("ff."):
        gpu_env = dict(ENV, SOLO_AV2_REQUIRE_GPU="1", SOLO_AV2_GPU="0",
                       SOLO_AV2_DEC_CACHE=str(work / "gpu0.cache"))
        log = run(PLAYER / "ffplay.exe", *args, "-vcodec", "anygpu_solo_av2_dec", path, env=gpu_env, timeout=45)
        check("ffplay_buffer" in log and ("A-V:" if audio else "M-V:") in log
              and "AV2 GPU rejected" not in log, log[-1500:])
        print(f"PASS ffplay Vulkan SDL2 dummy {path.name}", flush=True)
    print(f"PASS ffplay x2 SDL2 dummy {path.name} audio={audio}", flush=True)


def verify(args):
    for name in ("ffmpeg.exe", "ffprobe.exe", "ffplay.exe", "SDL2.dll", "libwinpthread-1.dll",
                 "libgcc_s_seh-1.dll", "libstdc++-6.dll", "av2_tables.bin", "solo_av2.spv", "solo_av2_dec.spv"):
        same(PLAYER / name, FFDIR / name)
    for directory in (AVI, OBS):
        for name in ("av2_tables.bin", "solo_av2.spv"):
            same(directory / name, BUILD / name)
    same(AVI / "anygpuav2_solo.auo2", AVIDIR / "anygpuav2_solo.auo2")
    same(OBS / "anygpuav2_solo.dll", OBSDIR / "anygpuav2_solo.dll")
    same(AVI / "anygpuav2_ffmpeg/ffmpeg.exe", FF)
    ref = work / "cli.obu"
    run(BUILD / "solo_av2.exe", CLIP, ref, 1920, 1080, 180, "--kbps", 8000)
    print("CLI SHA256", hashlib.sha256(ref.read_bytes()).hexdigest(), flush=True)
    for mode in ("i420", "nv12"):
        file = work / (mode + ".obu")
        run(BUILD / "test_solo_av2_core.exe", CLIP, file, 1920, 1080, 180, mode)
        same(file, ref)
        print("PASS core", mode, flush=True)
    verify_obs(args, ref)
    sound = work / "tone.wav"
    with wave.open(str(sound), "wb") as f:
        f.setparams((2, 2, 48000, 0, "NONE", ""))
        f.writeframes(b"".join(struct.pack("<h", round(2000 * math.sin(i * math.pi / 60))) * 2
                               for i in range(48000 * 3)))
    source = ["-v", "error", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080",
              "-framerate", 60, "-t", 3, "-i", CLIP]
    for ext in ("obu", "ivf", "mkv", "mp4"):
        audio = ext in ("mkv", "mp4")
        media = work / ("ff." + ext)
        run(FF, *source, *(["-i", sound, "-c:a", "aac", "-b:a", "192k"] if audio else []),
            "-c:v", "anygpu_solo_av2", "-b:v", "8M", media)
        decode(media, ref, 180, audio)
        play(media, audio)
    gpu = work / "radeon.ivf"
    fast = work / "fast.obu"
    run(BUILD / "solo_av2.exe", CLIP, fast, 1920, 1080, 16, "--kbps", 8000, "--tools", 197, "--gpu", 1)
    run(PLAYER / "ffmpeg.exe", *source, "-frames:v", 16, "-c:v", "anygpu_solo_av2",
        "-gpu", 1, "-preset", "fast", "-b:v", "8M", gpu)
    decode(gpu, fast, 16)
    avi_ref = work / "avi-ref.obu"
    run(BUILD / "solo_av2.exe", CLIP, avi_ref, 1920, 1080, 90, "--kbps", 8000)
    for ext in ("obu", "ivf", "mkv", "mp4"):
        media = work / ("avi." + ext)
        run(AVIDIR / "test_auo2_host.exe", AVI / "anygpuav2_solo.auo2", CLIP, media, 1920, 1080, 90)
        decode(media, avi_ref, 90, ext in ("mkv", "mp4"))
    deps = sorted(p.parent for p in (ROOT / "deps").glob("*/.git"))
    check(len(deps) >= 16, deps)
    for dep in deps:
        check(not run("git", "-C", dep, "status", "--porcelain", env=os.environ).strip(), dep)
    print(f"PASS AV2 and {len(deps)} clean dependencies", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--obs-bin", type=Path, default=Path(r"C:\Program Files (x86)\obs-studio\bin\64bit"))
    parser.add_argument("--skip-av1", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="av2-verify-", dir=BUILD) as tmp:
        work = Path(tmp)
        verify(args)
    if not args.skip_av1:
        subprocess.run([sys.executable, ROOT / "tools/verify_integrations.py"], cwd=ROOT, check=True)
