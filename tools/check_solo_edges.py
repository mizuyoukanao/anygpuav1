"""Adversarial boundaries for the standalone AV1 coding path. No external footage."""
import argparse,os,random,subprocess as sp,uuid,hashlib
from pathlib import Path
from solo_common import sha,save,solo_exe

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--devices',type=int,nargs='+',default=[0,1])
    parser.add_argument('--flags',type=int,default=0)
    parser.add_argument('--kbps',type=int,default=0,help='exercise adaptive rate control, including v2 quality mode')
    parser.add_argument('--skip-validation',action='store_true')
    parser.add_argument('--out')
    args=parser.parse_args()
    folder=Path(args.out) if args.out else Path('results')/('solo-boundary-'+uuid.uuid4().hex[:10])
    folder.mkdir(parents=True)
    env=dict(os.environ,SOLO_FLAGS=str(args.flags),SOLO_KBPS=str(args.kbps))
    if args.skip_validation:env.pop('VK_INSTANCE_LAYERS',None)
    else:env['VK_INSTANCE_LAYERS']='VK_LAYER_KHRONOS_validation' 
    print(folder,flush=True)
    proof=[]
    for k,h in enumerate([8,16,24,32,40,48,56,64,72,128]):
        w=64 if k==0 else 192
        n=7
        q=[20,21,60,61,120,121,130,220,255,90][k]
        y=w*h
        rng=random.Random(191+k)
        src=folder/'pattern.yuv'
        flat=bytes([128])*(y*3//2)
        noise=rng.randbytes(y*3//2)
        src.write_bytes(flat*2+bytes(y*3//2)+bytes([255])*(y*3//2)+noise*2+noise[::-1])
        dst=folder/'test.ivf'
        hashes=set()
        for device in args.devices:
            r=sp.run(list(map(str,[str(solo_exe().resolve()),src,dst,w,h,n,device,q,folder/'test',64,1,4,48])),
                    env=env,stdout=sp.PIPE,stderr=sp.STDOUT)
            if r.returncode or b'SYNC-HAZARD' in r.stdout or b'VUID-' in r.stdout or b'Validation Error' in r.stdout:raise RuntimeError(r.stdout[:500])
            hashes.add(sha(dst))
            if len(hashes)!=1:raise ValueError('different GPU bytes')
            recon=sha(folder/'test.blocks')
            for codec in ['libdav1d','libaom-av1']:
                decoded=sp.check_output(['ffmpeg','-v','error','-xerror','-c:v',codec,'-i',dst,'-fps_mode','passthrough','-pix_fmt','yuv420p','-f','rawvideo','-'])
                if len(decoded)!=len(flat)*n or hashlib.sha256(decoded).hexdigest()!=recon:
                    raise ValueError((w,h,q,device,codec,'pixels'))
            proof.append(dict(width=w,height=h,q=q,device=device,flags=args.flags,kbps=args.kbps,frames=n,recon=recon,ivf=sha(dst)))
            save(folder/'boundary.json',proof)
        for tmp in (src,dst,folder/'test.blocks',folder/'test.route',folder/'test.heads'):
            tmp.unlink(missing_ok=True)
        print(w,h,q,'ok',flush=True)
if __name__=='__main__':main()
