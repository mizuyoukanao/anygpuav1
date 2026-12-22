"""Measure scheduled raw I420 delivery -> complete IVF packet via local OS pipes."""
from solo_memory import monitor
import threading,hashlib,mmap
from contextlib import nullcontext
import argparse,csv,time,struct,subprocess as sp,uuid,os,statistics as st
from pathlib import Path
from solo_common import solo_exe,input_clip,quality_means,sha,payload,save,evaluate
from check_solo import percentile

def main():
    p=argparse.ArgumentParser()
    p.add_argument('--clip',choices=['captureA','captureB'],default='captureB')
    p.add_argument('--height',type=int,default=720)
    p.add_argument('--device',type=int,required=True)
    p.add_argument('--frames',type=int,default=600)
    p.add_argument('--q',type=int,default=130)
    p.add_argument('--zone',type=int,default=48)
    p.add_argument('--kbps',type=int,default=0)
    p.add_argument('--flags',type=int,default=0)
    p.add_argument('--mapped',action='store_true',
                   help='send each frame directly from a read-only file mapping without a Python copy')
    p.add_argument('--latency-only',action='store_true',help='stop after packet and timing checks, skip offline quality analysis')
    p.add_argument('--spin-us',type=int,default=0,
                   help='busy-wait the last N microseconds before scheduled input (producer CPU cost)')
    p.add_argument('--warmup',type=int,default=0,
                   help='SOLO_WARMUP: dummy frames encoded before the IVF header (bit-exact output)')
    p.add_argument('--width',type=int)
    p.add_argument('--yuv')
    p.add_argument('--out')
    cfg=p.parse_args()
    if cfg.yuv:cfg.clip=None
    if not 0<=cfg.spin_us<=16000:raise ValueError('spin-us must be in 0..16000')
    n=cfg.frames
    if not 1<=n<=36000:raise ValueError('frame count')
    h=cfg.height
    src,w,digest=input_clip(cfg)
    folder=Path(cfg.out) if cfg.out else Path('results')/('solo-live-'+uuid.uuid4().hex[:10])
    folder.mkdir(parents=True)
    print(folder,vars(cfg),flush=True)
    dst=folder/'gpu.ivf'
    cmd=[str(solo_exe().resolve()),'-','-',w,h,n,cfg.device,cfg.q,folder/'run',64,0,120,cfg.zone]
    env=os.environ.copy()
    for k in ('SOLO_LANES','SOLO_PROFILE','SOLO_UNCACHED','VK_INSTANCE_LAYERS','SOLO_WARMUP'):env.pop(k,None)
    env.update(SOLO_FLAGS=str(cfg.flags),SOLO_KBPS=str(cfg.kbps))
    if not 0<=cfg.warmup<=1000:raise ValueError('warmup must be in 0..1000')
    if cfg.warmup:env['SOLO_WARMUP']=str(cfg.warmup)
    rows=[]
    stop=threading.Event()
    mem=[]
    files={f:sha(Path(f)) for f in ('tools/solo.cpp','src/solo.comp','src/solo_fraction.glsl','src/solo_regular.glsl',solo_exe().as_posix(),'build/solo.spv','build/av1_tables.bin','models/solo-route-v1.json')}
    if cfg.flags&1024:
        for path in [*Path('src').glob('solo_v2*'),Path('tools/solo_v2_tables.py'),
                     Path('src/solo_dot.glsl'),Path('src/solo_accel.h'),Path('build/solo_v2.spv'),Path('build/solo_v2_dp4a.spv'),Path('build/av1_tables_v2.bin'),*Path('models').glob('solo-v2-jev*.json')]:
            files[path.as_posix()]=sha(path)
    clock=time.perf_counter
    t0=clock()
    with src.open('rb') as f, (mmap.mmap(f.fileno(),0,access=mmap.ACCESS_READ) if cfg.mapped else nullcontext()) as mapping, \
         dst.open('wb') as out,(folder/'pipe.log').open('wb') as log,sp.Popen(
            list(map(str,cmd)),env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=log) as worker:
        try:
            thread=threading.Thread(target=monitor,args=(worker.pid,stop,mem),daemon=True)
            thread.start()
            header=worker.stdout.read(32)
            ready=clock()
            if len(header)!=32 or header[:4]!=b'DKIF':raise ValueError('IVF header')
            out.write(header)
            first=clock()
            for i in range(n):
                if not cfg.yuv and i and i%600==0:
                    f.seek(0)
                    if i%3600==0:print('sent',i,'elapsed',round(clock()-first,2),flush=True)
                frame_bytes=w*h*3//2
                if mapping is None:
                    raw=f.read(frame_bytes)
                    if len(raw)!=frame_bytes:raise ValueError('input')
                else:
                    offset=(i if cfg.yuv else i%600)*frame_bytes
                scheduled=first+i/60
                delay=scheduled-clock()
                # The deadline and the timestamp origin stay fixed. A short
                # optional spin reduces coarse timer wake-up jitter on Windows.
                spin=cfg.spin_us/1e6
                if delay>spin:time.sleep(delay-spin)
                if spin:
                    while clock()<scheduled:pass
                send=clock()
                if mapping is None:
                    worker.stdin.write(raw)
                else:
                    # Only the current frame is exposed. Page faults and pipe
                    # transfer both count toward the roundtrip deadline.
                    with memoryview(mapping)[offset:offset+frame_bytes] as frame:
                        if worker.stdin.write(frame)!=frame_bytes:raise ValueError('short pipe write')
                worker.stdin.flush()
                fh=worker.stdout.read(12)
                size,pts=struct.unpack('<IQ',fh)
                if not 0<size<2097152 or pts!=i:raise ValueError('IVF packet')
                packet=worker.stdout.read(size)
                received=clock()
                if len(packet)!=size:raise ValueError('short packet')
                rows.append((i,size,(send-scheduled)*1000,(received-send)*1000,(received-scheduled)*1000))
                out.write(fh)
                out.write(packet)
            worker.stdin.close()
            if worker.stdout.read(1) or worker.wait(timeout=20):raise ValueError('extra output or failed')
        finally:
            stop.set()
            thread.join(timeout=2)
            if worker.poll() is None:worker.kill()
    with (folder/'latency.csv').open('w',newline='') as f:
        writer=csv.writer(f)
        writer.writerow(['frame','bytes','schedule_slip_ms','pipe_rtt_ms','scheduled_to_packet_ms'])
        writer.writerows(rows)
    info=dict(settings=vars(cfg),input_sha256=digest,init_ms=(ready-t0)*1000,
              files=files,elapsed=received-first,cycles=1 if cfg.yuv else (n+599)//600,memory_samples=len(mem),
              peak_bytes={k:max(m.get(k,0) for m in mem) for k in {k for m in mem for k in m}},
              mbps=sum(r[1] for r in rows)*8*60/n/1e6,ivf_sha256=sha(dst),payload=payload(dst)[0])
    for name,col in [('delivery',-1),('roundtrip',-2),('slip',-3)]:
        times=[r[col] for r in rows]
        info[name]=dict(p50_ms=st.median(times),p95_ms=percentile(times,.95),p99_ms=percentile(times,.99),max_ms=max(times),
                        over_one=sum(t>1000/60 for t in times),over_two=sum(t>2000/60 for t in times))
    print(folder,info['delivery'],info['roundtrip'],info['mbps'],flush=True)
    save(folder/'pipe.json',info)
    info['windows']=[dict(start=i,mbps=sum(r[1] for r in rows[i:i+60])*.00048/len(rows[i:i+60]),
        max_ms=max(r[-1] for r in rows[i:i+60]),end_ms=rows[min(n,i+60)-1][-1]) for i in range(0,n,60)]
    if cfg.latency_only:
        save(folder/'pipe.json',info)
        return
    if n>600:
        sample=folder/'first.ivf'
        sp.run(['ffmpeg','-v','error','-xerror','-i',dst,'-frames:v','600','-c:v','copy','-n',sample],check=True)
        proof={}
        for decoder in ('libdav1d','libaom-av1'):
            records=sp.check_output(['ffmpeg','-v','error','-xerror','-c:v',decoder,'-i',dst,'-fps_mode','passthrough',
                                     '-f','framehash','-hash','sha256','-']).decode()
            lines=[s.split(',') for s in records.splitlines() if s and s[0]!='#']
            if [int(r[2]) for r in lines]!=list(range(n)) or any(int(r[4])!=w*h*3//2 for r in lines):raise ValueError('count/sequence')
            proof[decoder]=hashlib.sha256(''.join(r[-1].strip() for r in lines).encode()).hexdigest()
            print(folder,decoder,len(lines),proof[decoder][:12],flush=True)
        if len(set(proof.values()))!=1:raise ValueError('different pixels')
        info['full_decode']=proof
    else:sample=dst
    info['quality']=evaluate(sample,src,folder,min(n,600),w,h)
    save(folder/'pipe.json',info)
    print(folder,'verified',*quality_means(info['quality']),flush=True)

if __name__=='__main__':main()
