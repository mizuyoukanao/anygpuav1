"""Verify the standalone GPU encoder. The timed process never loads a CPU codec."""
import argparse,csv,os,random,re,statistics as st,subprocess as sp,uuid,math,json
from pathlib import Path
from solo_common import solo_exe,input_clip,quality_means,save,sha,payload,evaluate,tile_grid,arf_ops

def percentile(rows,p):
    return sorted(rows)[math.ceil(len(rows)*p)-1]

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--clip',choices=['captureA','captureB'],default='captureB')
    parser.add_argument('--height',type=int,default=720)
    parser.add_argument('--frames',type=int,default=180)
    parser.add_argument('--devices',type=int,nargs='+',default=[0,1])
    parser.add_argument('--repeats',type=int,default=5)
    parser.add_argument('--q',type=int,default=130)
    parser.add_argument('--limit',type=int,default=64)
    parser.add_argument('--gop',type=int,default=120)
    parser.add_argument('--zone',type=int,default=48)
    parser.add_argument('--lanes',type=int,help='override range packing for all devices')
    parser.add_argument('--flags',type=int,default=0)
    parser.add_argument('--kbps',type=int,default=0)
    parser.add_argument('--width',type=int)
    parser.add_argument('--yuv')
    parser.add_argument('--out')
    parser.add_argument('--skip-validation',action='store_true')
    args=parser.parse_args()
    if args.yuv:args.clip=None
    n=args.frames
    if not 1<=n<=600 or args.repeats<1:raise ValueError('frames/repeats')
    h=args.height
    src,w,digest=input_clip(args)
    folder=Path(args.out) if args.out else Path('results')/('solo-'+uuid.uuid4().hex[:10])
    folder.mkdir(parents=True)
    print(folder,vars(args),flush=True)
    results=dict(settings=vars(args),input_sha256=digest,files={f:sha(Path(f)) for f in (
        'src/solo.comp','src/solo_fraction.glsl','src/solo_regular.glsl','models/solo-route-v1.json','tools/solo.cpp','tools/solo_tables.py','build/solo.spv','build/av1_tables.bin',solo_exe().as_posix())},
        trials=[],devices={},summary={})
    cols,rows=w//64,(h+63)//64
    tiles=cols*rows
    if args.flags&1024:
        tc,tr=tile_grid(w,h,args.flags)
        tiles=tc*tr
        for path in [*Path('src').glob('solo_v2*'),Path('tools/solo_v2_tables.py'),
                     Path('build/solo_v2.spv'),Path('build/av1_tables_v2.bin')]:
            results['files'][path.as_posix()]=sha(path)
    ivf=folder/'gpu.ivf'
    data=folder/'run.blocks'
    def run(device,phase,iteration=0):
        prefix=folder/'run'
        trace=phase=='check'
        env=os.environ.copy()
        env.pop('VK_INSTANCE_LAYERS',None)
        env.pop('SOLO_PROFILE',None)
        env.pop('SOLO_UNCACHED',None)
        env.pop('SOLO_LANES',None)
        env.update(SOLO_FLAGS=str(args.flags),SOLO_KBPS=str(args.kbps))
        if args.lanes:env['SOLO_LANES']=str(args.lanes)
        if trace and not args.skip_validation:env['VK_INSTANCE_LAYERS']='VK_LAYER_KHRONOS_validation'
        if phase=='profile':env['SOLO_PROFILE']='1'
        cmd=[str(solo_exe().resolve()),src,ivf,w,h,n,device,args.q,prefix,args.limit,int(trace),args.gop,args.zone]
        r=sp.run(list(map(str,cmd)),env=env,stdout=sp.PIPE,stderr=sp.STDOUT,encoding='utf8',errors='replace')
        if r.returncode!=0 or re.search(r'Validation Error|VUID-|SYNC-HAZARD',r.stdout):raise RuntimeError(r.stdout[:1400])
        values={k:float(v) for k,v in re.findall(r'(\w+)=([0-9.]+)(?:\s|$)',r.stdout)}
        results['devices'][device]=re.search('device=(.*)',r.stdout)[1]
        if trace:(folder/f'd{device}.validation.txt').write_text(r.stdout,encoding='utf8')
        digest,packets=payload(ivf)
        expected=[f for f,kind in arf_ops(n,args.gop,bool(args.flags>>35&1))]
        if [p[0] for p in packets]!=expected:raise ValueError('packet count/PTS')
        if results.setdefault('payload',digest)!=digest:raise ValueError('changed GPU payload')
        if results.setdefault('ivf_sha256',sha(ivf))!=sha(ivf):raise ValueError('changed IVF')
        size=sum(p[1] for p in packets)
        results['mbps']=size*8*60/n/1e6
        rows=list(csv.DictReader((folder/'run.csv').read_text().splitlines()))
        if [int(r['bytes']) for r in rows]!=[p[1] for p in packets]:raise ValueError('CSV lengths')
        times=[float(r['ms']) for r in rows]
        row=dict(phase=phase,device=device,iteration=iteration,first_ms=times[0],p50_ms=st.median(times),
                 p95_ms=percentile(times,.95),p99_ms=percentile(times,.99),max_ms=max(times),late=sum(t>1000/60 for t in times),
                 cpu_ms_frame=values['cpu_ms']/n,**values)
        row['counters']={k:sum(int(r[k]) for r in rows) for k in ('queued','executed','votes','skip16','skip32','skip64','cdf','fractional','coded32','splits','wide','split8_leaves')}
        if (args.flags>>19)&15:
            row['counters'].update({k:sum(int(r[k]) for r in rows) for k in (
                'refine_queued','refine_executed','guard_overrides','ai_votes','rule_heavy16','me_votes','merge_votes','split_votes')})
            if any(r['refine_queued']!=r['refine_executed'] for r in rows):raise ValueError('refine dispatch')
            if trace:
                from solo_trace import check_trace
                path=folder/'run.route'
                row['jev_checked']=check_trace(path,w,h,n,args.gop,rows)
                path.unlink()
        row['q_range']=[min(int(r['q']) for r in rows),max(int(r['q']) for r in rows)]
        if any(int(r['flags'])!=args.flags or int(r['kbps'])!=args.kbps or r['queued']!=r['executed'] for r in rows):raise ValueError('path mismatch')
        if args.flags&393216:
            for r in rows:
                if not (0<=int(r['splits'])<=int(r['queued'])<=(w//16*(h//16) if (args.flags>>19)&15 else w//32*((h+31)//32))
                        and int(r['split8_leaves'])==4*int(r['splits'])
                        and int(r['coded32'])<=int(r['wide'])<=w//32*(h//32)):
                    raise ValueError('partition counters')
        if args.flags&4 and row['counters']['cdf']!=(n-(n+args.gop-1)//args.gop)*tiles:raise ValueError('cdf tile count')
        if phase=='profile':
            row['gpu_ms']={k:st.mean(float(r[k]) for r in rows) for k in list(rows[0])[3:13]}
            if args.flags&2048 and args.flags&1024:
                row['filter_ms']={k:st.mean(float(r[k]) for r in rows) for k in ('dlf_v','dlf_h','cdef')}
            row['host_ms']={k:st.mean(float(r[k]) for r in rows) for k in list(rows[0])[13:16]}
        (folder/'run.csv').replace(folder/f'd{device}-{phase}-{iteration}.csv')
        if trace:
            if data.stat().st_size!=w*h*n*3//2:raise ValueError('short reconstruction')
            cmd=['ffmpeg','-v','error','-xerror','-c:v','libdav1d','-i',ivf,'-fps_mode','passthrough',
                 '-pix_fmt','yuv420p','-f','hash','-hash','sha256','-']
            decoded=sp.check_output(cmd).decode().strip().split('=')[-1]
            if decoded!=sha(data):raise ValueError('GPU reconstruction differs from dav1d')
            if args.flags&1024:
                cmd[cmd.index('libdav1d')]='libaom-av1'
                if sp.check_output(cmd).decode().strip().split('=')[-1]!=decoded:
                    raise ValueError('GPU reconstruction differs from libaom')
            row['recon_sha256']=decoded
            if args.flags&24 and not (args.flags&1024) and n>1:
                import numpy as np
                route=folder/'run.route'
                a=np.fromfile(route,dtype='<i4').reshape(-1,6).astype(np.int64)
                sad,gap,zero,k,value,vote=a.T
                cfg=json.loads(Path('models/solo-route-v1.json').read_text())
                features=np.stack([sad.clip(max=4096),gap.clip(max=2048),zero.clip(max=4096),
                               (k==24)*1024,((abs(k%7-3)==3)|(abs(k//7-3)==3))*1024],axis=1)
                cpu=features@cfg['weights']+cfg['bias']
                expected=(cpu>=cfg['threshold'])|(sad>2500)|(gap<12)
                if not np.array_equal(cpu,value) or not np.array_equal(expected,vote) or vote.sum()!=row['counters']['votes']:raise ValueError('router')
                if len(vote)!=(n-(n+args.gop-1)//args.gop)*(w//64)*((h+63)//64):raise ValueError('route count')
                row['model_checked']=len(vote)
                route.unlink()
        data.unlink(missing_ok=True)
        (folder/'run.heads').unlink(missing_ok=True)
        results['trials'].append(row)
        save(folder/'solo.json',results)
        print(phase,device,iteration,values['fps'],round(results['mbps'],3),digest[:12],flush=True)
    for device in args.devices:
        run(device,'check')
        run(device,'profile')
        run(device,'warmup')
    rng=random.Random(128)
    for iteration in range(1,args.repeats+1):
        for device in rng.sample(args.devices,len(args.devices)):run(device,'timed',iteration)
    for device in args.devices:
        rows=[r for r in results['trials'] if r['device']==device and r['phase']=='timed']
        results['summary'][device]={k:st.median(r[k] for r in rows) for k in (
            'init_ms','fps','total_fps','first_ms','p50_ms','p95_ms','p99_ms','late','cpu_ms_frame')}
        print(device,results['summary'][device],flush=True)
    quality=evaluate(ivf,src,folder,n,w,h)
    types=json.loads(sp.check_output(['ffprobe','-v','error','-show_entries','frame=key_frame,pict_type','-of','json',ivf]))['frames']
    if [r['pict_type'] for r in types]!=['P' if i%args.gop else 'I' for i in range(n)]:raise ValueError('GOP')
    results['keys']=[i for i,r in enumerate(types) if r['key_frame']]
    if results['keys']!=list(range(0,n,args.gop)):raise ValueError('key placement')
    results['quality']=quality
    save(folder/'solo.json',results)
    print(folder,'verified',results['keys'],*quality_means(quality),flush=True)
if __name__=='__main__':main()
