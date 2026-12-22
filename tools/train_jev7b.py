"""Phase 7B synthetic teachers. No real input directory or capture labels."""
import hashlib, json, re, tempfile
from pathlib import Path
import numpy as np
import torch
from torch import nn

MODEL=Path('models/solo-v2-jev-v2.json')
TABLE=np.fromfile('build/av1_tables_v2.bin','<u4').astype('i8')
AC=TABLE[768:1024]

def axis(x,name):
    # Vectorize the fixed, generated SVT integer butterfly assignments over blocks.
    code=Path('build/av1_tables_v2.glsl').read_text().split('void '+name+'(',1)[1].split('\n}',1)[0]
    v=list(x.transpose(2,0,1))
    t=[None]*len(v)
    for dest,i,expr in re.findall(r'^\s*([vt])\[(\d+)\]\s*=\s*([^;]+);',code,re.M):
        if not re.fullmatch(r'[vtclamp0-9\[\] +*,()><-]+',expr):
            raise ValueError(expr)
        (v if dest=='v' else t)[int(i)]=eval(expr,{'__builtins__':{}},dict(t=t,v=v,clamp=np.clip))
    return np.stack(v,axis=2)

def txdata(y,n,rng):
    m=2048
    f=rng.integers(1,len(y),m)
    i=rng.integers(1,y.shape[1]-n,m)[:,None,None]+np.arange(n)[None,:,None]
    j=rng.integers(1,y.shape[2]-n,m)[:,None,None]+np.arange(n)
    a=y[f[:,None,None],i,j].astype('i8')
    t=y[f[:,None,None],i[:,:1]-1,j].astype('i8')
    l=y[f[:,None,None],i,j[:,:,:1]-1].astype('i8')
    mode=rng.integers(0,5,m)
    pred=np.where((mode==1)[:,None,None],t,np.where((mode==2)[:,None,None],l,
             ((t.sum(2,keepdims=True)+l.sum(1,keepdims=True)+n)//(2*n))))
    inter=mode>=3
    pred=np.where(inter[:,None,None],y[(f-1)[:,None,None],i,j],pred)
    q=rng.choice([110,145,180,215],m)
    e=((a-pred)**2).reshape(m,2,n//2,2,n//2).sum((2,4)).reshape(m,4)
    total=e.sum(1)
    x=np.c_[e*255//np.maximum(total[:,None],1),np.floor(np.log2(1+total))*10,q,
            np.full(m,n*8),np.where(inter,255,mode*32)].clip(0,255).astype('u1')
    step=np.broadcast_to(AC[q,None,None],a.shape).copy()
    step[:,0,0]=TABLE[q]
    start=1632 if n==8 else 1952
    rank=TABLE[start:start+n*n].reshape(n,n)
    costs=[]
    def apply(v,d,col):
        if col:v=v.transpose(0,2,1)
        if k==4:v=v*2 if n==8 else (v*11586+2048)>>12
        else:
            kind='adst' if k&(1 if col else 2) else 'dct'
            bits=12 if d=='i' or (n==16 and not col) else 13
            v=axis(v,f'{d}{kind}{n}_{bits}')
        if col:v=v.transpose(0,2,1)
        return v
    for k in range(5):
        z=apply((a-pred)*4,'f',True)
        z=apply((z+n//8)//(n//4),'f',False)
        lev=np.where(abs(z)*64<step*np.where(rank==0,48,56),0,np.sign(z)*((abs(z)+step//2)//step))
        r=apply((lev*step).clip(-32768,32767),'i',False)
        recon=(pred+((apply((r+n//8)//(n//4),'i',True)+8)>>4)).clip(0,255)
        bits=np.where(lev!=0,3+2*np.floor(np.log2(np.maximum(1,abs(lev)))),0).sum((1,2))
        bits+=((rank+1)*(lev!=0)).max((1,2))/4+(k!=0)*2
        cost=((a-recon)**2).sum((1,2))+AC[q]**2*bits/128
        if k==4:cost[inter]=np.inf
        costs.append(cost)
    c=np.stack(costs,1)
    return x,c.argmin(1),((c[:,0]-c.min(1))/(1+c[:,0]))

def aqdata(y,rng):
    # 64 stratified samples, identical integer scales to activity().
    n,h,w=y.shape
    v=y.astype('i4')
    def sb(a):
        return a[:,:h//64*64,:].reshape(n,h//64,64,w//64,64).transpose(0,1,3,2,4).reshape(-1,64,64)
    a=sb(v)
    def sample(u,dy=0,dx=0):return u[:,4+dy::8,4+dx::8]
    z=sample(a)
    prev=sample(sb(np.roll(v,1,0)))
    sad=np.abs(z-prev)
    left,right,up,down=sample(a,0,-1),sample(a,0,1),sample(a,-1),sample(a,1)
    edge=abs(left-right)+abs(up-down)
    hf=abs(4*z-left-right-up-down)
    def avg(u):return u.sum((1,2))//64
    variance=(64*(z*z).sum((1,2))-z.sum((1,2))**2)//4096
    q=rng.choice([110,145,180,215],len(z))
    x=np.c_[avg(z),np.floor(np.log2(1+variance))*16,avg(edge)*4,avg(hf)*3,
            avg(sad)*4,(sad<=2).sum((1,2))*3,np.ptp(sad,axis=(1,2)),AC[q]//2].clip(0,255)
    # Dense normalized curvature masks noise. Gradients and directional
    # edges get extra weight. This is a perceptual proxy, not a VMAF label.
    p=a[:,1:-1,1:-1]
    dx=abs(a[:,1:-1,2:]-a[:,1:-1,:-2])
    dy=abs(a[:,2:,1:-1]-a[:,:-2,1:-1])
    lap=abs(4*p-a[:,1:-1,2:]-a[:,1:-1,:-2]-a[:,2:,1:-1]-a[:,:-2,1:-1])
    noise=np.minimum(lap,45).mean((1,2))
    structure=np.minimum(dx+dy,60).mean((1,2))
    target=((noise-.85*structure-5)/9+np.minimum(avg(sad),48)/64-.35).clip(-2,2)
    return x.astype('u1'),target,np.ones(len(x))

def extras(t):
    rng=np.random.default_rng(774)
    with tempfile.TemporaryDirectory(dir='build') as tmp:
        for name in t.SCENES:
            raw,w,h,n=t.generate(name,Path(tmp))
            y=np.fromfile(raw,'u1').reshape(n,-1)[:,:w*h].reshape(n,h,w)
            tx=join([txdata(y,k,rng) for k in [8,16]])
            aq=aqdata(y,rng)
            np.savez(t.OUT/(name+'-extra.npz'),*aq,*tx)
            print(name,np.bincount(tx[1]),flush=True)

def join(rows):return tuple(np.concatenate(c) for c in zip(*rows))

def fit(data,k):
    torch.manual_seed(780+k)
    x,y,g=data
    x=torch.tensor(x,dtype=torch.float32)/128
    y=torch.tensor(y,dtype=torch.long if k==4 else torch.float32)
    if k<3:
        # ME proxy units, then two Q8 rate-distortion objectives.
        weight=1+1.5*np.minimum(abs(g)/[512,16000000,8000000][k],6)
        if k!=1:weight*=np.where(y.numpy()>0,3.5,1)
    else:weight=1+np.minimum(10*g,5) if k==4 else g
    weight=torch.tensor(weight,dtype=torch.float32)
    net=nn.Sequential(nn.Linear(8,12),nn.ReLU(),nn.Linear(12,5 if k==4 else 1))
    opt=torch.optim.Adam(net.parameters(),lr=.009)
    for i in range(1800):
        ids=torch.randint(len(x),(1024,))
        z=net(x[ids])
        fn=[nn.functional.binary_cross_entropy_with_logits]*3+[nn.functional.smooth_l1_loss,nn.functional.cross_entropy]
        loss=fn[k](z if k==4 else z.flatten(),y[ids],reduction='none')
        opt.zero_grad()
        (loss*weight[ids]).mean().backward()
        opt.step()
    def quant(t,s):return np.rint(t.detach().numpy()*s).astype(int).tolist()
    def output(i):
        return dict(w=quant(net[0].weight,256),b=quant(net[0].bias,32768),shift=8,
             out=quant(net[2].weight[i],128),bias=quant(net[2].bias[i],16384),
             threshold=round([-.5,0,-1.6,0,0][k]*16384))
    return [output(i) for i in range(len(net[2].bias))]

def run(t):
    torch.set_num_threads(1)
    if '--extras' in t.sys.argv or '--collect' in t.sys.argv:extras(t)
    if '--extras' in t.sys.argv:return
    ds={}
    for name in t.SCENES:
        with np.load(t.OUT/(name+'-extra.npz')) as f:
            ds[name]=t.dataset(name)+[tuple(f['arr_'+str(i+j)] for j in range(3)) for i in (0,3)]
    heads=t.HEADS+['sb_aq','tx_type']
    model=dict(version=2,heads=heads,trained_on=t.SCENES,q=t.QS,scale=16384,
       features=[s.split() for s in t.FEATURES+['mean_luma log_variance gradient hf_noise mean_sad zero_ratio sad_spread qstep',
          'tl tr bl br log_energy qp size mode']],networks=[],validation={},
       teacher_sha256={p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in t.OUT.glob('*.npz') if p.stem.split('-')[0] in t.SCENES})
    for k,head in enumerate(heads):
        scores=model['validation'][head]={}
        for fold in (0,1,None):
            names=[n for i,n in enumerate(t.SCENES) if fold is None or i%2!=fold]
            nets=fit(join([ds[n][k] for n in names]),k)
            if fold is None:model['networks']+=nets;continue
            for n in t.SCENES:
                if n in names:continue
                x,y,g=ds[n][k]
                if k<3:scores[n]=t.metrics((x,y,g),nets[0])
                elif k==3:scores[n]=dict(mae=float(abs(t.infer(x,nets[0])/16384-y).mean()))
                else:
                    z=np.stack([t.infer(x,m) for m in nets],1)
                    z[x[:,7]==255,4]=-2**31
                    scores[n]=dict(accuracy=float((z.argmax(1)==y).mean()),dct=float((y==0).mean()))
        print(head,scores,flush=True)
    model['sha256']=hashlib.sha256(json.dumps(model,sort_keys=True,separators=(',',':')).encode()).hexdigest()
    MODEL.write_text(json.dumps(model,indent=2)+'\n')
