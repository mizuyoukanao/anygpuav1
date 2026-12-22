"""Train the Solo search router only on synthetic translated, occluded and noisy patches."""
from pathlib import Path
import json,hashlib
import torch
import torch.nn.functional as F

torch.set_num_threads(4)
def sample(seed,n):
    torch.manual_seed(seed)
    # One 64x64 block sampled at 8x8 centres in a 96x96 reference.
    raw=torch.rand(n,1,96,96)*255
    smooth=F.avg_pool2d(raw,7,1,3)
    detail=torch.rand(n,1,1,1)**2
    frame=torch.round(smooth*(1-detail)+raw*detail)[:,0].int()
    def shift(dx,dy):
        x=torch.arange(8)*8+19
        return frame[torch.arange(n)[:,None,None],x[None,:,None]+dy[:,None,None],x[None,None,:]+dx[:,None,None]]
    v=torch.randint(-7,8,(n,2))*2
    v[:n//4]=0
    src=shift(*v.T).float()+torch.randn(n,8,8)*torch.rand(n,1,1)**2*12
    src[::6,:,:4]=torch.rand_like(src[::6,:,:4])*255
    src=src.round().clamp(0,255).int()
    def sad(x,y):return (src-shift(x,y)).abs().sum((1,2))+24*((x!=0)|(y!=0))
    zeros=torch.zeros(n,dtype=torch.long)
    cost=torch.stack([sad(zeros+x,zeros+y) for y in range(-12,13,4) for x in range(-12,13,4)],1)
    best,k=cost.min(1)
    dx=k%7*4-12
    dy=k//7*4-12
    second=cost.topk(2,largest=False).values[:,1]
    x=torch.stack((best.clamp(max=4096),(second-best).clamp(max=2048),cost[:,24].clamp(max=4096),
                   (k==24)*1024,((dx.abs()==12)|(dy.abs()==12))*1024),1)
    fine=torch.stack([sad(dx+i,dy+j) for j in (-2,0,2) for i in (-2,0,2)],1).min(1).values
    return x,best-fine
train=sample(8911,6144)
val=sample(391,1536)
test=sample(8721,1536)
x,delta=train
model=torch.nn.Linear(5,1)
opt=torch.optim.Adam(model.parameters(),lr=.06)
for i in range(500):
    loss=F.binary_cross_entropy_with_logits(model(x.float()/1024).flatten(),(delta>=32).float(),pos_weight=torch.tensor(2.0))
    opt.zero_grad()
    loss.backward()
    opt.step()
w=(model.weight.detach()[0]*256).round().long()
bias=round(model.bias.item()*256*1024)
def metric(data,threshold):
    x,d=data
    scores=(x@w+bias)
    active=(scores>=threshold)|(x[:,0]>2500)|(x[:,1]<12)
    return dict(expanded=int(active.sum()),count=len(x),retained_gain=float(d[active].sum()/d.sum()),
                missed_sad=int(d[~active].sum()),large_gain_recall=float(active[d>=128].float().mean()))
t=max(i for i in range(-5000000,1000000,25000) if metric(val,i)['retained_gain']>=.995)
out=dict(version=1,seeds=[8911,391,8721],features=['best','gap','zero','zero_best','edge'],weights=w.tolist(),
         bias=bias,threshold=t,validation=metric(val,t),test=metric(test,t),torch=str(torch.__version__))
out['sha256']=hashlib.sha256(json.dumps(out,sort_keys=True).encode()).hexdigest()
Path('models/solo-route-v1.json').write_text(json.dumps(out,indent=2)+'\n')
print(out)
