"""Offline integer Jev oracle for the standalone tests."""
import json
import numpy as np
from train_solo_v2 import MODEL, infer

def check_trace(path,w,h,n,gop,rows):
    v2=(int(rows[0]['flags'])>>25)&7
    model=json.loads((MODEL.with_name('solo-v2-jev-v2.json') if v2 else MODEL).read_text())
    count=w//16*(h//16)*(n-(n+gop-1)//gop)
    a=np.fromfile(path,'<i4').reshape(count,40)
    total=[]
    for k,m in enumerate(model['networks'][:3]):
        block=a[:,k*10:k*10+10]
        block=block[block[:,9]!=0]
        if k==0:assert len(block)==count
        assert np.all((block[:,:8]>=0)&(block[:,:8]<=255))
        pred=infer(block[:,:8],m)
        assert np.array_equal(pred,block[:,8]),(path,k,'margin')
        assert np.array_equal((pred>=0)+1,block[:,9])
        assert (pred>=0).sum()==sum(int(r[['me_votes','merge_votes','split_votes'][k]]) for r in rows)
        total.append(len(pred))
    if v2:
        sb=w//64*((h+63)//64)
        heads=path.with_suffix('.heads')
        a=np.fromfile(heads,'<i4').reshape(n,sb*234)
        aq=a[:,:sb*10].reshape(n,sb,10)
        tx=a[:,sb*10:].reshape(-1,14)
        tx=tx[tx[:,13]!=0]
        if v2&2:
            assert np.all((aq[:,:,9]>=1)&(aq[:,:,9]<=5))
            assert np.all((aq[:,:,9]-3).sum(1)==0)
            assert np.array_equal(infer(aq[:,:,:8],model['networks'][3]),aq[:,:,8])
        if len(tx):
            z=np.stack([infer(tx[:,:8],m) for m in model['networks'][4:]],1)
            assert np.array_equal(z,tx[:,8:13])
            z[tx[:,7]==255,4]=-2**31
            assert np.array_equal(z.argmax(1)+1,tx[:,13])
        total.extend([int((aq[:,:,9]!=0).sum()),len(tx)])
        heads.unlink()
    return total

