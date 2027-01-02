#!/usr/bin/env python3
"""AV2-5 measurements. See docs/solo-av2.md for the isolated 8881f11 build."""
import concurrent.futures as futures
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import threading
import time

import solo_av2_verify as v
from solo_av2_phase4 import read, timeline

OUT = v.ROOT / "results/solo-av2-phase5"
WORK = v.ROOT / "build/av25"
BASE = WORK / "base/build" / v.ENCODER.name
CURRENT = v.ENCODER
DEV = ("captureB", "captureA", "pattern", "motion", "zoom", "fractal", "grain")
v.OUT = WORK


def prepare(holdout=False):
    old = read(v.ROOT / "results/solo-av2-phase4/comparison.json")
    sources = read(v.ROOT / "results/solo-av2-phase3/comparison.json")["blind"]["sources"]
    if holdout:
        sources = {
            "holdout_av2_a": "testsrc2=s=1920x1080:r=60,rotate=0.003*n:fillcolor=gray,hue=h=2*n,format=yuv420p",
            "holdout_av2_b": "mandelbrot=s=1920x1080:r=60:start_x=-0.155:start_y=1.025:end_pts=245,format=yuv420p,noise=alls=7:allf=t+u:all_seed=710335",
        }
    clips = {}
    for name in (sources if holdout else DEV):
        path = WORK / (name + ".yuv")
        if name in v.CLIPS:
            path = v.hd_clip(WORK, name, 1080)
        elif not path.exists():
            if name in sources:
                v.run(["ffmpeg", "-v", "error", "-filter_threads", 1, "-f", "lavfi", "-i", sources[name],
                       "-frames:v", 120, "-threads", 1, "-f", "rawvideo", path])
            else:
                v.make_clip(WORK, name)
        digest = v.sha(path)
        if not holdout:
            prior = next(old[g]["inputs"][name] for g in ("quality", "generated", "blind") if name in old[g]["inputs"])
            v.expect(prior == digest, name + " input")
        clips[name] = dict(sha256=digest, frames=180 if name in v.CLIPS else 120, source=sources.get(name))
    v.save(WORK / ("holdout.json" if holdout else "dev.json"), clips)


def quality(mask, holdout=False):
    clips = read(WORK / ("holdout.json" if holdout else "dev.json"))
    label = "base" if mask == 191 else str(mask)
    v.ENCODER = BASE if mask == 191 else CURRENT
    dest = WORK / (("blind-" if holdout else "dev-") + label + ".json")
    rows = read(dest) if dest.exists() else {}
    def measure(job):
        clip, rate = job
        yuv = v.hd_clip(WORK, clip, 1080) if clip in v.CLIPS else WORK / (clip + ".yuv")
        frames = clips[clip]["frames"]
        with tempfile.TemporaryDirectory(dir=WORK) as folder:
            work = Path(folder)
            obu = work / "s.obu"
            v.encode(yuv, obu, 1920, 1080, frames, 0, "--kbps", rate, "--tools", mask, "--quiet",
                     "--cache", WORK / f"quality-{mask}-{threading.get_ident()}.cache")
            return clip, rate, v.score(obu, yuv, work, frames)
    with futures.ThreadPoolExecutor(3) as pool:
        jobs = [(c, r) for c in clips for r in v.RATES if str(r) not in rows.get(c, {})]
        for clip, rate, row in pool.map(measure, jobs):
            rows.setdefault(clip, {})[str(rate)] = row
            v.save(dest, rows)
            print(label, clip, rate, row["vmaf"], flush=True)
    v.ENCODER = CURRENT
    if mask != 191:
        summarize(rows, read(dest.with_name(dest.name.replace(label, "base"))))


def replay():
    """Recheck the scored streams against the final encoder without fitting new parameters."""
    jobs = []
    for group, masks in (("dev", (191, 447, 703, 959, 1471, 1983)), ("blind", (191, 447, 1983))):
        clips = read(WORK / ("dev.json" if group == "dev" else "holdout.json"))
        for mask in masks:
            label = "base" if mask == 191 else str(mask)
            for clip, curve in read(WORK / f"{group}-{label}.json").items():
                jobs.extend((mask, clip, clips[clip]["frames"], rate, row["obu"]) for rate, row in curve.items())

    def check(job):
        mask, clip, frames, rate, digest = job
        yuv = v.hd_clip(WORK, clip, 1080) if clip in v.CLIPS else WORK / (clip + ".yuv")
        with tempfile.TemporaryDirectory(dir=WORK) as folder:
            obu = Path(folder) / "s.obu"
            v.encode(yuv, obu, 1920, 1080, frames, 0, "--kbps", rate, "--tools", mask, "--quiet",
                     "--cache", WORK / f"replay-{mask}-{threading.get_ident()}.cache")
            key = f"{clip}-{mask}-{rate}"
            v.expect(v.sha(obu) == digest, key + " final OBU")
            return key, digest

    with futures.ThreadPoolExecutor(3) as pool:
        return dict(pool.map(check, jobs))


def summarize(rows, base):
    bd = v.compare(rows, {c: {"av24": base[c]} for c in rows})["vs_av24"]
    for name in rows:
        for metric in ("psnr_cb", "psnr_cr"):
            bd[name][metric] = v.bd_rate([(p["mbps"], p[metric]) for p in base[name].values()],
                                        [(p["mbps"], p[metric]) for p in rows[name].values()])
            bd[name][metric + "_delta_db"] = statistics.mean(
                row[metric] - base[name][r][metric] for r, row in rows[name].items())
    return bd


def additions():
    cases = {}
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        saturated = Path(td) / "saturated.yuv"
        with saturated.open("wb") as stream:
            for frame in range(6):
                for plane, n in enumerate((64, 32, 32)):
                    stream.write(bytes(255 * (((x * 4 // n) ^ (y * 4 // n) ^ frame ^ (plane == 2)) & 1)
                                       for y in range(n) for x in range(n)))
        cases["cfl-saturated"] = (saturated, 64, 64, 6, ("--q", 1, "--gop", 1, "--tools", 447))
        for w, h, count, grid, masks, quantizers in (
                (66, 50, 8, "1x1", (256, 512, 768), (1, 140, 255)),
                (320, 180, 18, "2x2", (447, 703, 959, 1471, 1983, 197 | 768, 199 | 768), (1, 91, 141, 191, 255)),
                (200, 136, 11, "4x4", (959, 1983), (90, 190)),
                (1280, 720, 7, "16x8", (959, 1983), (120, 145)),
                (1920, 1080, 8, "4x8", (959, 1471), (126, 120)),
                (3840, 2160, 4, "16x8", (1983,), (126,))):
            yuv = Path(td) / f"{w}x{h}.yuv"
            v.scaled_clip(yuv, w, h, (("captureA", 75, count),))
            for i, mask in enumerate(masks):
                q = quantizers[i % len(quantizers)]
                cases[f"{w}x{h}-{mask}-q{q}"] = (yuv, w, h, count, ("--q", q, "--tiles", grid, "--tools", mask))
        for q in (8, 25, 49, 90, 91, 140, 141, 190, 191, 230):
            cases[f"combo-q{q}"] = (Path(td) / "320x180.yuv", 320, 180, 18,
                                     ("--q", q, "--tiles", "2x2", "--tools", 1983))
        return v.matrix("phase5", cases)


def odd_dimensions():
    """The I420 CLI rejects odd pixel dimensions, including with both new tools."""
    rows = {}
    for w, h in ((65, 50), (66, 49), (65, 49)):
        result = subprocess.run([CURRENT, "-", "-", str(w), str(h), "1", "--tools", "1983"],
                                input=b"", capture_output=True)
        msg = result.stderr.decode(errors="replace").strip()
        key = f"{w}x{h}"
        v.expect(result.returncode and not result.stdout and "even sides" in msg, key + " rejected")
        rows[key] = dict(exit_code=result.returncode, diagnostic=msg)
    return rows


def legacy():
    rows = {}
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        for w, h, f in ((320, 180, 20), (1920, 1080, 18)):
            yuv = Path(td) / "in.yuv"
            v.scaled_clip(yuv, w, h, (("captureB", 100, f // 2), ("captureA", 400, f // 2)))
            for mask in (7, 191, 197, 199):
                row = {}
                try:
                    for name, binary in (("av24", BASE), ("av25", CURRENT)):
                        v.ENCODER = binary
                        target = Path(td) / "s.obu"
                        v.encode(yuv, target, w, h, f, 0, "--tools", mask, "--q", 126,
                                 "--cache", Path(td) / f"{name}-{w}.cache")
                        row[name] = v.sha(target)
                finally:
                    v.ENCODER = CURRENT
                key = f"{w}x{h}-{mask}"
                v.expect(row["av24"] == row["av25"], key + " vs 8881f11")
                rows[key] = row
    return rows


def paired(*, pipe_preset=False):
    rows = {}
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        for gpu, h, rate, mask, frames in ((0, 1080, 8000, 191, 180), (1, 720, 5000, 197, 121)):
            if pipe_preset and not gpu:
                continue
            for c in v.CLIPS:
                src = v.hd_clip(Path(td), c, h)
                target = Path(td) / "s.obu"
                trials = {key: dict(fps=[]) for key in ("av24", "av25")}
                for i in range(6):
                    for j in (i % 2, 1 - i % 2):
                        name = ("av24", "av25")[j]
                        opts = ["--tools", mask, "--kbps", rate, "--cache", Path(td) / f"{gpu}-{j}.cache"]
                        if gpu == 0:
                            opts.extend(["--tiles", "16x8"])
                        elif pipe_preset:
                            opts.extend(["--tiles", "16x8", "--key-budget-pct", "50"])
                        if i == 0:
                            opts.append("--profile")
                        try:
                            v.ENCODER = (BASE, CURRENT)[j]
                            log = v.encode(src, target, h * 16 // 9, h, frames, gpu, *opts).stderr
                        finally:
                            v.ENCODER = CURRENT
                        row = trials[name]
                        if not i:
                            row.update(obu=v.sha(target), description=log.splitlines()[0],
                                       ms={k: float(m) for k, m in re.findall(r"^  (\w+) +([\d.]+) ms$", log, re.M)})
                        else:
                            row["fps"].append(float(re.search(r"([\d.]+) fps", log)[1]))
                            if v.sha(target) != row["obu"]:
                                raise ValueError("unstable OBU")
                v.expect(trials["av24"]["obu"] == trials["av25"]["obu"], c + " paired OBU")
                for r in trials.values():
                    r["median"] = statistics.median(r["fps"])
                key = f"{v.GPU[gpu]}_{c}"
                rows[key] = dict(frames=frames, tools=mask, kbps=rate, **trials)
                if pipe_preset:
                    scores = rows[key]["quality"] = {}
                    for grid, pct in (("16x8", 50), ("8x8", 100)):
                        v.encode(src, target, 1280, 720, frames, gpu, "--tools", mask, "--kbps", rate,
                                 "--tiles", grid, "--key-budget-pct", pct, "--cache", Path(td) / "score.cache")
                        scores[grid] = v.score(target, src, Path(td), frames, 1280, 720)
                    v.expect(scores["16x8"]["obu"] == trials["av25"]["obu"], c + " pipe score")
                    v.expect(scores["8x8"]["obu"] == read(WORK / "paired.json")[key]["av25"]["obu"],
                             c + " auto score")
                print(key, [r["median"] for r in trials.values()], flush=True)
    return rows


def deadlines():
    return v.pipe(True, frame_count=600, configurations=[
        (0, 1080, 8000, 60, 191, "16x8", 100),
        (1, 720, 5000, 60, 197, "16x8", 50),
        (1, 720, 5000, 30, 197, "16x8", 50)])


def baseline_deadlines():
    try:
        v.ENCODER = BASE
        return deadlines()
    finally:
        v.ENCODER = CURRENT


def synchronous():
    """Prove both C API paths on exactly the file used for playback."""
    stream = WORK / "player.obu"
    with tempfile.TemporaryDirectory(dir=WORK) as td:
        path = Path(td) / "rec.yuv"
        v.decode(stream, path)
        hashes = {"dav2d": v.sha(path)}
        env = dict(os.environ, SOLO_AV2_DEC_CACHE=str(WORK / "av25.cache.dec"))
        for name, extra in (("sync", []), ("async", ["--async"])):
            v.run([CURRENT.with_name("test_solo_av2_dec" + v.EXE), stream, 0, path, *extra], env=env)
            hashes[name] = v.sha(path)
            v.expect(hashes[name] == hashes["dav2d"], "600 frames " + name)
    return hashes


def decode_speed():
    rows = {}
    stream = WORK / "player.obu"
    for i in range(4):
        for j in (i % 2, 1 - i % 2):
            name = ("av24", "av25")[j]
            row = rows.setdefault(name, dict(async_fps=[], ffmpeg_fps=[]))
            binary = (BASE, CURRENT)[j].with_name("test_solo_av2_dec" + v.EXE)
            ff = (WORK / "old-player", v.ROOT / "build/av2-player")[j] / ("ffmpeg" + v.EXE)
            env = dict(os.environ, SOLO_AV2_GPU="0", SOLO_AV2_REQUIRE_GPU="1",
                       SOLO_AV2_DEC_CACHE=str(WORK / (name + ".cache.dec")))
            if i == 0:
                env["SOLO_AV2_DEC_PROFILE"] = "1"
            log = v.run([binary, stream, 0, "--download", "--async"], env=env)
            if i == 0:
                row["profile"] = log.stderr
                continue
            row["async_fps"].append(599 / float(re.search(r"subsequent ([\d.]+)", log.stdout)[1]))
            start = time.perf_counter()
            stats = v.run([ff, "-hide_banner", "-nostats", "-threads", 4, "-vcodec", "anygpu_solo_av2_dec",
                           "-i", stream, "-an", "-c:v", "rawvideo", "-f", "null", "-"], env=env)
            row["ffmpeg_fps"].append(600 / (time.perf_counter() - start))
            v.expect("frame=  600" in stats.stderr or re.search(r"frame=\s*600\b", stats.stderr), name + " GPU 600")
    return dict(input_sha256=v.sha(stream), results=rows)


def merge():
    data = dict(reference="8881f11", default_tools=191, rates_kbps=v.RATES, encoder="Solo GPU AV2-5",
                decode="dav2d --strict 1", model="vmaf_v0.6.1", ssim="float_ssim",
                integration="PCHIP log(actual Mbps) over common quality range",
                delta_db="arithmetic mean of paired nominal-rate PSNR differences")
    for name in ("dev", "holdout", "standalone", "edges", "tools", "additions", "odd_dimensions", "legacy", "replay", "paired",
                 "pipe_speed", "deadlines", "baseline_deadlines", "decode_speed", "timeline", "cpu", "gpu", "gpu4", "synchronous"):
        path = WORK / (name + ".json")
        if path.exists():
            data[name] = read(path)
    if "gpu4" in data and "gpu" in data:
        display = data["display"] = {}
        for version, label in (("av24", "gpu4"), ("av25", "gpu")):
            runs = [data[label]] + [read(p) for p in sorted(WORK.glob(f"display-{version}-*.json"))]
            display[version] = dict(runs=[r["play"] for r in runs],
                                    median_cpu_pct=statistics.median(r["play"]["cpu_pct"] for r in runs))
    log = WORK / "isolated.log"
    if log.exists():
        data["staged_integration_log"] = log.read_text(encoding="utf-8-sig").splitlines()
    for group in ("dev", "blind", "dense"):
        base = read(WORK / (("blind" if group == "blind" else "dev") + "-base.json"))
        results = {"base": base}
        for path in sorted(WORK.glob(group + "-[0-9]*.json")):
            rows = read(path)
            if set(rows) != set(base) or not all(len(r) == 4 for r in rows.values()):
                raise ValueError("incomplete curve: " + path.name)
            bd = summarize(rows, base)
            mean = {m: statistics.mean(r[m]["percent"] for r in bd.values()) for m in v.METRICS}
            for m in ("psnr_cb", "psnr_cr"):
                rates = [r[m]["percent"] for r in bd.values()]
                mean[m] = statistics.mean(rates) if None not in rates else None
            for m in ("psnr_cb_delta_db", "psnr_cr_delta_db"):
                mean[m] = statistics.mean(r[m] for r in bd.values())
            results[path.stem.split("-")[-1]] = dict(points=rows, bd=bd, mean=mean)
        data[group + "_curves"] = results
    prior = read(v.ROOT / "results/solo-av2-phase4/comparison.json")
    data["archived_av24_obu_matches"] = {}
    for group in ("quality", "generated", "blind"):
        matches = sum(data["dev_curves"]["base"][c][rate]["obu"] == p["obu"]
                      for c, curve in prior[group]["points"].items() for rate, p in curve.items())
        v.expect(matches == len(prior[group]["points"]) * len(v.RATES), group + " AV2-4 curve")
        data["archived_av24_obu_matches"][group] = matches
    for section in ("edges", "tools"):
        if section in data:
            matches = sum(r["obu_sha256"] == prior[section][key]["obu_sha256"]
                          for key, r in data[section].items())
            v.expect(matches == len(prior[section]), section + " matches archived AV2-4")
            data["archived_av24_obu_matches"][section] = matches
    v.save(OUT / "comparison.json", data)


def main():
    WORK.mkdir(exist_ok=True, parents=True)
    OUT.mkdir(exist_ok=True, parents=True)
    os.chdir(v.ROOT)
    for task in sys.argv[1:]:
        if task == "merge":
            merge()
        elif task in ("dev", "holdout"):
            prepare(task == "holdout")
        elif task.isdigit() or task.startswith("blind-"):
            quality(int(task.split("-")[-1]), task.startswith("blind-"))
        else:
            v.save(WORK / (task + ".json"), SECTIONS[task]())


SECTIONS = {"additions": additions, "odd_dimensions": odd_dimensions, "legacy": legacy,
            "paired": paired, "deadlines": deadlines, "replay": replay,
            "pipe_speed": lambda: paired(pipe_preset=True),
            "baseline_deadlines": baseline_deadlines, "synchronous": synchronous,
            "decode_speed": decode_speed, "edges": v.edges, "tools": v.tools, "standalone": v.standalone,
            "timeline": lambda: timeline(WORK / "player.obu")}

if __name__ == "__main__":
    main()
