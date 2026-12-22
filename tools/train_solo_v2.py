"""Offline teacher capture and clip-disjoint integer Jev training."""
import hashlib, json, os, subprocess as sp, sys, tempfile
from pathlib import Path
import numpy as np
import pattern
from solo_common import solo_exe

OUT=Path('results/solo-phase6a')
MODEL=Path('models/solo-v2-jev.json')
SYN=['generate','motion','pan','layers']
SCENES=SYN+['ui_text','grain_grad','zoom_rot','flash_fade']
REAL=['captureA','captureB']
HEADS=['refine_me','merge32','split8']
FEATURES=[
    'sad_q log_sad log_zero qp coarse_spread seed_l1 temporal zero_q',
    'sum_q joint_q spread qp log_var excess_q log_sum log_joint',
    'sad_q quad_q log_sad qp log_var distance quad_ratio log_zero']
QS=[110,145,180,215]

def generate(name,folder):
    real=name in REAL
    w,h,n=(1920,1080,24) if real else (640,352,60)
    raw=folder/'teacher.yuv'
    size=w*h*3//2
    with raw.open('wb') as f:
        if real:
            with Path('build/real',name+'.yuv').open('rb') as src:
                src.seek(480*size)
                f.write(src.read(n*size))
        elif name in SYN[:2]:
            y4m=folder/'pattern.y4m'
            getattr(pattern,name)(y4m,w,h,n,8)
            with y4m.open('rb') as src:
                src.readline()
                for i in range(n):
                    assert src.readline().startswith(b'FRAME')
                    f.write(src.read(size))
        else:
            rng=np.random.default_rng(56)
            y,x=np.indices((h,w))
            bg=113+29*np.cos(x/7)+43*np.sin(y/49+x/31)+rng.normal(0,3,(h,w))
            for i in range(n):
                plane=np.roll(bg,(i//3,i*3),axis=(0,1))
                if name=='layers':
                    plane=np.where((x+5*i)%170<68,190+25*np.sin((x+5*i+y)/4),plane)
                    plane+=rng.normal(0,1+i%4,(h,w))
                if name=='ui_text':
                    panel=(y<124)&(x>48)&(x<w-48)
                    glyph=((x%13<2)|(y%17<2)|((x+y)%19<2))&(y%25<18)
                    plane=np.where(panel,np.where(glyph,226,32),plane)
                elif name=='grain_grad':
                    plane=32+155*x/w+20*np.sin(y/64)+rng.normal(size=x.shape)*np.where(y<h//2,0.6,6+30*x/w)
                elif name=='zoom_rot':
                    scale=1+.21*np.sin(i/6)
                    u=((x-w/2)*scale+(y-h/2)*np.sin(i/9)*.4+w/2).astype(int)
                    v=((y-h/2)*scale-(x-w/2)*np.sin(i/9)*.4+h/2).astype(int)
                    plane=bg[v%h,u%w]
                elif name=='flash_fade':
                    plane=plane*(.65+.35*np.cos(i/7))+85*(i%9==2)
                    plane=np.where((x+17*i)%530<111,188,plane)
                elif name!='pan' and name!='layers':
                    raise ValueError(name)
                if i>=34:plane=255-plane
                plane[(y%59==0)|((x+2*i)%83==0)]=23
                plane[(y>250)&(y<279)&((x%21<2)|(y%13==0))]=230
                plane[41:175,i*7:i*7+111]=140
                f.write(plane.clip(16,235).astype('u1').tobytes()+bytes([128])*(size//3))
    return raw,w,h,n

def collect(scenes=None):
    OUT.mkdir(exist_ok=True)
    step=np.fromfile('build/av1_tables_v2.bin','<u4')[768:1024]
    with tempfile.TemporaryDirectory(dir='build') as tmp:
        folder=Path(tmp)
        for name in (scenes or SYN+REAL):
            raw,w,h,n=generate(name,folder)
            data=[]
            for q in QS:
                cmd=[solo_exe().resolve(),raw,folder/'out.ivf',w,h,n,0,q,folder/'dump',64,1,120,56]
                p=sp.run(list(map(str,cmd)),env=dict(os.environ,SOLO_FLAGS=str(491431+2**22),
                    SOLO_KBPS='0',VK_INSTANCE_LAYERS='VK_LAYER_KHRONOS_validation'),stdout=sp.PIPE,stderr=sp.STDOUT)
                if p.returncode or b'VUID-' in p.stdout or b'Validation Error' in p.stdout:raise RuntimeError(p.stdout[:1500])
                a=np.fromfile(folder/'dump.route','<i4').reshape(n-1,h//16,w//16,40)
                assert (a[...,9]>0).all() and (a[...,3]==q).all()
                # J in SSE units. Use Q8 fixed-point lambda = 0.5*(AC/8)^2.
                rd=a[...,31:34].astype('i8')*256+2*int(step[q])**2*a[...,36:39]
                group=rd[...,0].reshape(n-1,h//32*2+(h//16)%2,w//16)
                group=group[:,:h//32*2].reshape(n-1,h//32,2,w//32,2).sum((2,4))
                gain=np.zeros(a.shape[:-1]+(3,),dtype='i8')
                gain[...,0]=a[...,30]
                gain[:,:h//32*2:2,::2,1]=group-rd[:,:h//32*2:2,::2,1]
                gain[...,2]=rd[...,0]-rd[...,2]
                print(name,q,[(int((a[...,10*k+9]>0).sum()),int(((a[...,10*k+9]>0)&(gain[...,k]>0)&((k!=2)|(a[...,34]>0))).sum())) for k in range(3)],flush=True)
                data.append((a,gain))
            np.savez_compressed(OUT/(name+'-teacher.npz'),records=np.stack([d[0] for d in data]),
                gains=np.stack([d[1] for d in data]),q=QS,clip=name,start=480 if name in REAL else 0,
                sha256=hashlib.sha256(raw.read_bytes()).hexdigest())

def infer(x,m):
    z=(x.astype('i8')@np.asarray(m['w']).T+m['b'])>>m['shift']
    return (np.maximum(z,0)@m['out']+m['bias'])-m['threshold']


def dataset(name):
    with np.load(OUT/(name+'-teacher.npz')) as d:
        assert str(d['clip'])==name
        a=d['records'].reshape(-1,40)
        g=d['gains'].reshape(-1,3)
        heads=[]
        for k in range(3):
            keep=a[:,10*k+9]!=0
            y=g[:,k]>0
            if k==2:y&=a[:,34]>0
            heads.append((a[keep,10*k:10*k+8].astype('u1'),y[keep],g[keep,k]))
        return heads

def fit(x,y,k):
    import torch
    torch.manual_seed(7103+k)
    x=torch.tensor(x,dtype=torch.float32)/128
    y=torch.tensor(y,dtype=torch.float32)
    net=torch.nn.Sequential(torch.nn.Linear(8,12),torch.nn.ReLU(),torch.nn.Linear(12,1))
    opt=torch.optim.Adam(net.parameters(),lr=.013)
    for i in range(1500):
        ids=torch.randint(len(x),(2048,))
        loss=torch.nn.functional.binary_cross_entropy_with_logits(net(x[ids]).flatten(),y[ids])
        opt.zero_grad()
        loss.backward()
        opt.step()
    def quant(t,s):return np.rint(t.detach().numpy()*s).astype(int).tolist()
    return dict(w=quant(net[0].weight,256),b=quant(net[0].bias,32768),shift=8,
        out=quant(net[2].weight[0],128),bias=quant(net[2].bias[0],16384),
        threshold=round([-1.45,0.0,-1.1][k]*16384))

def metrics(data,m):
    x,y,g=data
    pred=infer(x,m)>=0
    tp=int((pred&y).sum())
    return dict(n=len(y),positive=int(y.sum()),tp=tp,selected=int(pred.sum()),
        accuracy=float((y==pred).mean()),precision=tp/max(1,int(pred.sum())),
        recall=tp/max(1,int(y.sum())),gain_recall=float(g[pred&y].sum()/max(1,g[y].sum())))

def train():
    import torch
    torch.set_num_threads(1)
    ds={name:dataset(name) for name in SYN+REAL}
    model=dict(version=1,heads=HEADS,features=[f.split() for f in FEATURES],trained_on=SYN,q=QS,
        scale=16384,protocol='synthetic only; real frames 480..503 for evaluation and separate LOCO fits',
        targets=['ME cost gain > 0','sum J16 > J32','splitRefine accepted and J16 > sum J8'],
        teacher_sha256={name:hashlib.sha256((OUT/(name+'-teacher.npz')).read_bytes()).hexdigest() for name in ds},
        validation={},networks=[])
    for extra in [None,*REAL]:
        group=SYN+([extra] if extra else [])
        scores=model['validation'][extra or 'synthetic']={}
        for k,head in enumerate(HEADS):
            data=tuple(np.concatenate([ds[name][k][j] for name in group]) for j in range(3))
            m=fit(*data[:2],k)
            if not extra:model['networks'].append(m)
            scores[head]={'train':metrics(data,m)}
            for name in REAL:
                if name!=extra:scores[head][name]=metrics(ds[name][k],m)
            print(extra,head,scores[head],flush=True)
    model['sha256']=hashlib.sha256(json.dumps(model,sort_keys=True,separators=(',',':')).encode()).hexdigest()
    MODEL.write_text(json.dumps(model,indent=2)+'\n')

if __name__=='__main__':
    if '--v2' in sys.argv:
        OUT=Path('results/solo-phase7b')
        if '--collect' in sys.argv:collect(SCENES)
        if '--only-collect' in sys.argv:sys.exit(0)
        import train_jev7b
        train_jev7b.run(sys.modules[__name__])
        sys.exit(0)
    if '--collect' in sys.argv:collect()
    train()
