#!/usr/bin/env python3
"""Phase 10 (SOLO_FLAGS=4061626279) verification: regression, accelerated-path equality,
boundaries, 4-point BD-rate, pattern.py, speed and 60 Hz pipe latency.

  python tools/solo_phase10.py                      every section, then comparison.json
  python tools/solo_phase10.py edges quality        only those sections
  python tools/solo_phase10.py merge                combine finished sections

Timing sections (speed, pipe) need an otherwise idle machine; the rest may run side by side.
--baseline DIR names a checkout whose build/ holds the previous release: it extends the
regression to every older flag and gives a before/after speed comparison.
"""
import argparse
import concurrent.futures as futures
import csv
import json
import os
import pathlib
import re
import shutil
import statistics
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

from solo_common import evaluate, save, sha, solo_exe
from solo_phase9 import bd_rate, ensure_720

OUT = ROOT / "results" / "solo-phase10"
P10, P9, P8B, P8A, P7B = 4061626279, 1914142631, 840400807, 303529895, 35094439
CLIPS = ("captureB", "captureA")
RATES = (4000, 6000, 8000, 12000)
GPU = {0: "rtx", 1: "radeon"}
BASELINE = None


def run(cmd, env=None):
    r = subprocess.run([str(x) for x in cmd], env=env, text=True, capture_output=True)
    if r.returncode:
        raise RuntimeError(f"Failed ({r.returncode}): {cmd}\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    return r


def clean_env(**extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SOLO_") and k != "VK_INSTANCE_LAYERS"}
    env.update({k: str(v) for k, v in extra.items()})
    return env


def clip_path(clip, h):
    return ROOT / "build" / "real" / f"{clip}.yuv" if h == 1080 else ensure_720(clip)


def encode(work, yuv, w, h, frames, dev, kbps, flags, warmup=0, baseline=False, trace=0, **env):
    """One encode in its own work directory. Returns fps, frame rows, stderr and the IVF path."""
    work.mkdir(parents=True, exist_ok=True)
    ivf, prefix = work / "out.ivf", work / "run"
    exe = solo_exe().resolve()
    if baseline:
        exe = BASELINE / solo_exe()
        env["SOLO_DIR"] = BASELINE
    e = clean_env(SOLO_FLAGS=flags, SOLO_KBPS=kbps, **env)
    if warmup:
        e["SOLO_WARMUP"] = str(warmup)
    r = run([exe, yuv, ivf, w, h, frames, dev, 160, prefix, 64, trace, 120, 56], env=e)
    with (work / "run.csv").open() as f:
        rows = list(csv.DictReader(f))
    # Validation layers print to stdout.
    return float(re.search(r"(?<!_)fps=([0-9.]+)", r.stderr).group(1)), rows, r.stderr + r.stdout, ivf


def per_gpu(job):
    """Run job(dev) for both GPUs at once and join the result maps."""
    with futures.ThreadPoolExecutor(2) as pool:
        parts = list(pool.map(job, (0, 1)))
    return {k: v for part in parts for k, v in part.items()}


def expect(ok, text):
    print(f"  {text} {'PASS' if ok else 'FAIL'}", flush=True)
    if not ok:
        raise RuntimeError("mismatch: " + text)


def regression():
    """Every older flag still produces its published or baseline bytes."""
    p8b = json.loads((ROOT / "results/solo-phase8b/comparison.json").read_text(encoding="utf-8"))
    p9 = json.loads((ROOT / "results/solo-phase9/comparison.json").read_text(encoding="utf-8"))

    def job(dev):
        out, work = {}, OUT / f"tmp-reg{dev}"
        for clip in CLIPS:
            for flags in (P7B, P8A, P8B, P9):
                want = (p8b["regression"][f"{clip}/{flags}/dev{dev}"]["sha"] if flags in (P7B, P8A) else
                        (p8b if flags == P8B else p9)["quality"][clip]["8000"]["ivf"])[:16]
                got = sha(encode(work, clip_path(clip, 1080), 1920, 1080, 180, dev, 8000, flags)[3])[:16]
                expect(got == want, f"{clip}/{flags}/{GPU[dev]} published {got}")
                out[f"{clip}/{flags}/{GPU[dev]}"] = {"reference": "published", "sha": got, "match": True}
            for flags in (1447, 951, 423, 0) if BASELINE else ():
                args = (work, clip_path(clip, 1080), 1920, 1080, 48, dev, 0, flags)
                want, got = [sha(encode(*args, baseline=b)[3])[:16] for b in (True, False)]
                expect(got == want, f"{clip}/{flags}/{GPU[dev]} baseline {got}")
                out[f"{clip}/{flags}/{GPU[dev]}"] = {"reference": "baseline build, 48 frames", "sha": got, "match": True}
        shutil.rmtree(work)
        return out
    return per_gpu(job)


def acceleration():
    """Accelerated and scalar shaders, and one or two frames in flight, give the same bytes."""
    layers = {"VK_INSTANCE_LAYERS": "VK_LAYER_KHRONOS_validation",
              "VK_LAYER_ENABLES": "VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT"}
    cases = {
        "auto": {}, "scalar": {"SOLO_COOPMAT": 0, "SOLO_DP4A": 0}, "dp4a": {"SOLO_DP4A": 1},
        "one_in_flight": {"SOLO_INFLIGHT": 1}, "scalar_coder": {"SOLO_RANGE_COOP": 0},
    }

    def job(dev):
        out, work = {}, OUT / f"tmp-acc{dev}"
        for flags in (P10, P9):
            for clip in CLIPS:
                shas, active = {}, {}
                for name, env in cases.items():
                    _, _, err, ivf = encode(work, clip_path(clip, 1080), 1920, 1080, 120, dev, 8000, flags, **env)
                    shas[name] = sha(ivf)[:16]
                    active[name] = re.search(r"dp4a=\d coopmat=\d matrix_shape=\S+", err).group(0)
                expect(len(set(shas.values())) == 1 and "dp4a=0" in active["scalar"],
                       f"{clip}/{flags}/{GPU[dev]} {shas['auto']} [{active['auto']}]")
                out[f"{clip}/{flags}/{GPU[dev]}"] = {"sha": shas["auto"], "cases": list(cases), "active": active["auto"], "match": True}
        # Two frames in flight never run in the traced boundary suite, so validate them here.
        for name, env in (("validation", {}), ("validation_scalar", cases["scalar"])):
            _, _, err, ivf = encode(work, clip_path("captureB", 720), 1280, 720, 20, dev, 5000, P10, **layers, **env)
            bad = [s for s in ("SYNC-HAZARD", "VUID-", "Validation Error") if s in err]
            expect(not bad, f"{name}/{GPU[dev]} {sha(ivf)[:16]} {bad}")
            out[f"{name}/{GPU[dev]}"] = {"sha": sha(ivf)[:16], "messages": 0}
        shutil.rmtree(work)
        return out
    out = per_gpu(job)
    for key in [k for k in out if k.endswith("/rtx")]:
        expect(out[key]["sha"] == out[key[:-3] + "radeon"]["sha"], f"{key[:-4]} RTX = Radeon")
    return out


def edges():
    """10 geometries x fixed Q and 8 Mbps x 2 GPUs with validation and two decoders."""
    def job(kbps):
        folder = OUT / f"tmp-edges{kbps}"
        shutil.rmtree(folder, ignore_errors=True)
        run([sys.executable, ROOT / "tools/check_solo_edges.py", "--devices", 0, 1,
             "--flags", P10, "--kbps", kbps, "--out", folder])
        proof = json.loads((folder / "boundary.json").read_text(encoding="utf-8"))
        shutil.rmtree(folder)
        expect(len(proof) == 20, f"boundary kbps={kbps} {len(proof)}/20")
        return {str(kbps): len(proof)}
    with futures.ThreadPoolExecutor(2) as pool:
        parts = list(pool.map(job, (0, 8000)))
    return {**parts[0], **parts[1]}


def quality():
    def job(case):
        clip, kbps = case
        work, yuv = OUT / f"tmp-q-{clip}-{kbps}", clip_path(clip, 1080)
        ivf = encode(work, yuv, 1920, 1080, 180, 0, kbps, P10, warmup=4)[3]
        ev = evaluate(ivf, yuv, work, 180, 1920, 1080)
        row = {"mbps": round((ivf.stat().st_size - 32 - 12 * 180) * 8 / 3 / 1e6, 6),
               "vmaf": round(ev["vmaf"]["mean"], 6), "psnr_y": round(ev["psnr_y"]["mean"], 6),
               "ssim": round(ev["float_ssim"]["mean"], 6), "ivf": sha(ivf)}
        for plane in ("psnr_cb", "psnr_cr"):
            if plane in ev:
                row[plane] = round(ev[plane]["mean"], 6)
        shutil.rmtree(work)
        print(f"  {clip} {kbps:5d}k: {row['mbps']:6.3f} Mbps VMAF={row['vmaf']:7.3f} Y={row['psnr_y']:6.3f} SSIM={row['ssim']:.6f}", flush=True)
        return row
    cases = [(c, k) for c in CLIPS for k in RATES]
    with futures.ThreadPoolExecutor(3) as pool:
        rows = dict(zip(cases, pool.map(job, cases)))
    points = {c: {str(k): rows[c, k] for k in RATES} for c in CLIPS}
    refs = {f"vs_{f}": json.loads((ROOT / f"results/solo-phase{n}/comparison.json").read_text(encoding="utf-8"))["quality"]
            for f, n in ((P9, "9"), (P8B, "8b"))}
    bd = {}
    for name, ref in refs.items():
        bd[name] = {c: {m: bd_rate([(v["mbps"], v[m]) for v in ref[c].values()],
                                   [(v["mbps"], v[m]) for v in points[c].values()])
                        for m in ("vmaf", "psnr_y", "ssim")} for c in CLIPS}
        for c in CLIPS:
            print(f"  BD-rate {name} {c}: " + " / ".join(f"{m} {v['percent']:+.2f}%" for m, v in bd[name][c].items()), flush=True)
    return {"points": points, "bd": bd}


def pattern():
    out, work = {}, OUT / "tmp-pattern"
    work.mkdir(parents=True, exist_ok=True)
    for w, h, kbps, key in ((1920, 1080, 8000, "1080p8M"), (1280, 720, 5000, "720p5M")):
        yuv = work / f"{key}.yuv"
        run([sys.executable, ROOT / "tools/pattern.py", "--raw-yuv", yuv, "--width", w, "--height", h, "--frames", 120])
        fps, ivf = [], None
        for _ in range(3):
            f, _, _, ivf = encode(work / "enc", yuv, w, h, 120, 0, kbps, P10, warmup=4)
            fps.append(f)
        ev = evaluate(ivf, yuv, work, 120, w, h)
        out[key] = {"fps": round(statistics.median(fps), 2), "vmaf": round(ev["vmaf"]["mean"], 3),
                    "psnr_y": round(ev["psnr_y"]["mean"], 3), "ssim": round(ev["float_ssim"]["mean"], 6)}
        print(f"  pattern {key}: {out[key]}", flush=True)
        yuv.unlink()
    shutil.rmtree(work)
    return out


STAGES = ("setup", "search", "refine", "fraction", "dct", "reconstruct", "dlf_v", "dlf_h", "cdef", "syntax", "range", "header", "pack")


def speed(dev):
    """Interleaved 5-run medians, so that background load hits every build alike."""
    w, h, kbps = (1920, 1080, 8000) if dev == 0 else (1280, 720, 5000)
    builds = {"p10": (P10, {}), "p10_scalar": (P10, {"SOLO_DP4A": 0}), "p10_one_in_flight": (P10, {"SOLO_INFLIGHT": 1}), "p9": (P9, {})}
    if BASELINE:
        builds["p9_previous_build"] = (P9, {"baseline": True})
    out, work = {}, OUT / f"tmp-speed{dev}"
    for clip in CLIPS:
        yuv, runs = clip_path(clip, h), {name: [] for name in builds}
        for _ in range(5):
            for name, (flags, extra) in builds.items():
                fps, rows, _, _ = encode(work, yuv, w, h, 180, dev, kbps, flags, warmup=4, **extra)
                ms = sorted(float(r["ms"]) for r in rows)
                runs[name].append((fps, statistics.median(ms), ms[int(0.99 * len(ms))]))
        for name, (flags, extra) in builds.items():
            fps, p50, p99 = (statistics.median(r[i] for r in runs[name]) for i in range(3))
            row = {"fps": round(fps, 2), "fps_runs": [round(r[0], 1) for r in runs[name]],
                   "p50_ms": round(p50, 3), "p99_ms": round(p99, 3)}
            if name in ("p10", "p9", "p9_previous_build"):
                prof = encode(work, yuv, w, h, 60, dev, kbps, flags, warmup=4, SOLO_PROFILE=1, **extra)[1]
                row["profile_ms"] = {k: round(statistics.mean(float(r[k]) for r in prof), 3) for k in STAGES if k in prof[0]}
            out[f"{GPU[dev]}_{h}p_{clip}_{name}"] = row
            print(f"  {GPU[dev]} {h}p {clip} {name:18s}: {row['fps']:6.1f} fps {row['fps_runs']}", flush=True)
    shutil.rmtree(work)
    return out


def pipe():
    out = {}
    cases = [(d, c, P10) for d in (0, 1) for c in CLIPS] + [(1, c, P9) for c in CLIPS]
    for dev, clip, flags in cases:
        folder = OUT / "tmp-pipe"
        shutil.rmtree(folder, ignore_errors=True)
        h, kbps = (1080, 8000) if dev == 0 else (720, 5000)
        run([sys.executable, ROOT / "tools/pace_solo.py", "--clip", clip, "--height", h, "--device", dev,
             "--frames", 600, "--q", 160, "--zone", 56, "--kbps", kbps, "--flags", flags,
             "--mapped", "--warmup", 8, "--latency-only", "--out", folder], env=clean_env())
        meta = json.loads((folder / "pipe.json").read_text(encoding="utf-8"))
        d, r = meta["delivery"], meta["roundtrip"]
        row = {"late": d["over_one"], "frames": 600, "p50_ms": round(d["p50_ms"], 3), "p99_ms": round(d["p99_ms"], 3),
               "max_ms": round(d["max_ms"], 3), "roundtrip_p50_ms": round(r["p50_ms"], 3), "roundtrip_p99_ms": round(r["p99_ms"], 3),
               "roundtrip_max_ms": round(r["max_ms"], 3)}
        key = f"{GPU[dev]}_{h}p_{clip}_{'p10' if flags == P10 else 'p9'}"
        out[key] = row
        print(f"  pipe {key}: {row}", flush=True)
        shutil.rmtree(folder)
    return out


SECTIONS = {"regression": regression, "acceleration": acceleration, "edges": edges, "quality": quality,
            "pattern": pattern, "speed0": lambda: speed(0), "speed1": lambda: speed(1), "pipe": pipe}


def main():
    global BASELINE
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("sections", nargs="*", help=", ".join([*SECTIONS, "merge"]))
    parser.add_argument("--baseline")
    args = parser.parse_args()
    if args.baseline:
        BASELINE = pathlib.Path(args.baseline).resolve()
    os.chdir(ROOT)
    OUT.mkdir(parents=True, exist_ok=True)
    names = args.sections or [*SECTIONS, "merge"]
    for name in names:
        print(f"=== {name} ===", flush=True)
        if name != "merge":
            save(OUT / f"part-{name}.json", SECTIONS[name]())
            continue
        parts = {n: json.loads((OUT / f"part-{n}.json").read_text(encoding="utf-8")) for n in SECTIONS}
        save(OUT / "comparison.json", {
            "flags": P10, "regression": parts["regression"], "acceleration": parts["acceleration"], "edges": parts["edges"],
            "quality": parts["quality"]["points"], "bd": parts["quality"]["bd"], "pattern": parts["pattern"],
            "speed": {**parts["speed0"], **parts["speed1"]}, "pipe": parts["pipe"]})
        for n in SECTIONS:
            (OUT / f"part-{n}.json").unlink()


if __name__ == "__main__":
    main()
