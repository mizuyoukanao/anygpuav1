"""One-command Solo kit verification. Run from any directory via solo_linux_test.sh."""
import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import subprocess as sp
import sys

from solo_common import save

FLAGS = (423, 1447, 98215, 491431, 2588583, 35094439, 303529895, 840400807, 1914142631, 4061626279, 8356593575)


def environment(out):
    with (out/'environment.log').open('w', encoding='utf-8') as log:
        def probe(*cmd, select=None):
            print('$', *cmd, file=log)
            try:
                output = sp.check_output(cmd, stderr=sp.STDOUT, timeout=45, text=True, errors='replace')
            except (OSError, sp.SubprocessError) as exc:
                print(exc, getattr(exc, 'output', ''), file=log)
                return ''
            for line in output.splitlines():
                if not select or any(word in line.split() for word in select):
                    print(line, file=log)
            return output
        probe('uname', '-a')
        probe('cat', '/etc/os-release')
        probe('lscpu')
        vk = probe('vulkaninfo', '--summary')
        probe('nvidia-smi')
        probe('lspci', '-nn')
        probe('ffmpeg', '-version')
        probe('ffprobe', '-version')
        codecs = ('libdav1d', 'libaom-av1')
        dec = probe('ffmpeg', '-hide_banner', '-decoders', select=codecs)
        filters = probe('ffmpeg', '-hide_banner', '-filters', select=['libvmaf'])
        return dict(decoders={c:c in dec.split() for c in codecs}, libvmaf='libvmaf' in filters.split(),
                    validation='VK_LAYER_KHRONOS_validation' in vk)


def run(out, *cmd):
    cmd = list(map(str, cmd))
    print('$', *cmd, flush=True)
    with (out/'run.log').open('a', encoding='utf-8') as log:
        print('$', *cmd, file=log, flush=True)
        with sp.Popen(cmd, stdout=sp.PIPE, stderr=sp.STDOUT, text=True, errors='replace') as process:
            for line in process.stdout:
                log.write(line)
                print(line, end='', flush=True)
            if process.wait():
                raise sp.CalledProcessError(process.returncode, cmd)


def report(out, data):
    save(out/'summary.json', data)
    lines = ['# Solo Linux test', '', f"Device {data['device']} · {data['status']}",
             f"Validation requested: {data['validation_requested']} · Boundary suites: {len(data['edges'])}/15",
             '', '[Environment](environment.log) · [Commands](run.log)', '',
             '| Clip | Flags | fps | p50 ms | p99 ms | VMAF | PSNR Y | SSIM | 60 Hz p99 ms | Late |',
             '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|']
    for r in data['runs']:
        q = r['quality']
        metrics = [q.get(k, {}).get('mean', 'N/A') for k in ('vmaf','psnr_y','float_ssim')]
        fields = [r['clip'], r['flags'], r['fps'], r['p50_ms'], r['p99_ms'], *metrics,
                  r['delivery']['p99_ms'], r['delivery']['over_one']]
        lines.append('| ' + ' | '.join(f'{x:.3f}' if isinstance(x,float) else str(x) for x in fields) + ' |')
    if 'error' in data:
        lines.extend(['', data['error']])
    (out/'summary.md').write_text('\n'.join(lines)+'\n', encoding='utf-8')


def benchmark(out, args, data, label, src, w, h, n):
    for flags in FLAGS:
        folder = out/f'{label}-{flags}'
        opts = ['--yuv', src, '--width', w, '--height', h, '--frames', n,
                '--flags', flags, '--q', 160, '--zone', 56, '--kbps', 8000]
        run(out, sys.executable, 'tools/check_solo.py', '--devices', args.device,
            '--repeats', 1, '--out', folder, *opts, *(['--skip-validation'] if args.skip_validation else []))
        # The pipe run warms the GPU first; its IVF must still equal the
        # cold file encode above (SOLO_WARMUP is bit-exact by design).
        run(out, sys.executable, 'tools/pace_solo.py', '--device', args.device,
            '--latency-only', '--warmup', args.warmup, '--out', folder/'pipe', *opts)
        check = json.loads((folder/'solo.json').read_text(encoding='utf-8'))
        pipe = json.loads((folder/'pipe/pipe.json').read_text(encoding='utf-8'))
        if check['ivf_sha256'] != pipe['ivf_sha256']:
            raise ValueError('file/pipe IVF mismatch')
        profile = next(t for t in check['trials'] if t['phase']=='profile')
        data['runs'].append(dict(clip=label, width=w, height=h, frames=n, flags=flags,
            gpu=check['devices'][str(args.device)], mbps=check['mbps'], quality=check['quality'],
            gpu_ms=profile['gpu_ms'], filter_ms=profile.get('filter_ms'), peak_bytes=pipe['peak_bytes'],
            delivery=pipe['delivery'], roundtrip=pipe['roundtrip'], **check['summary'][str(args.device)]))
        report(out, data)
        for path in (folder/'gpu.ivf', folder/'pipe/gpu.ivf'):
            path.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', type=int, default=0)
    parser.add_argument('--yuv', type=Path)
    parser.add_argument('--width', type=int, default=1920)
    parser.add_argument('--height', type=int, default=1080)
    parser.add_argument('--frames', type=int, default=120)
    parser.add_argument('--skip-validation', action='store_true')
    parser.add_argument('--warmup', type=int, default=8, help='SOLO_WARMUP frames before the 60 Hz pipe run')
    args = parser.parse_args()
    if not 2 <= args.frames <= 600 or args.device < 0:
        parser.error('expected 2..600 frames and a nonnegative device number')
    if args.yuv:
        args.yuv = args.yuv.resolve(strict=True)
        if not (64 <= args.width <= 1920 and args.width%64 == 0 and
                8 <= args.height <= 1088 and args.height%2 == 0):
            parser.error('expected width 64..1920 step 64 and height 8..1088 even')
        count = min(args.frames, args.yuv.stat().st_size//(args.width*args.height*3//2))
        if count < 2:
            parser.error('need at least two complete I420 frames')
    os.chdir(Path(__file__).resolve().parents[1])
    for key in list(os.environ):
        if key.startswith('SOLO_') or key in ('VK_INSTANCE_LAYERS','PYTHONOPTIMIZE'):
            del os.environ[key]
    out = Path('results')/datetime.now().strftime('linux-test-%Y%m%d-%H%M%S-%f')
    out.mkdir(parents=True)
    print(out, flush=True)
    data = dict(device=args.device, validation_requested=not args.skip_validation,
                status='running', edges=[], runs=[])
    try:
        env = data['environment'] = environment(out)
        run(out, 'bash', 'tools/build_solo.sh')
        if not all(env['decoders'].values()):
            raise RuntimeError('FFmpeg requires both libdav1d and libaom-av1')
        if not args.skip_validation and not env['validation']:
            raise RuntimeError('Install vulkaninfo and Vulkan validation layers or use --skip-validation')
        for flags, rate in [(f,0) for f in FLAGS]+[(491431,8000),(2588583,8000),(35094439,8000),(303529895,8000),(840400807,8000),(1914142631,8000),(4061626279,8000),(8356593575,8000)]:
            dest = out/f'edges-{flags}-{rate}'
            run(out, sys.executable, 'tools/check_solo_edges.py', '--devices', args.device,
                '--flags', flags, '--kbps', rate, '--out', dest,
                *(['--skip-validation'] if args.skip_validation else []))
            cases = json.loads((dest/'boundary.json').read_text())
            if len(cases) != 10:
                raise ValueError('incomplete boundary suite')
            data['edges'].append(dict(flags=flags, kbps=rate, passed=len(cases)))
            report(out, data)
        for w,h in [(1280,720),(1920,1080)]:
            src = out/f'pattern-{h}.yuv'
            run(out, sys.executable, 'tools/pattern.py', '--raw-yuv', src,
                '--width', w, '--height', h, '--frames', args.frames)
            benchmark(out,args,data,f'pattern-{h}',src,w,h,args.frames)
            src.unlink()
        if args.yuv:
            benchmark(out,args,data,'custom',args.yuv,args.width,args.height,count)
        data['status'] = 'PASS'
    except BaseException as exc:
        data.update(status='FAIL', error=str(exc))
        raise
    finally:
        for path in out.rglob('*'):
            if path.suffix in ('.yuv','.ivf','.route','.blocks','.heads'):
                path.unlink()
        report(out, data)
    print(out/'summary.md')


if __name__=='__main__':
    main()
