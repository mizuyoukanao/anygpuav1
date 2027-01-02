#!/usr/bin/env python3
"""Phase AV2-6 experiments. See docs/solo-av2.md for inputs and execution order."""
import datetime
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

import solo_av2_phase5 as prev
import solo_av2_verify as v
from solo_av2_phase4 import read, timeline

OUT = v.ROOT / "results/solo-av2-phase6"
WORK = v.ROOT / "build/av26"
BASE = WORK / "base/build" / v.ENCODER.name
CURRENT = v.ENCODER
PREVIOUS = v.ROOT / "results/solo-av2-phase5/comparison.json"
ALL = 191 | 2048 | 4096 | 8192 | 16384
MASKS = (191, 2239, 4287, 6335, 8383, 14527, ALL, 31167)
prev.WORK = v.OUT = WORK
prev.BASE = BASE


def additions():
    cases = {}
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        for w, h, count, grid, quant, masks in (
            (64, 64, 21, "1x1", 1, (2064, 4112, 8192, ALL)),
            (66, 50, 18, "1x1", 255, (2239, 4287, 8383, ALL)),
            (200, 136, 24, "4x4", 91, (ALL, 8193, 8194, 16319, 14527)),
            (320, 180, 36, "2x2", 141, (2239, 4287, 6335, 8383, 14527, ALL, 31167, 16319, 16383)),
            (1280, 720, 10, "16x8", 120, (ALL, 16319)),
            (1920, 1080, 19, "4x8", 126, (ALL,)),
            (1920, 1080, 9, "16x8", 190, (16319,)),
            (3840, 2160, 5, "16x8", 126, (ALL,)),
        ):
            path = Path(td) / f"{w}x{h}-{count}.yuv"
            v.scaled_clip(path, w, h, (("captureA", 75, count),))
            for m in masks:
                cases[f"{w}x{h}-{m}-q{quant}"] = (path, w, h, count,
                    ("--q", quant, "--tiles", grid, "--tools", m))
        cut = Path(td) / "cut.yuv"
        v.scaled_clip(cut, 320, 180, (("captureB", 60, 19), ("captureA", 200, 23)))
        for gop in (1, 2, 9, 17, 120):
            cases[f"cut-gop{gop}"] = (cut, 320, 180, 42, ("--kbps", 660, "--tiles", "2x2",
                                                        "--gop", gop, "--tools", ALL))
        long = Path(td) / "wrap.yuv"
        v.scaled_clip(long, 192, 104, (("captureB", 0, 275),))
        cases["wrap"] = (long, 192, 104, 275, ("--kbps", 300, "--gop", 1000, "--tools", ALL))
        return v.matrix("phase6", cases)


def switches():
    """Prove the gate dependencies as well as simultaneous AV2-5/6 use."""
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        path = Path(td) / "switches.yuv"
        v.scaled_clip(path, 320, 180, (("captureB", 92, 17), ("captureA", 260, 20)))
        cases = {str(m): (path, 320, 180, 37, ("--q", 121, "--tiles", "2x2", "--tools", m))
                 for m in (191, 191 | 16384, 175, 175 | 2048 | 4096 | 16384, 32703, 32767)}
        rows = v.matrix("switches", cases)
        for a, b in ((191, 191 | 16384), (175, 175 | 2048 | 4096 | 16384)):
            v.expect(rows[str(a)]["obu_sha256"] == rows[str(b)]["obu_sha256"], f"gated {a} == {b}")
        return rows


def scored_clips():
    """Exercise the actual scored 8 Mbps candidate streams on both devices."""
    cases, expected = {}, {}
    for group in ("dev", "blind"):
        for clip, curve in read(WORK / f"{group}-{ALL}.json").items():
            actual = clip in v.CLIPS
            path = v.hd_clip(WORK, clip, 1080) if actual else WORK / (clip + ".yuv")
            cases[clip] = (path, 1920, 1080, 180 if actual else 120, ("--kbps", 8000, "--tools", ALL))
            expected[clip] = curve["8000"]["obu"]
    rows = v.matrix("scored", cases)
    for clip, row in rows.items():
        v.expect(row["obu_sha256"] == expected[clip], clip + " scored OBU")
    return rows


def binaries():
    return {f: v.sha(v.ROOT / "build" / f)
            for f in ("solo_av2.spv", "solo_av2_dec.spv", "av2_tables.bin")}


def freeze():
    """Write before generating either held-out input. Never silently overwrite a freeze."""
    path = WORK / "freeze.json"
    if path.exists():
        raise ValueError("already frozen")
    for mask in MASKS:
        data = read(WORK / ("dev-base.json" if mask == 191 else f"dev-{mask}.json"))
        if set(data) != set(prev.DEV) or not all(len(r) == 4 for r in data.values()):
            raise ValueError("incomplete development results")
    v.save(path, dict(time=datetime.datetime.now().astimezone().isoformat(), binaries=binaries(),
                      candidate=ALL, masks=MASKS, rates=v.RATES))


def holdout():
    frozen = read(WORK / "freeze.json")
    if frozen["binaries"] != binaries() or frozen["candidate"] != ALL:
        raise ValueError("changed after freeze")
    # Different generators, motion, colours and random seeds from AV2-4/5.
    sources = {
        "holdout_av2_6a": "sierpinski=s=2112x1200:r=60:seed=622987,"
                          "crop=1920:1080:96+92*sin(n/23):60+57*cos(n/17),"
                          "hue=h=1.5*n,format=yuv420p,noise=alls=5:allf=t+u:all_seed=418839",
        "holdout_av2_6b": "mandelbrot=s=1920x1080:r=60:start_x=-0.74543:start_y=0.11301:"
                          "start_scale=0.53:end_scale=0.006:end_pts=189,format=yuv420p,"
                          "hflip,hue=h=70+0.75*n,noise=alls=9:allf=t+u:all_seed=305771",
    }
    clips = {}
    for name, source in sources.items():
        path = WORK / (name + ".yuv")
        v.run(["ffmpeg", "-v", "error", "-filter_threads", 1, "-f", "lavfi", "-i", source,
               "-frames:v", 120, "-threads", 1, "-f", "rawvideo", path])
        clips[name] = dict(sha256=v.sha(path), frames=120, source=source,
                           generated=datetime.datetime.now().astimezone().isoformat())
    return clips


def replay():
    """The final build must reproduce each OBU used to score a retained option."""
    def one(job):
        group, mask, clip, rate, digest = job
        path = v.hd_clip(WORK, clip, 1080) if clip in v.CLIPS else WORK / (clip + ".yuv")
        with tempfile.TemporaryDirectory(dir=WORK) as td:
            out = Path(td) / "s.obu"
            v.encode(path, out, 1920, 1080, 180 if clip in v.CLIPS else 120,
                     0, "--tools", mask, "--kbps", rate, "--quiet", "--cache", WORK / f"check-{mask}.cache")
            v.expect(v.sha(out) == digest, f"{group} {mask} {clip} {rate} OBU")
        return f"{group}/{mask}/{clip}/{rate}", digest

    jobs = []
    for group, masks in (("dev", MASKS), ("blind", (191, ALL))):
        for m in masks:
            rows = read(WORK / f"{group}-{'base' if m == 191 else m}.json")
            jobs.extend((group, m, c, r, p["obu"]) for c, curve in rows.items() for r, p in curve.items())
    return dict(map(one, jobs))


def paired():
    results = {}
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        work = Path(td)
        for dev, h, kbps, n, default in ((0, 1080, 8000, 180, 191), (1, 720, 5000, 121, 197)):
            variants = {"av25": (BASE, default), "av26": (CURRENT, default)}
            if not dev:
                variants["combined"] = CURRENT, ALL
            for clip in v.CLIPS:
                src, out = v.hd_clip(work, clip, h), work / "s.obu"
                rows = {name: dict(tools=m, fps=[]) for name, (_, m) in variants.items()}
                names = list(variants)
                trials = []
                for i in range(7):  # profile, then balance each variant across positions
                    shift = (i-1)//2 if i and len(names) == 3 else 0
                    order = names[shift:] + names[:shift]
                    if i and not i % 2:
                        order.reverse()
                    if i:
                        trials.append(order)
                    for name in order:
                        exe, mask = variants[name]
                        opts = ["--kbps", kbps, "--tools", mask, "--cache", work / f"{dev}-{name}.cache"]
                        if not dev:
                            opts.extend(["--tiles", "16x8"])
                        try:
                            v.ENCODER = exe
                            log = v.encode(src, out, h*16//9, h, n, dev, *opts, *([] if i else ["--profile"])).stderr
                        finally:
                            v.ENCODER = CURRENT
                        row = rows[name]
                        if not i:
                            row.update(obu=v.sha(out), description=log.splitlines()[0],
                                       ms={k: float(val) for k, val in re.findall(r"^  (\S+) +([\d.]+) ms$", log, re.M)})
                        else:
                            row["fps"].append(float(re.search(r"([\d.]+) fps", log)[1]))
                            if row["obu"] != v.sha(out):
                                raise ValueError("unstable timing OBU")
                for row in rows.values():
                    row["median"] = statistics.median(row["fps"])
                v.expect(rows["av25"]["obu"] == rows["av26"]["obu"], clip + " unchanged preset")
                results[f"{v.GPU[dev]}_{clip}"] = dict(frames=n, kbps=kbps, trial_order=trials, **rows)
                print(clip, [r["median"] for r in rows.values()], flush=True)
    return results


def deadlines():
    return v.pipe(True, frame_count=600, configurations=[
        (0, 1080, 8000, 60, 191, "16x8", 100), (0, 1080, 8000, 60, ALL, "16x8", 100),
        (1, 720, 5000, 60, 197, "16x8", 50), (1, 720, 5000, 30, 197, "16x8", 50)])


def stream():
    target = WORK / "player.obu"
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        recon = Path(td) / "recon.yuv"
        v.encode(v.hd_clip(WORK, "captureB", 1080), target, 1920, 1080, 600, 0,
                 "--kbps", 8000, "--tools", ALL, "--tiles", "16x8", "--cache", WORK / "hd.cache",
                 "--recon", recon)
        pixels = v.sha(recon)
    return dict(sha256=v.sha(target), recon=pixels, tools=ALL, bytes=target.stat().st_size, frames=600,
                keys=v.structure(target, 600), clip="captureB", kbps=8000, grid="16x8")


def decode_speed():
    path = WORK / "player.obu"
    result = dict(input_sha256=v.sha(path), async_fps=[], ffmpeg_fps=[])
    for i in range(4):
        env = dict(os.environ, SOLO_AV2_GPU="0", SOLO_AV2_REQUIRE_GPU="1",
                   SOLO_AV2_DEC_CACHE=str(WORK / "api.cache.dec"))
        if not i:
            env["SOLO_AV2_DEC_PROFILE"] = "1"
        run = v.run([CURRENT.with_name("test_solo_av2_dec" + v.EXE), path, 0, "--download", "--async"], env=env)
        if "600 frames" not in run.stdout:
            raise ValueError(run.stdout)
        if not i:
            result["profile"] = run.stderr
            continue
        result["async_fps"].append(599 / float(re.search(r"subsequent ([\d.]+)", run.stdout)[1]))
        start = time.perf_counter()
        run = v.run([v.ROOT / "build/av2-player" / ("ffmpeg" + v.EXE), "-hide_banner", "-nostats",
                     "-threads", 4, "-vcodec", "anygpu_solo_av2_dec", "-i", path, "-an", "-c:v", "rawvideo",
                     "-f", "null", "-"], env=env)
        result["ffmpeg_fps"].append(600 / (time.perf_counter() - start))
        v.expect(re.search(r"frame=\s*600\b", run.stderr), "GPU-only player decoded 600")
    return result


def staged():
    """Run the Windows plugin harness with private copies, without installing anything."""
    build = v.ROOT / "build"
    player = build / "av2-player"
    stage = WORK / "staged"
    for target, files in (
        ("aviutl2/Plugin", ["aviutl2-av2/anygpuav2_solo.auo2"]),
        ("obs-studio/plugins/anygpuav2_solo/bin/64bit",
         ["obs-solo-av2/anygpuav2_solo.dll", "obs-solo-av2/record_av2.lua"]),
    ):
        folder = stage / target
        ff = folder / "anygpuav2_ffmpeg"
        ff.mkdir(parents=True, exist_ok=True)
        for f in [player / "ffmpeg.exe", *player.glob("*.dll")]:
            shutil.copy2(f, ff)
        for f in (*files, "av2_tables.bin", "solo_av2.spv"):
            shutil.copy2(build / f, folder)
    with (WORK / "integrations.log").open("wb") as log:
        subprocess.run([sys.executable, "-u", "tools/verify_av2_integrations.py", "--skip-av1"],
                       env=dict(os.environ, ProgramData=str(stage), PYTHONIOENCODING="utf-8",
                                GIT_OPTIONAL_LOCKS="0"), stdout=log, stderr=subprocess.STDOUT, check=True)
    return True


def compare(points, base):
    bd = v.compare(points, {c: {"av25": base[c]} for c in points})["vs_av25"]
    for c, curve in points.items():
        for metric in ("psnr_cb", "psnr_cr"):
            bd[c][metric] = v.bd_rate([(p["mbps"], p[metric]) for p in base[c].values()],
                                      [(p["mbps"], p[metric]) for p in curve.values()])
            bd[c][metric + "_delta_db"] = statistics.mean(
                p[metric] - base[c][r][metric] for r, p in curve.items())
    return bd


def summary(points, base):
    bd = compare(points, base)
    mean = {}
    for metric in (*v.METRICS, "psnr_cb", "psnr_cr"):
        rows = [clip[metric]["percent"] for clip in bd.values()]
        mean[metric] = None if None in rows else statistics.mean(rows)
    for metric in ("psnr_cb_delta_db", "psnr_cr_delta_db"):
        mean[metric] = statistics.mean(clip[metric] for clip in bd.values())
    return dict(points=points, bd=bd, mean=mean)


def merge():
    prior = read(PREVIOUS)
    data = dict(encoder="Solo GPU AV2-6", baseline="AV2-5", baseline_tools=191, candidate=ALL,
                default_tools=191, rates_kbps=v.RATES, model="vmaf_v0.6.1", ssim="float_ssim",
                format="1080p60 8-bit I420, BT.709 limited captures, no colour conversion",
                tools_added={"2048": "integer GOLDEN search (requires 16)",
                             "4096": "LAST + GOLDEN compound (requires 16)",
                             "8192": "chroma CCSO, 8 bands, BO only",
                             "16384": "squared reference error for 2048/4096"},
                decode="dav2d --strict 1", integration="PCHIP log(actual Mbps) over common quality interval",
                chroma_delta="mean paired nominal-target PSNR difference, dB")
    for section in ("dev", "holdout", "standalone", "edges", "tools", "additions", "phase6", "scored", "switches", "freeze",
                    "replay", "paired", "deadlines", "stream", "decode_speed", "timeline", "synchronous"):
        data[section] = read(WORK / (section + ".json"))
    data["conformance"] = dict(
        conditions=sum(len(data[k]) for k in ("edges", "tools", "additions", "phase6", "scored", "switches")),
        frames_per_gpu=sum(r["frames"] for k in ("edges", "tools", "additions", "phase6", "scored", "switches")
                           for r in data[k].values()),
        validation="Khronos + synchronization on encoder and GPU-only decoder, cooperative two in flight",
        modes="Four encoder variants per GPU, bitstream equality across modes and GPUs")
    if data["standalone"] != binaries() or data["freeze"]["binaries"] != binaries():
        raise ValueError("inconsistent release hashes")
    for section, count in (("phase6", 33), ("scored", 9), ("switches", 6)):
        v.expect(len(data[section]) == count, section + " complete")
    if any(row["generated"] <= data["freeze"]["time"] for row in data["holdout"].values()):
        raise ValueError("holdout predates freeze")
    matches = data["legacy_matches"] = {}
    for section in ("edges", "tools", "additions"):
        rows = data[section]
        if set(rows) != set(prior[section]):
            raise ValueError(section)
        for key, row in rows.items():
            if row["obu_sha256"] != prior[section][key]["obu_sha256"]:
                raise ValueError(section + "/" + key + " changed")
        matches[section] = len(rows)
    v.expect(sum(matches.values()) == 109, "all legacy AV2-5 OBU hashes match")
    for group, masks in (("dev", MASKS), ("blind", (191, ALL))):
        base = read(WORK / (group + "-base.json"))
        if group == "dev":
            for c, curve in base.items():
                for r, p in curve.items():
                    if p["obu"] != prior["dev_curves"]["base"][c][r]["obu"]:
                        raise ValueError("baseline mismatch")
        curves = data[group + "_curves"] = {"base": base}
        for mask in masks[1:]:
            rows = read(WORK / f"{group}-{mask}.json")
            if set(rows) != set(base) or not all(len(r) == 4 for r in rows.values()):
                raise ValueError("incomplete curves")
            curves[str(mask)] = summary(rows, base)
        for mask in masks:
            rows = curves[str(mask)]["points"] if mask != 191 else base
            for clip, curve in rows.items():
                for rate, point in curve.items():
                    if data["replay"][f"{group}/{mask}/{clip}/{rate}"] != point["obu"]:
                        raise ValueError("stale replay")
                if mask == ALL and data["scored"][clip]["obu_sha256"] != curve["8000"]["obu"]:
                    raise ValueError("scored conformance mismatch")
    for key in ("decode_speed", "timeline"):
        v.expect(data[key]["input_sha256"] == data["stream"]["sha256"], key + " input")
    v.expect(len(data["replay"]) == 240, "all scored streams reproduced")
    v.expect(set(data["synchronous"].values()) == {data["stream"]["recon"]}, "sync, async, recon vs strict")
    if (WORK / "usage.json").exists():
        usage = read(WORK / "usage.json")
        v.expect(usage["input_sha256"] == data["stream"]["sha256"] and
                 usage["dav2d"] == data["synchronous"]["dav2d"], "reference tool counts")
        data["usage"] = usage
    data["staged_integration_log"] = (WORK / "integrations.log").read_text(encoding="utf-8-sig").splitlines()
    v.expect("PASS AV2 and 16 clean dependencies" in data["staged_integration_log"], "plugin verification")
    v.save(OUT / "comparison.json", data)


SECTIONS = dict(staged=staged, standalone=v.standalone, edges=v.edges, tools=v.tools, additions=prev.additions,
                phase6=additions, scored=scored_clips, switches=switches, replay=replay, holdout=holdout,
                paired=paired, deadlines=deadlines,
                stream=stream, decode_speed=decode_speed, synchronous=prev.synchronous,
                timeline=lambda: timeline(WORK / "player.obu"))


if __name__ == "__main__":
    prev.summarize = compare
    os.chdir(v.ROOT)
    WORK.mkdir(parents=True, exist_ok=True)
    OUT.mkdir(parents=True, exist_ok=True)
    for task in sys.argv[1:]:
        if task == "dev":
            prev.prepare()
            for mask in MASKS:
                prev.quality(mask)
        elif task == "freeze":
            freeze()
        elif task == "blind":
            for mask in (191, ALL):
                prev.quality(mask, True)
        elif task == "merge":
            merge()
        else:
            v.save(WORK / (task + ".json"), SECTIONS[task]())
