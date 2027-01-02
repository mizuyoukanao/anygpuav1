"""Phase 13 AV1 measurements, run from the project root.

Keep the v0.16.0 executable and seven assets in build/p13/base/build.
Run baseline, blind, final, legacy, verify, parity and p010 with the current
build. Run timing and pipe on an otherwise idle system, then merge.
"""
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
from tempfile import TemporaryDirectory
import argparse
import json
import re
import statistics
import sys

import solo_phase10 as base
import solo_phase11 as old
import solo_phase12 as ext
from solo_common import sha, evaluate, save

ROOT = old.ROOT
WORK = ROOT / "build/p13"
OUT = ROOT / "results/solo-phase13"
WORK.mkdir(exist_ok=True)
base.BASELINE = WORK / "base"
P11 = old.P11
P13 = P11 | (1 << 46) | (1 << 45)
CAP = old.CLIPS
SETS = (*CAP, "pattern", "motion", "zoom", "fractal", "grain")
FIRST = ("holdout_detail", "holdout_noise")
BLIND = ("holdout_spin", "holdout_dither")
RATES = old.RATES
METRICS = (*old.METRICS, "psnr_cb", "psnr_cr")


def clip(name):
    if name in CAP:
        return old.clip_path(name, 1080)
    path = WORK / (name+".yuv")
    if path.exists() and path.stat().st_size == 120*1920*1080*3//2:
        return path
    if name in old.UNSEEN:
        return old.make_clip(WORK, name)
    sources = {
        "holdout_spin": "testsrc=size=1920x1080:rate=60,format=yuv420p,rotate=0.004*n:fillcolor=0x384258",
        "holdout_dither": "gradients=size=1920x1080:rate=60:nb_colors=3:c0=0x574070:c1=0xc4b85f:c2=0x3377a8:"
        "x0=1600:y0=220:x1=340:y1=770:speed=0.018,format=yuv420p,"
        "drawgrid=w=127:h=67:t=2:c=white@0.22,noise=alls=14:allf=t+u:all_seed=21857",
        "fractal": "mandelbrot=size=1920x1080:rate=60",
        "grain": "gradients=size=1920x1080:rate=60:nb_colors=4:c0=0x203040:c1=0xd0a060:c2=0x408050:c3=0x802030:"
                 "x0=100:y0=100:x1=1800:y1=900:speed=0.03,format=yuv420p,noise=alls=10:allf=t:all_seed=5",
        "holdout_detail": "testsrc2=s=2304x1296:r=60,drawgrid=w=37:h=29:t=1:c=white@0.35,"
                          "crop=1920:1080:x=192+180*sin(n/25):y=108+100*cos(n/13)",
        "holdout_noise": "smptehdbars=s=1920x1080:r=60,format=yuv420p,scroll=horizontal=0.002:vertical=0.001,"
                         "noise=alls=17:allf=t+u:all_seed=91247",
    }
    ext.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", sources[name], "-frames:v", 120,
             "-pix_fmt", "yuv420p", "-f", "rawvideo", path])
    return path


def svt(work, path, n, rate):
    ivf = work/"svt.ivf"
    p = ext.run(["ffmpeg", "-hide_banner", "-y", "-f", "rawvideo", "-s", "1920x1080", "-pix_fmt", "yuv420p",
                 "-r", 60, "-i", path, "-frames:v", n, "-c:v", "libsvtav1", "-preset", 11, "-b:v", str(rate)+"k",
                 "-g", 120, "-svtav1-params", "rtc=1:pred-struct=1:hierarchical-levels=2:enable-tf=0:lookahead=0:tune=1:rc=2",
                 "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv", ivf])
    if "11 / PSNR / low delay" not in p.stderr or f"CBR / {rate}" not in p.stderr or "Error parsing" in p.stderr:
        raise ValueError(p.stderr)
    return ivf


def point(args):
    name, enc, flags, rate, n, h = args
    dest = WORK/f"{name}-{enc}-{rate}-{n}-{h}.json"
    path = clip(name) if h == 1080 else old.clip_path(name, h)
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        ivf = svt(work, path, n, rate) if enc == "svt" else base.encode(
            work, path, h*16//9, h, n, 0, rate, flags, baseline=(enc in ("p10", "p11")))[3]
        ev = evaluate(ivf, path, work, n, h*16//9, h)
        pooled = json.loads((work/(ivf.stem+".vmaf.json")).read_text())["pooled_metrics"]
        row = dict(mbps=(ivf.stat().st_size-32-12*n)*0.00048/n, ivf=sha(ivf), frames=n, flags=flags,
                   pixels=ev["pixels"]["libdav1d"], version=ev["version"])
        for m in METRICS:
            row[m] = pooled["float_ssim" if m == "ssim" else m]["mean"]
        save(dest, row)
        print(dest.stem, round(row["vmaf"], 3), round(row["psnr_y"], 3), flush=True)
        return row


def quality(names, encoders, frames=None, h=1080, rates=RATES):
    def cases():
        for name in names:
            if h == 1080:
                clip(name)
            else:
                old.clip_path(name, h)
            for enc, flags in encoders.items():
                for rate in rates:
                    yield name, enc, flags, rate, frames or (180 if name in CAP else 120), h
    with ThreadPoolExecutor(4) as pool:
        list(pool.map(point, cases()))


def conformance(c, d, n=8):
    """Validate forward and reversed batches, with both device outputs decoded."""
    out = {}
    sizes = [(320, 180), (1600, 900), (1920, 1080), (1920, 1088)]
    if (c, d) == (420, 8):
        sizes.extend([(1280, 720), (1920, 1082)])
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        for w, h in sizes:
            ext.source(work/f"{w}x{h}.yuv", c, d, w, h, n)
        for gpu in (1, 0):
            jobs = []
            for w, h in sizes:
                for rate in (0, 8000):
                    key = f"{w}x{h}-{rate}"
                    jobs.append([f"{w}x{h}.yuv", key+".ivf", w, h, n, gpu,
                                160 if rate else 210, key, 64, 1, 120, 56, rate])
            # Keep pipelines live across both orders. Separate output names ensure
            # a stale state mismatch is visible even when the run ends on a key.
            reverse_jobs = [[src, "rev-"+file, w, h, n, gpu, q, "rev-"+key, *tail]
                            for src, file, w, h, n, gpu, q, key, *tail in reversed(jobs)]
            ext.batch(work, jobs+reverse_jobs, c, d, P13, validate=True)
            for reverse in (False, True):
                for src, file, w, h, _, _, q, key, *rest in jobs:
                    prefix = "rev-" if reverse else ""
                    ivf, recon = work/(prefix+file), work/(prefix+key+".blocks")
                    if recon.stat().st_size != (work/src).stat().st_size:
                        raise ValueError("recon length")
                    if not reverse:
                        stream = json.loads(
                            ext.run(["ffprobe", "-v", "error", "-show_streams", "-of", "json", ivf]).stdout)["streams"][0]
                        if (stream["width"], stream["height"], stream["pix_fmt"]) != (w, h, ext.fmt(c, d)):
                            raise ValueError(stream)
                        row = ext.decoded_hashes(ivf, recon)
                        out.setdefault(key, {})[str(gpu)] = row
                    else:
                        row = out[key][str(gpu)]
                        if (sha(ivf), sha(recon)) != (row["ivf"], row["recon"]):
                            raise ValueError(("order", key, gpu))
                    recon.unlink()
                print("batch", gpu, c, d, reverse, "PASS", flush=True)
        if any(row["0"] != row["1"] for row in out.values()):
            raise ValueError("device mismatch")
        save(WORK/f"conf-{c}-{d}.json", out)


def parity(name, flags=P13, n=180):
    rows = {}
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        for d in (10, 8):
            src = work/f"{d}.yuv"
            ext.source(src, 420, d, 1920, 1080, n, name)
            jobs = [[src.name, f"{rate}.ivf", 1920, 1080, n, 0, 160, rate, 64, 0, 120, 56, rate] for rate in RATES]
            ext.batch(work, jobs, 420, d, flags, base.BASELINE/"build/solo.exe" if flags == P11 else None)
            for rate in RATES:
                ivf = work/f"{rate}.ivf"
                row = ext.metrics(work, ivf, work/"10.yuv", 420, 10, 1920, 1080, n, expand=d == 8)
                row.update(mbps=(ivf.stat().st_size-32-12*n)*0.00048/n, ivf=sha(ivf), frames=n)
                rows.setdefault(str(rate), {})[str(d)] = row
                print(name, d, rate, round(row["vmaf"], 4), round(row["psnr_y"], 4), flush=True)
        save(WORK/f"parity-{flags}-{name}.json", rows)


def bd(rows, ref="p11"):
    result = {}
    for tag, pts in rows.items():
        if tag == ref:
            continue
        metrics = {}
        for k in METRICS:
            curves = [[(v["mbps"], v[k]) for v in group.values()] for group in (rows[ref], pts)]
            if any(len({v for _, v in curve}) != 4 for curve in curves):
                metrics[k] = None
            else:
                metrics[k] = old.bd_rate(*curves)["percent"]
        result[tag] = metrics
    return result


def collected(names, tags, h=1080):
    data = {}
    for name in names:
        rows = {}
        n = 180 if name in CAP else 120
        for tag in tags:
            rates = RATES if h == 1080 else (3000, 4000, 5000, 7000)
            pts = {str(r): WORK/f"{name}-{tag}-{r}-{n}-{h}.json" for r in rates}
            if all(p.exists() for p in pts.values()):
                rows[tag] = {k: json.loads(p.read_text()) for k, p in pts.items()}
        if "p11" in rows:
            data[name] = dict(points=rows, vs_p11=bd(rows), vs_svt=bd(rows, "svt") if "svt" in rows else {})
    return data


def regression(gpu, flags):
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        jobs = [[old.clip_path(name, 1080), f"{name}{r}.ivf", 1920, 1080, 48, gpu, 160, name+str(r), 64, 0, 120, 56, r]
                for name in CAP for r in (0, 8000)]
        result = {}
        for label, exe in [("before", base.BASELINE/"build/solo.exe"), ("after", None)]:
            ext.batch(work, jobs, 420, 8, flags, exe)
            result[label] = {job[1]: sha(work/job[1]) for job in jobs}
        if result["before"] != result["after"]:
            raise ValueError(("legacy", gpu, flags))
        print("legacy", gpu, flags, "PASS", flush=True)
        save(WORK/f"legacy-{gpu}-{flags}.json", result)


def speed(gpu, c, d):
    # Reuse pipelines within each three-run batch on identical source bytes.
    w, h, kbps = (1920, 1080, 8000) if gpu == 0 else (1280, 720, 5000)
    native = (c, d) != (420, 8)
    n = 60 if native else 180
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        out = {}
        for name in (("captureB",) if native else CAP):
            path = work/"source.yuv" if native else old.clip_path(name, h).resolve()
            if native:
                ext.source(path, c, d, w, h, n, name)
            runs = {}
            for label, flags in [("p11", P11), ("p13", P13)]:
                for depth in ([2] if native else [2, 1]):
                    tag = f"{label}-{depth}"
                    env = base.clean_env(SOLO_CHROMA=c, SOLO_BIT_DEPTH=d, SOLO_INFLIGHT=depth, SOLO_FLAGS=flags,
                                         SOLO_WARMUP=4, SOLO_DIR=base.BASELINE if label == "p11" else ROOT)
                    exe = Path(env["SOLO_DIR"])/"build/solo.exe"
                    manifest = work/"bench.txt"
                    manifest.write_text(
                        "".join(f"{path} {j}.ivf {w} {h} {n} {gpu} 160 b 64 0 120 56 {kbps}\n" for j in range(3)))
                    result = ext.run([exe, "--batch", manifest], env=env, cwd=work)
                    fps = list(map(float, re.findall(r" fps=([\d.]+)", result.stderr)))
                    hashes = {sha(work/f"{j}.ivf") for j in range(3)}
                    if len(hashes) != 1 or len(fps) != 3:
                        raise ValueError("unstable output")
                    runs[tag] = dict(fps=fps, ivf=hashes.pop())
                    if native:
                        (work/"0.ivf").rename(work/f"{tag}.ivf")
            for tag, row in runs.items():
                row["median"] = statistics.median(row["fps"])
                if native:
                    ivf = work/f"{tag}.ivf"
                    row["quality"] = ext.metrics(work, ivf, path, c, d, w, h, n)
                    row["mbps"] = (ivf.stat().st_size-32-12*n)*0.00048/n
                if row["ivf"] != runs[tag[:-1]+"2"]["ivf"]:
                    raise ValueError("inflight mismatch")
            out[name] = runs
            print("speed", gpu, c, d, name, {k: r["median"] for k, r in runs.items()}, flush=True)
        save(WORK/f"speed-{gpu}-{c}-{d}.json", out)


def deadline():
    out = {}
    for gpu, h, kbps in [(0, 1080, 8000), (1, 720, 5000)]:
        for name in CAP:
            for tag, flags in (("p11", P11), ("p13", P13)):
                with TemporaryDirectory(dir=WORK) as tmp:
                    work = Path(tmp)/"pipe"
                    env = base.clean_env()
                    if tag == "p11":
                        env["SOLO_DIR"] = str(base.BASELINE)
                    ext.run([sys.executable, ROOT/"tools/pace_solo.py", "--clip", name, "--height", h, "--device", gpu,
                             "--frames", 600, "--q", 160, "--zone", 56, "--kbps", kbps, "--flags", flags,
                             "--mapped", "--warmup", 8, "--latency-only", "--out", work], env=env)
                    meta = json.loads((work/"pipe.json").read_text())
                    key = f"{gpu}-{name}-{tag}"
                    out[key] = {k: meta[k] for k in ("delivery", "roundtrip", "slip", "mbps")}
                    print(key, out[key]["delivery"], flush=True)
                    save(WORK/"deadline.json", out)


def range_trial():
    """Check whether the iGPU benefits from a larger group or cooperative range coding."""
    runs = {}
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        baseline = json.loads((WORK/"speed-1-420-8.json").read_text())
        for label, setting in [("default", {}), ("group64", {"SOLO_RANGE_GROUP": 64}),
                               ("cooperative", {"SOLO_RANGE_COOP": 1})]:
            env = base.clean_env(SOLO_FLAGS=P13, SOLO_WARMUP=4, SOLO_DIR=ROOT, **setting)
            manifest = work/"bench.txt"
            manifest.write_text("".join(
                f"{old.clip_path(name, 720).resolve()} {name}{j}.ivf 1280 720 180 1 160 b 64 0 120 56 5000\n"
                for name in CAP for j in range(3)))
            result = ext.run([ROOT/"build/solo.exe", "--batch", manifest], env=env, cwd=work)
            fps = list(map(float, re.findall(r" fps=([\d.]+)", result.stderr)))
            if len(fps) != 6 or ("range_coop=64" if label == "cooperative" else "range_coop=0") not in result.stderr:
                raise ValueError(result.stderr)
            runs[label] = {}
            for i, name in enumerate(CAP):
                hashes = {sha(work/f"{name}{j}.ivf") for j in range(3)}
                if hashes != {baseline[name]["p13-2"]["ivf"]}:
                    raise ValueError("range output mismatch")
                values = fps[3*i:3*i+3]
                runs[label][name] = dict(fps=values, median=statistics.median(values), ivf=hashes.pop())
                print(label, name, values, flush=True)
    save(WORK/"range-trial.json", runs)


def final_quality():
    base.encode(WORK/"warm", clip("captureB"), 1920, 1080, 4, 0, 8000, P13)
    quality((*SETS, *BLIND), {"p13": P13})
    quality(CAP, {"p11": P11, "p13": P13}, h=720, rates=(3000, 4000, 5000, 7000))


def verify_matrix():
    with ThreadPoolExecutor(4) as pool:
        tasks = [pool.submit(conformance, c, d) for c, d in ext.FORMATS]
        for future in tasks:
            future.result()


def legacy_matrix():
    with ThreadPoolExecutor(3) as pool:
        tasks = [pool.submit(regression, gpu, f) for f in reversed(ext.FLAGS) for gpu in (0, 1)]
        for future in tasks:
            future.result()


def p010():
    from verify_integrations import parse_ivf
    results = {}
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        width, height = 320, 180
        ext.source(work/"source.yuv", 420, 10, width, height, 8)
        args = ["-v", "error", "-f", "rawvideo", "-s", "320x180", "-framerate", 60, "-pix_fmt"]
        ext.run(["ffmpeg", *args, "yuv420p10le", "-i", work/"source.yuv", "-pix_fmt", "p010le", work/"p010.yuv"])
        for gpu in (0, 1):
            for pixel, path in [("yuv420p10le", "source.yuv"), ("p010le", "p010.yuv")]:
                ivf = work/f"{gpu}-{pixel}.ivf"
                ext.run([ROOT/"build/ffmpeg-solo/ffmpeg.exe", *args, pixel, "-i", work/path,
                         "-c:v", "anygpu_solo_av1", "-gpu", gpu, "-preset", "phase13", "-b:v", "8M", "-g", 120, ivf],
                        env=base.clean_env(SOLO_DIR=ROOT))
                packets = parse_ivf(ivf)[1]
                if len(packets) != 8:
                    raise ValueError("frame count")
                results[f"{gpu}-{pixel}"] = sha(ivf)
                if gpu == 0 and pixel == "yuv420p10le":
                    reference = packets
                if packets != reference:
                    raise ValueError("P010 mismatch")
        save(WORK/"p010.json", results)
        print("P010 packets match on both GPUs", flush=True)


def scalar_validation(gpu):
    with TemporaryDirectory(dir=WORK) as tmp:
        work = Path(tmp)
        path = clip("captureB")
        hashes = {}
        for dot in (0, 1):
            _, _, log, ivf = base.encode(
                work, path, 1920, 1080, 12, gpu, 8000, P13, SOLO_DP4A=dot,
                VK_INSTANCE_LAYERS="VK_LAYER_KHRONOS_validation",
                VK_LAYER_ENABLES="VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT",
                VK_LOADER_DEBUG="layer")
            if (f"dp4a={dot}" not in log or "vklayer_khronos_validation" not in log.lower()
                    or re.search(r"Validation (Error|Warning)|VUID-|SYNC-HAZARD", log)):
                raise ValueError(log)
            hashes[str(dot)] = sha(ivf)
        if hashes["0"] != hashes["1"]:
            raise ValueError("scalar/DP4A mismatch")
        save(WORK/f"scalar-{gpu}.json", hashes)
        print(gpu, "scalar and DP4A validation PASS", flush=True)


def merge():
    def load(name):
        return json.loads((WORK/f"{name}.json").read_text(encoding="utf-8"))
    out = dict(base="8881f11", flags=dict(p10=old.P10, p11=P11, p13=P13), devices=old.GPU,
               metrics="BT.709 limited, libvmaf v0.6.1, all frames, actual Mbps, 4-point PCHIP",
               svt="FFmpeg libsvtav1 v4.1.0-125-gf4872c65, preset 11 RTC, low delay CBR, GOP 120",
               blind=list(BLIND), inputs={name: sha(clip(name)) for name in (*SETS, *BLIND)},
               quality=collected((*SETS, *BLIND), ["p11", "svt", "p13"]),
               quality720=collected(CAP, ["p11", "p13"], 720),
               parity_before={name: load(f"parity-{P11}-{name}") for name in (*CAP, "pattern")},
               parity={name: load(f"parity-{P13}-{name}") for name in (*CAP, "pattern")},
               legacy={f"{gpu}-{f}": load(f"legacy-{gpu}-{f}") for gpu in (0, 1) for f in ext.FLAGS},
               conformance={ext.fmt(c, d): load(f"conf-{c}-{d}") for c, d in ext.FORMATS},
               speed={f"{gpu}-{ext.fmt(c,d)}": load(f"speed-{gpu}-{c}-{d}")
                      for gpu in (0, 1) for c, d in ext.FORMATS},
               scalar={str(gpu): load(f"scalar-{gpu}") for gpu in (0, 1)},
               p010=load("p010"), deadline=load("deadline"))
    if len(out["quality"]) != 9 or any(len(row["points"]) != 3 for row in out["quality"].values()):
        raise ValueError("missing clip or encoder")
    out["regression_quality"] = collected(("grain", "motion"), ["p10", "p11", "p13"])
    if len(out["regression_quality"]) != 2:
        raise ValueError("missing regression clip")
    for row in out["regression_quality"].values():
        if set(row["points"]) != {"p10", "p11", "p13"}:
            raise ValueError("missing regression encoder")
        row["vs_p10"] = bd(row["points"], "p10")
    if len(out["quality720"]) != 2 or any(len(row["points"]) != 2 for row in out["quality720"].values()):
        raise ValueError("missing 720p point")
    if any(v["before"] != v["after"] or len(v["after"]) != 4 for v in out["legacy"].values()):
        raise ValueError("legacy binary mismatch")
    if any(out["legacy"][f"0-{f}"] != out["legacy"][f"1-{f}"] for f in ext.FLAGS):
        raise ValueError("legacy GPU mismatch")
    if any(out["quality720"][name]["points"]["p11"][rate]["ivf"] != row["ivf"]
           for name in CAP for rate, row in out["quality720"][name]["points"]["p13"].items()):
        raise ValueError("720p bitstream changed")
    if set(out["deadline"]) != {f"{g}-{s}-{tag}" for g in (0, 1) for s in CAP for tag in ("p11", "p13")}:
        raise ValueError("partial deadline test")
    out["bd10"] = {}
    for name in (*CAP, "pattern"):
        rows = {}
        for tag, key in [("p11", "parity_before"), ("p13", "parity")]:
            pairs = out[key][name]
            if set(pairs) != set(map(str, RATES)):
                raise ValueError("partial parity test")
            rows[tag] = {rate: dict(pair["10"], ssim=pair["10"]["float_ssim"])
                         for rate, pair in pairs.items()}
        out["bd10"][name] = bd(rows)["p13"]
    for c, d in ext.FORMATS:
        rows = out["conformance"][ext.fmt(c, d)]
        if len(rows) != (12 if (c, d) == (420, 8) else 8):
            raise ValueError("partial conformance test")
        for pair in rows.values():
            if pair["0"] != pair["1"] or any(pair["0"][k] != pair["0"]["recon"] for k in ext.DECODERS):
                raise ValueError("pixel or IVF mismatch")
    out["conditions"] = dict(
        conformance=dict(frames=8, gop=120, qindex=[210, 160], kbps=[0, 8000], deadzone=56,
                         order=["forward", "reverse"], validation_and_sync=list(out["conformance"])),
        legacy=dict(frames=48, gop=120, qindex=160, kbps=[0, 8000], deadzone=56, size="1920x1080"),
        speed=dict(warmup=4, runs=3, frames420p=180, frames_extended=60,
                   rtx="1920x1080/8000", radeon="1280x720/5000"),
        pipe=dict(warmup=8, frames=600, hz=60, threshold_ms=1000/60, mapped=True),
        quality=dict(fps=60, gop=120, qindex=160, deadzone=56, rates_kbps=RATES))
    # Trials are historical data. Rejected shader variants are not in the released mask.
    if (WORK/"lab-grain.json").exists():
        out["experiments"] = dict(
            first=collected((*SETS, *FIRST), ["p11", "svt", "first"]),
            full=collected(SETS, ["p11", "adapt", "wht", "rd", "knobs"]),
            stride4={s: load("lab-"+s) for s in (*CAP, "motion", "grain")})
    elif (OUT/"comparison.json").exists():
        previous = json.loads((OUT/"comparison.json").read_text(encoding="utf-8"))
        if previous.get("base") == out["base"] and "experiments" in previous:
            out["experiments"] = previous["experiments"]
    if (WORK/"range-trial.json").exists():
        out.setdefault("experiments", {})["range_radeon"] = load("range-trial")
    from package_solo_linux import ASSETS
    out["assets"] = {name: sha(ROOT/name) for name in ASSETS}
    out["baseline_assets"] = {name: sha(base.BASELINE/name) for name in ASSETS}
    OUT.mkdir(parents=True, exist_ok=True)
    save(OUT/"comparison.json", out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sections", nargs="+", choices=["baseline", "blind",
                        "final", "verify", "legacy", "parity", "p010", "timing", "range", "pipe", "merge"])
    for section in parser.parse_args().sections:
        if section == "baseline":
            quality(SETS, {"p11": P11, "svt": None})
            quality(("grain", "motion"), {"p10": old.P10})
        elif section == "blind":
            quality(BLIND, {"p11": P11, "svt": None})
        elif section == "final":
            final_quality()
        elif section == "verify":
            verify_matrix()
            for gpu in (0, 1):
                scalar_validation(gpu)
        elif section == "legacy":
            legacy_matrix()
        elif section == "parity":
            for name in (*CAP, "pattern"):
                parity(name, P11)
                parity(name)
        elif section == "p010":
            p010()
        elif section == "timing":
            for c, d in ext.FORMATS:
                for gpu in (0, 1):
                    speed(gpu, c, d)
        elif section == "pipe":
            deadline()
        elif section == "range":
            range_trial()
        else:
            merge()


if __name__ == "__main__":
    main()
