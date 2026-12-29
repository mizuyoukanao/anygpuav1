"""Shared Solo CLI, evidence and decoder checks. No project checkout required."""
from pathlib import Path
import hashlib, json, os, struct, subprocess as sp


def solo_exe():
    return Path('build') / ('solo.exe' if os.name == 'nt' else 'solo')


def input_clip(args):
    if args.yuv:
        path = Path(args.yuv)
        w = args.width or {720:1280,1080:1920}.get(args.height)
        if not w or not 64 <= w <= 1920 or w % 64 or not 8 <= args.height <= 1088 or args.height % 2:
            raise ValueError('I420 width must be 64..1920 step 64, height 8..1088 even')
        if path.stat().st_size < w * args.height * 3 // 2 * args.frames:
            raise ValueError('short I420 input')
        return path, w, sha(path)
    if args.width or not Path('build/real').is_dir():
        raise ValueError('supply --yuv FILE --width W --height H for standalone use')
    from live_input import source
    path, _, digest = source(args.clip,args.height)
    return path, (1280 if args.height==720 else 1920), digest


def quality_means(quality):
    if 'unavailable' in quality:
        return [quality['unavailable']]
    return [quality[m]['mean'] for m in ('vmaf','psnr_y','float_ssim')]


def save(path,data):
    path.write_text(json.dumps(data,ensure_ascii=False,indent=2),encoding='utf-8')

def sha(p):
    h=hashlib.sha256()
    with p.open('rb') as f:
        for chunk in iter(lambda:f.read(1024*1024),b''):h.update(chunk)
    return h.hexdigest()

def payload(ivf_path):
    path=Path(ivf_path)
    h=hashlib.sha256()
    packets=[]
    with path.open('rb') as f:
        header=f.read(32)
        if header[:4]!=b'DKIF' or header[8:12]!=b'AV01':raise ValueError('invalid IVF')
        while True:
            head=f.read(12)
            if not head:break
            size,pts=struct.unpack('<IQ',head)
            data=f.read(size)
            if len(data)!=size or not size:raise ValueError('short frame')
            h.update(data)
            packets.append([pts,size,hashlib.sha256(data).hexdigest()])
    if not packets:raise ValueError('empty IVF')
    return h.hexdigest(),packets

def evaluate(ivf,ref,folder,frames,w,h,depth=8):
    dst,src,folder,n=Path(ivf),Path(ref),Path(folder),frames
    fmt='yuv420p' if depth==8 else 'yuv420p10le'
    proof={}
    for decoder in ('libdav1d','libaom-av1'):
        cmd=['ffmpeg','-v','error','-xerror','-c:v',decoder,'-i',str(dst),'-map','0:v:0','-fps_mode','passthrough','-f','framehash','-hash','sha256','-']
        data=sp.check_output(cmd).decode()
        (folder/(dst.stem+'.'+decoder+'.txt')).write_text(data)
        frames=[s.split(',') for s in data.splitlines() if s and s[0]!='#']
        if len(frames)!=n or [int(f[2]) for f in frames]!=list(range(n)) or any(int(f[4])!=w*h*3//2*(1 if depth==8 else 2) for f in frames):
            raise RuntimeError(f'{decoder} count/PTS/size')
        proof[decoder]=hashlib.sha256(''.join(f[-1].strip() for f in frames).encode()).hexdigest()
    if len(set(proof.values()))!=1:raise RuntimeError('decoder pixels differ')
    meta=json.loads(sp.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_entries','stream=width,height,pix_fmt,r_frame_rate,color_range,color_space','-of','json',str(dst)]))['streams'][0]
    if (meta['width'],meta['height'],meta['pix_fmt'],meta['r_frame_rate'])!=(w,h,fmt,'60/1'):raise RuntimeError(meta)
    filters=sp.check_output(['ffmpeg','-hide_banner','-filters'],stderr=sp.STDOUT).splitlines()
    if not any(line.split()[1:2]==[b'libvmaf'] for line in filters):
        return dict(pixels=proof,frames=n,stream=meta,unavailable='FFmpeg libvmaf unavailable')
    path=dst.stem+'.vmaf.json'
    raw=[] if src.suffix.lower()=='.y4m' else [
        '-f','rawvideo','-pix_fmt',fmt,'-s',f'{w}x{h}','-framerate','60']
    # Raw YUV has no tags. Otherwise FFmpeg can silently route the reference
    # through RGB to match the BT.709 tag on the decoded AV1 stream.
    tag='' if src.suffix.lower()=='.y4m' else 'setparams=range=limited:colorspace=bt709:color_primaries=bt709:color_trc=bt709,'
    filt='[0:v]'+tag+'setpts=PTS-STARTPTS[d];[1:v]'+tag+'setpts=PTS-STARTPTS[r];[d][r]libvmaf=shortest=1:model=version=vmaf_v0.6.1:feature=name=psnr|name=float_ssim:log_fmt=json:log_path='+path+':n_threads=8'
    sp.run(['ffmpeg','-v','error','-xerror','-c:v','libdav1d','-i',dst.resolve(),*raw,'-i',src.resolve(),'-lavfi',filt,'-frames:v',str(n),'-f','null','-'],check=True,cwd=folder)
    v=json.loads((folder/path).read_text())
    if len(v['frames'])!=n:raise RuntimeError('vmaf frame count')
    return dict(pixels=proof,frames=n,stream=meta,model='vmaf_v0.6.1',version=v.get('version'),
        worst=min(v['frames'],key=lambda f:f['metrics']['vmaf'])['frameNum'],
        **{k:v['pooled_metrics'][k] for k in ('vmaf','psnr_y','float_ssim')})



def arf_ops(n, gop, arf):
    """Decode-order (frame, kind) list: kind 0 shown, 1 hidden alt-ref, 2 show_existing."""
    if not arf:
        return [(i, 0) for i in range(n)]
    ops = []
    for base in range(0, n, gop):
        ln = min(gop, n - base)
        last = 0
        ops.append((base, 0))
        for t in range(16, ln, 16):
            ops.append((base + t, 1))
            ops.extend((base + f, 0) for f in range(last + 1, t))
            ops.append((base + t, 2))
            last = t
        ops.extend((base + f, 0) for f in range(last + 1, ln))
    return ops

def tile_grid(w, h, flags):
    """Mirror of tileGrid() in tools/solo.cpp: (columns, rows) of AV1 tiles."""
    cols, rows = w // 64, (h + 63) // 64
    override = os.environ.get("SOLO_TILES")
    if override:
        c, r = (int(v) for v in override.split(","))
        if 1 <= c <= cols and 1 <= r <= rows and c * r <= 64:
            return c, r
    if not flags & 1024:
        return cols, rows  # v1: one tile per superblock
    if not flags & (1 << 28):
        return min(cols, 8), min(rows, 8)
    best = None
    for c in range(1, min(cols, 8) + 1):
        for r in range(1, min(64 // c, rows) + 1):
            tw, th = -(-cols // c), -(-rows // r)
            diag = (8 if h % 16 else 4) * tw + 4 * th - 1
            if diag > 48 or c * r * 4 * th > 768:
                continue
            key = (64 - c * r, tw * th, diag, tw * th - (cols // c) * (rows // r), abs(c - r))
            if best is None or key < best[0]:
                best = (key, c, r)
    return best[1], best[2]
