#!/usr/bin/env python3
"""Official Phase 9 (SOLO_FLAGS=1914142631) full regression, boundary, 4-point BD-rate,
pattern.py, speed, and 60 Hz pipe verification suite.
"""
import csv
import json
import math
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

OUT = ROOT / "results" / "solo-phase9"
FLAGS_P9 = 1914142631
FLAGS_P8B = 840400807
FLAGS_P8A = 303529895
FLAGS_P7B = 35094439


def run(cmd, env=None):
    r = subprocess.run([str(x) for x in cmd], env=env, text=True, capture_output=True)
    if r.returncode != 0:
        raise RuntimeError(f"Failed ({r.returncode}): {cmd}\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}")
    return r


def pchip_integral(xs, ys, lo, hi):
    # Piecewise Cubic Hermite Interpolating Polynomial integral (exact Bjontegaard BD-rate)
    n = len(xs)
    h = [xs[i + 1] - xs[i] for i in range(n - 1)]
    delta = [(ys[i + 1] - ys[i]) / h[i] for i in range(n - 1)]
    d = [0.0] * n
    for i in range(1, n - 1):
        if delta[i - 1] * delta[i] > 0:
            w1 = 2 * h[i] + h[i - 1]
            w2 = h[i] + 2 * h[i - 1]
            d[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i])
    d[0] = ((2 * h[0] + h[1]) * delta[0] - h[0] * delta[1]) / (h[0] + h[1])
    if d[0] * delta[0] <= 0:
        d[0] = 0.0
    elif delta[0] * delta[1] < 0 and abs(d[0]) > 3 * abs(delta[0]):
        d[0] = 3 * delta[0]
    d[-1] = ((2 * h[-1] + h[-2]) * delta[-1] - h[-1] * delta[-2]) / (h[-1] + h[-2])
    if d[-1] * delta[-1] <= 0:
        d[-1] = 0.0
    elif delta[-1] * delta[-2] < 0 and abs(d[-1]) > 3 * abs(delta[-1]):
        d[-1] = 3 * delta[-1]

    def eval_seg(i, x):
        t = (x - xs[i]) / h[i]
        return (
            (2 * t**3 - 3 * t**2 + 1) * ys[i]
            + (t**3 - 2 * t**2 + t) * h[i] * d[i]
            + (-2 * t**3 + 3 * t**2) * ys[i + 1]
            + (t**3 - t**2) * h[i] * d[i + 1]
        )

    # Composite Simpson over [lo, hi]
    steps = 1000
    dx = (hi - lo) / steps
    total = 0.0
    for k in range(steps + 1):
        x = lo + k * dx
        i = 0
        while i < n - 2 and x > xs[i + 1]:
            i += 1
        w = 1 if (k == 0 or k == steps) else (4 if k % 2 else 2)
        total += w * eval_seg(i, x)
    return total * dx / 3.0


def bd_rate(ref_pts, tst_pts):
    # Each point is (rate_mbps, metric)
    r_sorted = sorted(ref_pts, key=lambda p: p[1])
    t_sorted = sorted(tst_pts, key=lambda p: p[1])
    lo = max(r_sorted[0][1], t_sorted[0][1])
    hi = min(r_sorted[-1][1], t_sorted[-1][1])
    if hi <= lo:
        return {"low": lo, "high": hi, "percent": None}
    int_r = pchip_integral([p[1] for p in r_sorted], [math.log(p[0]) for p in r_sorted], lo, hi)
    int_t = pchip_integral([p[1] for p in t_sorted], [math.log(p[0]) for p in t_sorted], lo, hi)
    pct = (math.exp((int_t - int_r) / (hi - lo)) - 1.0) * 100.0
    return {"low": lo, "high": hi, "percent": pct}


def encode_once(yuv, ivf, w, h, frames, dev, kbps, flags, warmup=4, profile=False):
    env = os.environ.copy()
    for k in ("SOLO_LANES", "SOLO_PROFILE", "SOLO_UNCACHED", "VK_INSTANCE_LAYERS", "SOLO_WARMUP"):
        env.pop(k, None)
    env["SOLO_FLAGS"] = str(flags)
    env["SOLO_KBPS"] = str(kbps)
    if warmup:
        env["SOLO_WARMUP"] = str(warmup)
    if profile:
        env["SOLO_PROFILE"] = "1"
    prefix = OUT / "tmp_run"
    r = run([solo_exe(), yuv, ivf, w, h, frames, dev, 160, prefix, 64, 0, 120, 56], env=env)
    m = re.search(r"fps=([0-9.]+)", r.stderr)
    fps = float(m.group(1))
    with (OUT / "tmp_run.csv").open() as f:
        rows = list(csv.DictReader(f))
    ms_list = [float(row["ms"]) for row in rows]
    p50 = statistics.median(ms_list)
    p99 = sorted(ms_list)[min(len(ms_list) - 1, int(0.99 * len(ms_list)))]
    prof = {}
    if profile:
        for c in ("range", "refine", "dct", "reconstruct", "syntax", "dlf_v", "dlf_h", "cdef"):
            if c in rows[0]:
                prof[c] = statistics.mean(float(row[c]) for row in rows)
    (OUT / "tmp_run.csv").unlink(missing_ok=True)
    return fps, p50, p99, prof


def ensure_720(clip_name):
    dst = ROOT / "build" / "real" / f"{clip_name}_720p.yuv"
    if dst.exists() and dst.stat().st_size >= 1280 * 720 * 3 // 2 * 600:
        return dst
    # Use live_input.source which caches/generates standard 720p clips cleanly
    from live_input import source
    p, _, _ = source(clip_name, 720)
    return pathlib.Path(p)


def main():
    if OUT.exists():
        shutil.rmtree(OUT)
    OUT.mkdir(parents=True)

    p8b = json.loads((ROOT / "results" / "solo-phase8b" / "comparison.json").read_text(encoding="utf-8"))
    p8a = json.loads((ROOT / "results" / "solo-phase8a" / "comparison.json").read_text(encoding="utf-8"))

    result = {"flags": FLAGS_P9, "regression": {}, "edges": {}, "quality": {}, "bd": {}, "pattern": {}, "speed": {}, "pipe": {}}

    # 1. Bit-exact regression (12/12: 35094439, 303529895, 840400807 x captureB/captureA x dev 0/1)
    print("=== 1. Bit-Exact Regression (12/12) ===", flush=True)
    ivf = OUT / "reg.ivf"
    expected = {}
    for k, v in p8b["regression"].items():
        expected[k] = v["sha"]
    expected["captureB/840400807/dev0"] = p8b["quality"]["captureB"]["8000"]["ivf"][:16]
    expected["captureB/840400807/dev1"] = p8b["quality"]["captureB"]["8000"]["ivf"][:16]
    expected["captureA/840400807/dev0"] = p8b["quality"]["captureA"]["8000"]["ivf"][:16]
    expected["captureA/840400807/dev1"] = p8b["quality"]["captureA"]["8000"]["ivf"][:16]

    for clip in ("captureB", "captureA"):
        yuv = ROOT / "build" / "real" / f"{clip}.yuv"
        for fl in (FLAGS_P7B, FLAGS_P8A, FLAGS_P8B):
            for dev in (0, 1):
                key = f"{clip}/{fl}/dev{dev}"
                encode_once(yuv, ivf, 1920, 1080, 180, dev, 8000, fl, warmup=0)
                h16 = sha(ivf)[:16]
                ok = h16 == expected[key]
                result["regression"][key] = {"match": ok, "sha": h16}
                print(f"  {key:26s}: {h16} {'PASS' if ok else 'FAIL'}", flush=True)
                if not ok:
                    raise RuntimeError(f"Regression mismatch on {key}: got {h16} expected {expected[key]}")
    ivf.unlink(missing_ok=True)

    # 2. Boundary tests (40/40: kbps 0 & 8000 x 10 geometries x 2 GPUs with Vulkan Validation)
    print("=== 2. Boundary Tests (40/40) ===", flush=True)
    for kbps in (0, 8000):
        bdir = OUT / f"boundary-{kbps}"
        run([sys.executable, ROOT / "tools" / "check_solo_edges.py", "--devices", "0", "1",
             "--flags", str(FLAGS_P9), "--kbps", str(kbps), "--out", bdir])
        proof = json.loads((bdir / "boundary.json").read_text(encoding="utf-8"))
        result["edges"][str(kbps)] = len(proof)
        print(f"  kbps={kbps}: {len(proof)}/20 PASS", flush=True)
        shutil.rmtree(bdir)

    # 3. 4-Point Quality & BD-rate (1080p60 180f, 4/6/8/12 Mbps)
    print("=== 3. 4-Point Quality & BD-rate ===", flush=True)
    qdir = OUT / "qtmp"
    qdir.mkdir(exist_ok=True)
    for clip in ("captureB", "captureA"):
        yuv = ROOT / "build" / "real" / f"{clip}.yuv"
        result["quality"][clip] = {}
        for kbps in (4000, 6000, 8000, 12000):
            ivf = qdir / f"{clip}_{kbps}.ivf"
            encode_once(yuv, ivf, 1920, 1080, 180, 0, kbps, FLAGS_P9, warmup=4)
            ev = evaluate(ivf, yuv, qdir, 180, 1920, 1080)
            mbps = (ivf.stat().st_size - 32 - 12 * 180) * 8.0 / 3.0 / 1e6
            entry = {
                "mbps": round(mbps, 6),
                "vmaf": round(ev["vmaf"]["mean"], 6),
                "psnr_y": round(ev["psnr_y"]["mean"], 6),
                "ssim": round(ev["float_ssim"]["mean"], 6),
                "ivf": sha(ivf),
            }
            result["quality"][clip][str(kbps)] = entry
            print(f"  {clip} {kbps:5d}k: {entry['mbps']:6.3f} Mbps | VMAF={entry['vmaf']:7.3f} | Y={entry['psnr_y']:6.3f} | SSIM={entry['ssim']:.6f}", flush=True)
            ivf.unlink(missing_ok=True)
    shutil.rmtree(qdir)

    # Compute BD-rate vs Phase 8B, Phase 8A, and Phase 7B
    def p8a_table(prefix):
        tbl = {}
        for clip in ("captureB", "captureA"):
            tbl[clip] = {}
            for kbps in ("4000", "6000", "8000", "12000"):
                q = p8a["quality"][f"{prefix}/{clip}/{kbps}"]
                tbl[clip][kbps] = {
                    "mbps": q["mbps"],
                    "vmaf": q["vmaf"],
                    "psnr_y": q["psnr_y"],
                    "ssim": q.get("ssim", q.get("float_ssim")),
                }
        return tbl

    for ref_name, ref_src in [
        ("vs_840400807", p8b["quality"]),
        ("vs_303529895", p8a_table("bal")),
        ("vs_35094439", p8a_table("pick")),
    ]:
        result["bd"][ref_name] = {}
        for clip in ("captureB", "captureA"):
            result["bd"][ref_name][clip] = {}
            for metric in ("vmaf", "psnr_y", "ssim"):
                r_pts = [(v["mbps"], v[metric]) for v in ref_src[clip].values()]
                t_pts = [(v["mbps"], v[metric]) for v in result["quality"][clip].values()]
                result["bd"][ref_name][clip][metric] = bd_rate(r_pts, t_pts)
            b = result["bd"][ref_name][clip]
            print(f"  BD-rate {ref_name} {clip}: VMAF={b['vmaf']['percent']:+.2f}% | Y={b['psnr_y']['percent']:+.2f}% | SSIM={b['ssim']['percent']:+.2f}%", flush=True)

    # 4. pattern.py 120f (1080p8M & 720p5M)
    print("=== 4. pattern.py 120f ===", flush=True)
    pdir = OUT / "ptmp"
    pdir.mkdir(exist_ok=True)
    for w, h, kbps, key in [(1920, 1080, 8000, "1080p8M"), (1280, 720, 5000, "720p5M")]:
        pyuv = pdir / f"pat_{key}.yuv"
        run([sys.executable, ROOT / "tools" / "pattern.py",
             "--raw-yuv", pyuv, "--width", str(w), "--height", str(h), "--frames", "120"])
        pivf = pdir / f"pat_{key}.ivf"
        fps_list = [encode_once(pyuv, pivf, w, h, 120, 0, kbps, FLAGS_P9, warmup=4)[0] for _ in range(3)]
        ev = evaluate(pivf, pyuv, pdir, 120, w, h)
        result["pattern"][key] = {
            "fps": round(statistics.median(fps_list), 2),
            "vmaf": round(ev["vmaf"]["mean"], 3),
            "psnr_y": round(ev["psnr_y"]["mean"], 3),
            "ssim": round(ev["float_ssim"]["mean"], 6),
        }
        print(f"  pattern {key}: fps={result['pattern'][key]['fps']} VMAF={result['pattern'][key]['vmaf']} Y={result['pattern'][key]['psnr_y']}", flush=True)
        pyuv.unlink(missing_ok=True)
        pivf.unlink(missing_ok=True)
    shutil.rmtree(pdir)

    # 5. Speed (5-run median + profile) & 600-frame 60 Hz pipe
    print("=== 5. Speed & 60 Hz Pipe ===", flush=True)
    ivf = OUT / "spd.ivf"
    configs = [
        ("rtx_1080p8M_B_p9", 0, "captureB", 1920, 1080, 180, 8000, FLAGS_P9),
        ("rtx_1080p8M_A_p9", 0, "captureA", 1920, 1080, 180, 8000, FLAGS_P9),
        ("rad_720p5M_B_p9",  1, "captureB", 1280,  720, 180, 5000, FLAGS_P9),
        ("rad_720p5M_A_p9",  1, "captureA", 1280,  720, 180, 5000, FLAGS_P9),
        ("rad_720p6M_B_p9",  1, "captureB", 1280,  720, 180, 6000, FLAGS_P9),
        ("rad_720p6M_A_p9",  1, "captureA", 1280,  720, 180, 6000, FLAGS_P9),
        ("rad_720p5M_B_p8b", 1, "captureB", 1280,  720, 180, 5000, FLAGS_P8B),
        ("rad_720p6M_B_p8b", 1, "captureB", 1280,  720, 180, 6000, FLAGS_P8B),
    ]
    for label, dev, clip, w, h, frames, kbps, fl in configs:
        yuv = (ROOT / "build" / "real" / f"{clip}.yuv") if h == 1080 else ensure_720(clip)
        fpss, p50s, p99s = [], [], []
        for _ in range(5):
            fps, p50, p99, _ = encode_once(yuv, ivf, w, h, frames, dev, kbps, fl, warmup=4)
            fpss.append(fps); p50s.append(p50); p99s.append(p99)
        _, _, _, prof = encode_once(yuv, ivf, w, h, 60, dev, kbps, fl, warmup=4, profile=True)
        result["speed"][label] = {
            "fps": round(statistics.median(fpss), 2),
            "p50_ms": round(statistics.median(p50s), 3),
            "p99_ms": round(statistics.median(p99s), 3),
            "profile_ms": {k: round(v, 3) for k, v in prof.items()},
        }
        print(f"  {label:18s}: {result['speed'][label]['fps']:6.1f} fps (p50={result['speed'][label]['p50_ms']:.2f}ms p99={result['speed'][label]['p99_ms']:.2f}ms) range={prof.get('range',0):.3f} refine={prof.get('refine',0):.3f} cdef={prof.get('cdef',0):.3f}", flush=True)
    ivf.unlink(missing_ok=True)

    # 600-frame 60 Hz pipe latency
    pipe_cases = [
        ("rtx_1080p8M_B_p9", 0, "captureB", 1080, 8000, FLAGS_P9),
        ("rtx_1080p8M_A_p9", 0, "captureA", 1080, 8000, FLAGS_P9),
        ("rad_720p5M_B_p9",  1, "captureB",  720, 5000, FLAGS_P9),
        ("rad_720p5M_A_p9",  1, "captureA",  720, 5000, FLAGS_P9),
        ("rad_720p5M_B_p8b", 1, "captureB",  720, 5000, FLAGS_P8B),
        ("rad_720p6M_B_p8b", 1, "captureB",  720, 6000, FLAGS_P8B),
    ]
    for label, dev, clip, h, kbps, fl in pipe_cases:
        pdir = OUT / f"pipe_{label}"
        run([sys.executable, ROOT / "tools" / "pace_solo.py",
             "--clip", clip, "--height", str(h), "--device", str(dev),
             "--frames", "600", "--q", "160", "--zone", "56", "--kbps", str(kbps), "--flags", str(fl),
             "--mapped", "--warmup", "8", "--latency-only", "--out", pdir])
        meta = json.loads((pdir / "pipe.json").read_text(encoding="utf-8"))
        deliv = meta["delivery"]
        rt = meta["roundtrip"]
        result["pipe"][label] = {
            "late": deliv["over_one"],
            "p50_ms": round(deliv["p50_ms"], 3),
            "p99_ms": round(deliv["p99_ms"], 3),
            "max_ms": round(deliv["max_ms"], 3),
            "rt_p50_ms": round(rt["p50_ms"], 3),
            "rt_p99_ms": round(rt["p99_ms"], 3),
        }
        print(f"  pipe {label:18s}: late={deliv['over_one']}/600 deliv(p50={deliv['p50_ms']:.2f}, p99={deliv['p99_ms']:.2f}, max={deliv['max_ms']:.2f}) rt(p50={rt['p50_ms']:.2f}, p99={rt['p99_ms']:.2f})", flush=True)
        shutil.rmtree(pdir)

    save(OUT / "comparison.json", result)
    print(f"\nSaved {OUT / 'comparison.json'}", flush=True)


if __name__ == "__main__":
    main()
