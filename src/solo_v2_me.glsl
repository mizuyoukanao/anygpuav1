// SAD sums are frame-local. RC history and collocated vectors remain in VRAM.
void beginFrame(){
    for(uint j=0;j<24;j++)if(j!=5 && j!=6 && j!=7)a[CTRL+j]=0;
    if(routed())for(uint j=SPLIT_INDIRECT;j<=WIDE_INDIRECT;j+=3){
        a[j]=0;a[j+1]=j==CHILD_INDIRECT?4:1;a[j+2]=1;
    }
    for(uint j=36;j<=49;j++)a[CTRL+j]=0;
    if(phase11()){a[HEAVY_INDIRECT]=0;a[HEAVY_INDIRECT+1]=1;a[HEAVY_INDIRECT+2]=1;}
    if(advanced())for(uint i=0;i<48;i++){
        a[INDIRECT+3*i]=0;a[INDIRECT+3*i+1]=1;a[INDIRECT+3*i+2]=1;
    }
    if(p.frame==0){
        uint q0=p.q;
        if(phase9() && p.kbps!=0){
            uint kpx=max(1u,(p.w*p.height)/1000u);
            uint bpk=p.kbps*1000u/kpx;
            q0=min(p.q,uint(clamp(212-int(clamp(bpk,800u,9000u))*13/1000,80,210)));
        }
        a[CTRL+5]=q0;a[CTRL+6]=0;a[CTRL+7]=0;
        if(phase11()){a[KEY_FLOOR]=0;a[CTRL+56]=0;}
    }
    a[CTRL+4]=p.kbps==0?p.q:a[CTRL+5];
}
// Only frame-local activity is read here. Distribute rounding error in SB
// order and reserve enough headroom to reach exactly zero on the last SB.
void centerAQ(){
    uint count=grid().x*grid().y;
    int mean=int(a[CTRL+22])/int(count),balance=0;
    int lo=-min(2,int(qp()-1)/4),hi=min(2,(255-int(qp()))/4);
    for(uint i=0;i<count;i++){
        int score=int(a[ACTIVITY+i])-mean;
        int left=int(count-i-1);
        int value=clamp((score+8192)>>14,max(lo,-balance-left*hi),min(hi,-balance-left*lo));
        a[ACTIVITY+i]=uint(value);
        balance+=value;
        if(p.trace!=0)h[2630000+i*10+9]=uint(3+value);
    }
}
void rateControl(){
    if(p.kbps==0)return;
    int q=int(a[CTRL+5]),budget=int((p.kbps*1000+240)/480);
    // Above 720p a byte-driven controller collapses dissolves: hold one quality
    // level across the GOP and steer it by the previous GOP's byte error.
    if(phase11() && p.height>720){
        // Experiment bit 4: cheaper keyframes.
        int keyOffset=(featureFlags&16)!=0?30:22;
        a[CTRL+4]=uint(clamp(q-(p.frame==0?18:inter()?0:keyOffset),32,240));
        return;
    }
    if(phase10() && !inter()){
        int key=q-(p.frame==0?18:p.height<=720?-8:22);
        if(phase11() && p.height<=720)key=p.frame==0?q-6:max(key,min(int(a[KEY_FLOOR]),q+56));
        a[CTRL+4]=uint(clamp(key,32,240));
        return;
    }
    if(!inter()){
        a[CTRL+4]=uint(clamp(qualityPlus()?(p.frame==0?int(a[CTRL+5])-14:q-18):clamp(q-14,int(p.q)-16,int(p.q)),32,240));
        return;
    }
    int sad=int(a[CTRL+21]/256)+1,avg=int(a[CTRL+7]);
    if(avg==0)avg=sad;
    int correction=clamp(24*(sad-avg)/max(sad,avg),-18,18);
    a[CTRL+7]=uint((avg*7+sad+4)/8);
    if(qualityMode()){
        uint pos=p.frame%p.gop;
        // Up to 720p the layers are flatter: small GPUs run those sizes in real
        // time, and there a large frame costs more latency than it gains.
        if(phase10())q+=p.height<=720?(pos%16==0?0:pos%4==0?-4:pos%2==0?1:2):pos%16==0?-14:pos%4==0?-8:pos%2==0?3:8;
        else
        q+=balanced()?(pos%16==0?-6:pos%4==0?-4:2):(pos%16==0?-12:pos%4==0?-8:3);
    }
    a[CTRL+4]=uint(clamp(q+correction+clamp(int(a[CTRL+6])/budget,-12,12),32,255));
}
void finishFrame(uint bytes){
    a[CTRL+15]=deadzone();
    for(uint j=0;j<8;j++)h[STAT+20+j]=a[CTRL+42+j];
    h[STAT]=qp();h[STAT+1]=0;
    for(uint j=0;j<12;j++)h[STAT+2+j]=a[CTRL+8+j];
    h[STAT+28]=a[CTRL+16];
    if(routed()){
        h[STAT+1]=a[SPLIT_INDIRECT];
        h[STAT+10]=a[CTRL+18];
        h[STAT+11]=a[CHILD_INDIRECT];
        h[STAT+12]=a[WIDE_INDIRECT];
        h[STAT+13]=a[CTRL+36];
        for(uint j=0;j<6;j++)h[STAT+14+j]=a[CTRL+36+j];
    }
    if(p.kbps==0)return;
    int budget=int((p.kbps*1000+240)/480),error=int(bytes)-budget;
    int debt=clamp(int(a[CTRL+6])+error,-30*budget,30*budget);
    a[CTRL+6]=uint(debt);
    if(phase11() && !inter() && p.height<=720){
        // Small GPUs run these sizes in real time, where a keyframe has to fit
        // in one frame interval. About 44 QP steps halve its size.
        int target=5*budget/2;
        a[KEY_FLOOR]=uint(max(0,int(qp())+127*(int(bytes)-target)/(int(bytes)+target)));
    }
    if(phase11() && p.height>720){
        // Update every 30 frames so long GOPs converge as fast as one-second ones.
        uint win=min(p.gop,30u);
        int acc=int(a[CTRL+56])+int(bytes);
        if(p.frame%win==win-1){
            int gb=budget*int(win);
            int nudge=clamp((acc-gb)*24/max(gb,1),-8,8);
            if((featureFlags2&4u)!=0)nudge=clamp(nudge+clamp(debt/(budget*15),-2,2),-8,8);
            a[CTRL+5]=uint(clamp(int(a[CTRL+5])+nudge,32,255));
            acc=0;
        }
        a[CTRL+56]=uint(acc);
    }else if(inter()){
        // Amortize the extra three frame budgets across the GOP.
        int target=budget-budget*3/int(max(p.gop,6u))-clamp(debt/26,-budget/3,budget/3);
        int change=clamp((int(bytes)-target)*13/max(target,1),-9,18);
        a[CTRL+5]=uint(clamp(int(a[CTRL+5])+change,40,255));
    }
}
uint sampleRef(uint pos){return (a[previous()+pos/4]>>((pos&3)*8))&255;}
uint sampleSrc(uint pos){return (SOURCE_WORD(SRC+pos/4)>>((pos&3)*8))&255;}
// Each invocation reduces 8x4 source and reference pixels. The half-size
// pictures hold four pixels per word, the quarter-size ones a single pixel.
void pyramid(uint id){
    uint size=p.w*p.height/16;
    if(id>=size/2)return;
    uint x=id%(p.w/8),y=id/(p.w/8);
    for(uint t=0;t<2;t++){
        uvec2 total=uvec2(0);
        for(uint j=0;j<2;j++){
            uint pos=(y*4+j*2)*(p.w/4)+2*x,word=0;
            [[unroll]] for(uint k=0;k<2;k++){
                uint u=t==0?SOURCE_WORD(SRC+pos+k):a[previous()+pos+k];
                uint v=t==0?SOURCE_WORD(SRC+pos+k+p.w/4):a[previous()+pos+k+p.w/4];
                uint z=(u&0xff00ff)+(v&0xff00ff)+((u>>8)&0xff00ff)+((v>>8)&0xff00ff);
                z=(z+0x20002)>>2;
                word|=((z&255)|((z>>8)&0xff00))<<(16*k);
                total[k]+=(z&255)+(z>>16);
            }
            a[HALF+t*size+(y*2+j)*(p.w/8)+x]=word;
        }
        a[QUARTER+t*size+2*id]=(total.x+2)/4;
        a[QUARTER+t*size+2*id+1]=(total.y+2)/4;
    }
}
shared uint bestCost;
shared int patchRef[stageID==6?1024:1],patchSrc[stageID==6?64:1];
uint reduceCost(uint lane,uint score){
    if(lane==0)bestCost=0xffffffffu;
    barrier();
    if(jevV2==0 || score<999999)atomicMin(bestCost,score*64+lane);
    barrier();
    uint k=bestCost&63;
    barrier();
    return k;
}
uint coarseCost(ivec2 v){
    uint sad=0;
    for(int j=0;j<8;j++)for(int i=0;i<8;i++)
        sad+=uint(abs(patchSrc[j*8+i]-patchRef[(j+12+v.y)*32+12+v.x+i]));
    return sad+uint(abs(v.x)+abs(v.y))*2;
}
// One sample per 8x8. Reuse the coarse-search scratch before loading
// its patch. All sums and sums of squares fit in signed 32 bits.
void activity(uint sb,uint lane){
    uint x=64*(sb%grid().x)+8*(lane&7)+4;
    uint y=min(p.height-1,64*(sb/grid().x)+8*(lane>>3)+4);
    int v=int(sampleSrc(y*p.w+x));
    if(perceptual()){
        uint pos=y*p.w+x;
        int dx=int(sampleSrc(pos-1))-int(sampleSrc(pos+1));
        int top=int(sampleSrc(pos-p.w)),bottom=int(sampleSrc(min(y+1,p.height-1)*p.w+x));
        int lap=4*v-int(sampleSrc(pos-1))-int(sampleSrc(pos+1))-top-bottom;
        int sad=inter()?abs(v-int(sampleRef(pos))):0;
        patchRef[64+lane]=abs(dx)+abs(top-bottom);
        patchRef[128+lane]=abs(lap);
        patchRef[192+lane]=sad;
    }
    patchSrc[lane]=v;
    barrier();
    if(lane<8){
        int sum=0,sq=0;
        [[unroll]] for(uint j=lane;j<64;j+=8){
            int value=patchSrc[j];
            sum+=value;sq+=value*value;
        }
        patchRef[lane]=sum;patchRef[8+lane]=sq;
    }
    barrier();
    if(lane==0){
        int sum=0,sq=0;
        [[unroll]] for(uint j=0;j<8;j++){sum+=patchRef[j];sq+=patchRef[8+j];}
        uint logVar=uint(findMSB(1+((64*sq-sum*sum)>>12)));
        if(perceptual()){
            int edge=0,hf=0,sad=0,zeros=0,low=255,high=0;
            for(uint j=0;j<64;j++){
                int d=patchRef[192+j];
                edge+=patchRef[64+j];hf+=patchRef[128+j];
                sad+=d;zeros+=int(d<=2);low=min(low,d);high=max(high,d);
            }
            ivec4 x=min(ivec4(255),ivec4(sum/64,logVar*16,(edge/64)*4,(hf/64)*3));
            ivec4 y=min(ivec4(255),ivec4((sad/64)*4,zeros*3,high-low,src[Ac_Qlookup+qp()]/2));
            int result=jevScore2(3,x,y);
            if(p.trace!=0){
                uint r=2630000+10*sb;
                for(uint i=0;i<4;i++){h[r+i]=uint(x[i]);h[r+4+i]=uint(y[i]);}
                h[r+8]=uint(result);
            }
            logVar=uint(clamp(result,-32768,32768));
        }
        a[ACTIVITY+sb]=logVar;
        atomicAdd(a[CTRL+22],logVar);
    }
    barrier();
}
int qOffset(uint sb){
    if(perceptual())return int(a[ACTIVITY+sb]);
    uint count=grid().x*grid().y;
    int mean=int((a[CTRL+22]+count/2)/count);
    return clamp((int(a[ACTIVITY+sb])-mean)/2,-min(2,int(qp()-1)/4),min(2,(255-int(qp()))/4));
}
void coarse(uint id,uint lane){
    ivec2 size=ivec2(p.w,p.height)/4;
    ivec2 b=ivec2(id%(p.w/32),id/(p.w/32))*8;
    for(int k=int(lane);k<1024;k+=64){
        ivec2 t=clamp(b+ivec2(k%32,k/32)-12,ivec2(0),size-1);
        patchRef[k]=int(a[QUARTER+p.w*p.height/16+t.y*size.x+t.x]);
    }
    ivec2 t=min(b+ivec2(lane%8,lane/8),size-1);
    patchSrc[lane]=int(a[QUARTER+t.y*size.x+t.x]);
    barrier();
    ivec2 temporal=clamp(unpackMV(a[MV+cell(uvec2(b/2))])/16,ivec2(-12),ivec2(12));
    ivec2 cand=lane<49?(ivec2(lane%7,lane/7)-3)*4:temporal;
    uint k=reduceCost(lane,coarseCost(cand));
    ivec2 seed=k<49?(ivec2(k%7,k/7)-3)*4:temporal;
    cand=clamp(seed+ivec2(lane%7,lane/7)-3,ivec2(-12),ivec2(12));
    k=reduceCost(lane,lane<49?coarseCost(cand):999999);
    if(lane==0)a[COARSE+id]=packMV(clamp(seed+ivec2(k%7,k/7)-3,ivec2(-12),ivec2(12))*16);
}
ivec2 coarseAt(ivec2 b){
    b=clamp(b,ivec2(0),ivec2(p.w/32,(p.height+31)/32)-1);
    return unpackMV(a[COARSE+b.y*(p.w/32)+b.x]);
}
shared ivec2 seeds[8];
shared uint scores[stageID==8?64:1];
uint mvPrice(ivec2 v){
    if(v==ivec2(0))return 0;
    uint bits=uint(4+findMSB(abs(v.x)+1)+findMSB(abs(v.y)+1));
    if(v==seeds[1] || v==seeds[6] || (phase9() && v==seeds[7]))bits=2;
    else if(v==seeds[2] || v==seeds[3])bits=3;
    if(phase10())return (bits+1)*max(32u,16*src[Ac_Qlookup+qp()]/(qp()<168u?28:20))/16;
    return (bits+1)*max(2u,src[Ac_Qlookup+qp()]/(qualityPlus()?(qp()<168u?28:20):qualityMode()?15:9));
}

// Build a halo once per workgroup. Cache horizontal pairs separated
// by two pixels so both halves of a uint can be interpolated together.
shared uint refPairs[stageID==8?32*24:1],srcPairs[stageID==8?128:1];
bool fits(ivec2 xy,int n,ivec2 v){
    ivec2 pos=4*xy+v;
    return all(greaterThanEqual(pos,ivec2(0))) && all(lessThanEqual(pos+4*n,ivec2(p.w,p.height)*4));
}
uint diffPair(uint u,uint v){
    uint d=(u|0x80008000u)-v;
    uint neg=((~d&0x80008000u)>>15)*65535u;
    return ((d^neg)+(neg&0x10001u))&0x7fff7fffu;
}
// Two full-pixel rows of the block, for eight lanes per candidate.
uint rowPair(uint offset,int n,int j){
    uint sad=0;
    if(2*j<n)[[unroll]] for(int i=0;i<16;i+=4)if(i<n){
        uint r=offset+j*64+i,s=j*8+i/2;
        sad+=diffPair(refPairs[r],srcPairs[s])+diffPair(refPairs[r+1],srcPairs[s+1])
            +diffPair(refPairs[r+32],srcPairs[64+s])+diffPair(refPairs[r+33],srcPairs[64+s+1]);
    }
    return (sad&65535)+(sad>>16);
}
uint dense(uint offset,int n,bool sub,ivec2 f,int part){
    uint sad=0;
    // Weights sum to 16: a masked pair times a weight stays below 2^28.
    uvec2 fr=uvec2(f)&3u;
    uint c0=(4-fr.x)*(4-fr.y),c1=fr.x*(4-fr.y),c2=(4-fr.x)*fr.y,c3=fr.x*fr.y;
    bool full=qualityPlus();
    // Integer candidates use four lanes, fractional candidates two.
    // Phase 8B evaluates all 256 pixels of the 16x16 block for both passes.
    [[unroll]] for(int row=0;row<4;row++){
    int j=part*2+row*(sub?4:8);
    if(j<n)
    [[unroll]] for(int i=0;i<16;i+=4)if(i<n){
        uint r=offset+j*32+i,s=j*4+i/2;
        if(sub){
            // Both parities of two rows share a 3x3 grid of packed pairs.
            uint p0=refPairs[r],p1=refPairs[r+1];
            uint q0=refPairs[r+32],q1=refPairs[r+33];
            sad+=diffPair(((c0*p0+c1*p1+c2*q0+c3*q1+0x80008u)>>4)&0xff00ff,srcPairs[s]);
            if(full){
                uint p2=refPairs[r+2],q2=refPairs[r+34];
                uint s0=refPairs[r+64],s1=refPairs[r+65],s2=refPairs[r+66];
                sad+=diffPair(((c0*p1+c1*p2+c2*q1+c3*q2+0x80008u)>>4)&0xff00ff,srcPairs[s+1]);
                sad+=diffPair(((c0*q0+c1*q1+c2*s0+c3*s1+0x80008u)>>4)&0xff00ff,srcPairs[64+s]);
                sad+=diffPair(((c0*q1+c1*q2+c2*s1+c3*s2+0x80008u)>>4)&0xff00ff,srcPairs[64+s+1]);
            }
        }else{
            sad+=diffPair(refPairs[r],srcPairs[s]);
            if(full){
                sad+=diffPair(refPairs[r+1],srcPairs[s+1]);
                sad+=diffPair(refPairs[r+32],srcPairs[64+s]);
                sad+=diffPair(refPairs[r+33],srcPairs[64+s+1]);
            }
            else sad+=diffPair(refPairs[r+1],srcPairs[s+1]);
        }
    }
    }
    return ((sad&65535)+(sad>>16))*(full?1:(sub?4:2));
}
// Cover +/- half a pixel with a dense grid and keep axial 3/4
// offsets plus exact zero, parent and temporal vectors in the same wave.
ivec2 quarterOffset(uint k,ivec2 seed,ivec2 best){
    if(k<25)return best+ivec2(k%5,k/5)-2;
    if(k<29)return best+ivec2(k==25?-3:k==26?3:0,k==27?-3:k==28?3:0);
    return seeds[k==29?0:k==30?1:6]-4*seed;
}
// The proxy uses every other row/column and the causal source edges.
// Each diagonal has at most 64 tiles times twelve 16-pixel rows.
shared uvec3 proxy[stageID==8?64:1];
void intraProxy(uvec2 b,uint id,uint lane,uint sad){
    uvec2 local=tileLocal(b);
    uint n=span(b)*8,step=n/8,x=(lane&7)*step,y=(lane>>3)*step;
    uint start=(b.y*p.w+b.x)*8;
    uint l=local.x!=0?sampleSrc(start-1+y*p.w):129;
    uint t=local.y!=0?sampleSrc(start-p.w+x):127;
    scores[lane]=(local.x!=0?l:0)+(local.y!=0?t:0);
    barrier();
    if(lane==0){
        uint sum=0,cnt=8*(uint(local.x!=0)+uint(local.y!=0));
        for(uint i=0;i<8;i++)sum+=scores[i*9];
        scores[0]=cnt!=0?(sum+cnt/2)/cnt:128;
    }
    barrier();
    uint pixel=n==16?(srcPairs[4*y+2*(x/4)]>>((x&2)*8))&255:sampleSrc(start+y*p.w+x);
    proxy[lane]=uvec3(abs(ivec3(scores[0],l,t)-int(pixel)));
    barrier();
    if(lane<8){
        uvec3 line=proxy[lane];
        [[unroll]] for(uint i=8;i<64;i+=8)line+=proxy[lane+i];
        proxy[lane]=line;
    }
    barrier();
    if(lane==0){
        uvec3 cost=uvec3(0);
        for(uint i=0;i<8;i++)cost+=proxy[i];
        uint best=min(cost.x,min(cost.y,cost.z))*step*step;
        // Experiment bit 8: stricter intra margin (5/4 instead of 9/8).
        uint num=(featureFlags2&256u)!=0?5u:(qualityPlus()?9u:5u);
        uint den=(featureFlags2&256u)!=0?4u:(qualityPlus()?8u:4u);
        if(best*num/den+n*n*(qualityPlus()?2:3+src[Ac_Qlookup+qp()]/64)<sad){
            uint d=local.y/2+local.x/(n/8);
            uint j=atomicAdd(a[INDIRECT+3*d],1);
            a[LISTS+d*768+j]=id;
            a[INTRA+cell(b)]=1;
            a[MV+cell(b)]=0;
            atomicAdd(a[CTRL+16],1);
        }
    }
}
// Quarter-sampled luma proxy shared by the compound search and router.
uint routePixel(uint refBase,uint pos){
    return (a[refBase+pos/4]>>(8*(pos&3)))&255;
}
uint routePred(ivec2 xy,ivec2 v,uint refBase){
    ivec2 at=xy+(v>>2);
    uint i=at.y*p.w+at.x,dx=uint(v.x&3),dy=uint(v.y&3);
    uint r=routePixel(refBase,i);
    if((dx|dy)==0)return r;
    uint j=i+uint(dy!=0)*p.w,k=uint(dx!=0);
    uint t=(4-dx)*r+dx*routePixel(refBase,i+k);
    uint b=(4-dx)*routePixel(refBase,j)+dx*routePixel(refBase,j+k);
    return ((4-dy)*t+dy*b+8)>>4;
}
shared uvec4 pairsSad[stageID==8 && compoundEnable!=0?64:1];
uint compoundPenalty(uint step){return max(32u,step);}
void refine(uint id,uint lane){
    uvec2 b=job(id);
    uint at=MV+cell(b);
    if(lane==0){
        a[INTRA+cell(b)]=uint(!inter());
        if(goldenEnable!=0)a[REF_ID+cell(b)]=0;
        if(phase11())a[FILTER+cell(b)]=0;
    }
    if(!inter()){if(lane==0)a[at]=0;return;}
    int n=int(span(b))*8;
    ivec2 xy=ivec2(b)*8,c=xy/32;
    if(lane==0){
        bestCost=0xffffffffu;seeds[0]=ivec2(0);seeds[1]=coarseAt(c);
        seeds[2]=coarseAt(c-ivec2(1,0));seeds[3]=coarseAt(c-ivec2(0,1));
        seeds[4]=coarseAt(c+ivec2(1,0));seeds[5]=coarseAt(c+ivec2(0,1));
        seeds[6]=unpackMV(a[at]);
        // Use the free 8th seed slot for race-free previous-frame spatial neighbor MV.
        seeds[7]=(phase9() && (p.frame%p.gop)>1 && b.x>=2)?unpackMV(a[PARENT+cell(b-uvec2(2,0))]):seeds[6];
    }
    uint row=lane/8,col=lane%8;
    if(row<uint(n/2) && col<uint(n/2)){
        uint x=(col/2)*4+(col&1),pos=(xy.y+row*2)*p.w+xy.x+x;
        srcPairs[lane]=(SOURCE_WORD(SRC+pos/4)>>((pos&1)*8))&0xff00ff;
        if(qualityPlus()){
            uint pos1=pos+p.w;
            srcPairs[64+lane]=(SOURCE_WORD(SRC+pos1/4)>>((pos1&1)*8))&0xff00ff;
        }
    }
    barrier();
    uint k=0,score=0;
    ivec2 v;
    // One lane per seed and half-resolution row.
    v=seeds[phase9()?col:min(col,6u)];
    ivec2 d=(v+4)>>3;
    score=0;
    if(row<uint(n/2) && fits(xy,n,8*d)){
        int pos=(xy.y/2+int(row))*int(p.w/8)+xy.x/8,left=xy.x/2+d.x;
        uint from=HALF+p.w*p.height/16+uint((xy.y/2+int(row)+d.y)*int(p.w/8)+left/4),s=8*uint(left&3);
        uint w=a[from],sum=0;
        [[unroll]] for(int i=0;i<2;i++)if(8*i<n){
            uint next=a[from+i+1],pred=s==0?w:(w>>s)|(next<<(32-s)),org=a[HALF+pos+i];
            w=next;
            sum+=diffPair(pred&0xff00ff,org&0xff00ff)+diffPair((pred>>8)&0xff00ff,(org>>8)&0xff00ff);
        }
        score=(sum&65535)+(sum>>16);
    }
    scores[lane]=score*4;
    barrier();
    score=0;
    uint nSeeds=phase9()?8u:7u;
    if(lane<nSeeds){
        for(uint j=0;j<8;j++)score+=scores[lane+8*j];
        if(!fits(xy,n,8*d))score=1000000;
    }
    if(lane<nSeeds)atomicMin(bestCost,(score+mvPrice(v))*64+lane);
    barrier();
    k=bestCost&63;
    // Avoid refining inexpensive flat matches. Keep the exact full-pixel
    // seed tested on the half pyramid, including the collocated candidate.
    uint bestSad=bestCost>>6;
    uint step=src[Ac_Qlookup+qp()];
    bool fast=jevV2!=0 && (featureFlags&1048576)!=0;
    // The motion field passes make up for an earlier stop.
    // Experiment bit 9: tighter early-exit threshold for the dense search.
    uint earlyDenom=(featureFlags2&512u)!=0?256u:512u;
    bool cheap=phase11() && lowLatency()?bestSad<uint(n*n)*step/96:phase10()?bestSad<uint(n*n)*step/earlyDenom:phase9()?(bestSad<uint(n*n)*step/256):(bestSad<uint(n*n)*step/80);
    // Only ambiguous matches need the learned gate. Trace records all
    // margins but applies exactly the production decision.
    bool certain=fast && bestSad>(phase9()?2u*step:5u*step);
    if(lane==0 && jev() && n==16 && (jevV2==0 || (!cheap && !certain) || p.trace!=0)){
        uint r=recordAt(id);
        if(p.trace!=0){
            h[r+19]=0;h[r+29]=0;
            for(uint i=30;i<40;i++)h[r+i]=0;
        }
        ivec2 seed8=((seeds[k]+4)>>3)*8;
        uint raw=bestSad-mvPrice(seeds[k]);
        uint spread=0;
        for(uint j=2;j<6;j++){
            ivec2 diff=abs(seeds[j]-seeds[1]);
            spread=max(spread,uint(max(diff.x,diff.y)));
        }
        uint zero=0;
        for(uint j=0;j<8;j++)zero+=scores[8*j];
        int margin=vote(0,id,uvec4(scaled(raw,step),logFeature(raw),logFeature(zero),qp()),
             uvec4(spread,uint(abs(seed8.x)+abs(seed8.y)),uint(k==6)*128,scaled(zero,step)));
        if(teacher()){
            uint cost=mvPrice(seed8);
            for(int j=0;j<16;j+=2)for(int x=0;x<16;x+=2){
                int pos=(xy.y+j)*int(p.w)+xy.x+x;
                cost+=4*uint(abs(int(sampleSrc(pos))-int(sampleRef(pos+seed8.y/4*int(p.w)+seed8.x/4))));
            }
            h[r+30]=cost;
        }
        if(!cheap)atomicAdd(a[CTRL+41],1);
        if(adaptive()){
            bool guard=guarded() && (raw>6*step || spread>32 || margin>=-2048 || monitorJob(id));
            if(!cheap && guard && margin<0)atomicAdd(a[CTRL+40],1);
            // Keep the existing flat-match early exit. A guard routes
            // uncertain non-flat matches through the full baseline search.
            bool selected=!cheap && (margin>=0 || guard);
            if(jevV2!=0)selected=!cheap && (raw>10*step || margin>=0);
            if(fast)selected=!cheap && (certain || margin>=(phase9()?0:12288));
            if(queueTest()!=0)selected=queueTest()==2 || (queueTest()==3 && id<17);
            scores[0]=uint(selected);
        }
    }
    // Reuse the final seed reduction barrier to broadcast the inline vote.
    barrier();
    if(adaptive() && n==16)cheap=(jevV2!=0 && cheap) || (!certain && scores[0]==0);
    else if(adaptive() && jevV2==0)cheap=false; // always refine the 8-row tail as in Phase 6A
    uint period=(featureFlags2&2048u)!=0?8u:16u;
    uint age=((p.frame%p.gop+period-1)%period)+1;
    if(cheap && !teacher() && compoundEnable!=0 && jevV2!=0 && n==16 && (arfEnabled() || age!=1)){
        ivec2 pt=xy+2*ivec2(col,row),mv=((seeds[k]+4)>>3)*8;
        uint pos=pt.y*p.w+pt.x;
        int org=int(sampleSrc(pos));
        int avg=int((sampleRef(pos)+routePixel(GOLDEN,pos)+1)>>1);
        scores[lane]=uint(abs(org-avg)) | (uint(abs(org-int(routePred(pt,mv,previous()))))<<16);
        barrier();
        if(lane==0){
            uint sum=0;
            for(uint j=0;j<64;j++)sum+=scores[j];
            uint cost=4*(sum&65535);
            if(cost+max(24u,step/2)<4*(sum>>16)+mvPrice(mv)){
                a[REF_ID+cell(b)]=2;a[MV2+cell(b)]=0;mv=ivec2(0);
                bestSad=cost;
            }else bestSad-=mvPrice(seeds[k]);
            a[at]=packMV(mv);
            atomicAdd(a[CTRL+21],bestSad);
        }
        return;
    }
    // Phase 11 searches every other block. The motion field passes fill the rest.
    // Bit 6 skips that shortcut and searches every block.
    if(phase11() && n==16 && ((b.x^b.y)&2)!=0 && (featureFlags&64)==0)cheap=true;
    if(cheap && !teacher()){
        if(lane==0){
            ivec2 v0=(phase9() && fits(xy,n,seeds[k]))?seeds[k]:((seeds[k]+4)>>3)*8;
            a[at]=packMV(v0);
            atomicAdd(a[CTRL+21],bestSad-mvPrice(seeds[k]));
        }
        return;
    }
    if(lane==0 && routed())atomicAdd(a[CTRL+36],1);
    ivec2 seed=clamp((seeds[k]+2)>>2,-xy,ivec2(p.w,p.height)-n-xy);
    // Load aligned words and create both parities of the two-byte pairs.
    ivec2 origin=xy+seed-4;
    int phase=origin.x&3;
    for(int i=int(lane);i<8*24;i+=64){
        int y=clamp(origin.y+i/8,0,int(p.height)-1);
        int x=clamp((origin.x>>2)+i%8,0,int(p.w/4)-1);
        uint pos=previous()+uint(y)*p.w/4+x;
        uint word=a[pos],next=a[pos+uint(x+1<int(p.w/4))];
        refPairs[4*i]=word&0xff00ff;
        refPairs[4*i+1]=(word>>8)&0xff00ff;
        refPairs[4*i+2]=(word>>16&255)|((next&255)<<16);
        refPairs[4*i+3]=(word>>24)|((next&65280)<<8);
    }
    barrier();
    int center=132+phase;
    ivec2 best=ivec2(0);
    if(qualityPlus()){
        // Eight neighbours by eight row pairs fill every lane. The centre is
        // measured once; afterwards it is the winner of the previous pass.
        scores[lane]=rowPair(uint(center),n,int(lane));
        if(lane>=8)scores[lane]=0;
        barrier();
        uint centre=0;
        [[unroll]] for(uint i=0;i<8;i++)centre+=scores[i];
        centre+=mvPrice(seed*4);
        barrier();
        for(int step=2;step>0;step/=2){
            uint other=lane&7,candidate=other+uint(other>3);
            ivec2 rel=best+(ivec2(candidate%3,candidate/3)-1)*step;
            v=(seed+rel)*4;
            bool ok=fits(xy,n,v);
            scores[lane]=ok?rowPair(uint(center+rel.y*32+rel.x),n,int(lane>>3)):0;
            if(lane==0)bestCost=centre*64+4;
            barrier();
            if(lane<8 && ok){
                score=mvPrice(v);
                [[unroll]] for(uint i=0;i<8;i++)score+=scores[lane+8*i];
                atomicMin(bestCost,score*64+candidate);
            }
            barrier();
            k=bestCost&63;centre=bestCost>>6;
            barrier();
            best+=(ivec2(k%3,k/3)-1)*step;
        }
    }else for(int step=2;step>0;step/=2){
        uint candidate=lane%9;
        ivec2 rel=best+(ivec2(candidate%3,candidate/3)-1)*step;
        v=(seed+rel)*4;
        bool ok=lane<36 && fits(xy,n,v);
        scores[lane]=ok?dense(uint(center+rel.y*32+rel.x),n,false,ivec2(0),int(lane/9)):0;
        barrier();
        score=1000000;
        if(lane<9 && ok)score=scores[lane]+scores[lane+9]+scores[lane+18]+scores[lane+27]+mvPrice(v);
        k=reduceCost(lane,score);
        best+=(ivec2(k%3,k/3)-1)*step;
    }
    best*=4;
    ivec2 delta=quarterOffset(lane&31,seed,best);
    v=seed*4+delta;
    bool ok=all(lessThanEqual(abs(delta),ivec2(15))) && fits(xy,n,v);
    uint sad=ok?dense(uint(center+(delta.y>>2)*32+(delta.x>>2)),n,true,delta&3,int(lane>>5)):0;
    scores[lane]=sad;
    barrier();
    score=2000000;
    if(lane<32){
        sad=ok?sad+scores[lane+32]:1000000;
        scores[lane]=sad;
        score=sad+mvPrice(v);
    }
    k=reduceCost(lane,score);
    sad=scores[k];
    barrier();
    v=seed*4+quarterOffset(k,seed,best);
    // Compare zero and the winning full-pel seed on the same quarter
    // sample grid as LAST. Immediately after refresh the surfaces coincide.
    if(goldenEnable!=0 && ((p.frame%p.gop)%16!=1 || arfEnabled()) && (sad>uint(n*n) || (jevV2!=0 && compoundEnable!=0 && n==16))){
        ivec2 lastMV=v;
        if(phase9()){
            int gAge=int(age);
            if(arfEnabled()){
                // Distance to the GOLDEN frame: the alt-ref brackets its
                // 16-frame segment from the future, the tail sees it behind.
                uint f=p.frame%p.gop,gd=((f/16u)+1u)*16u;
                if(gd>=p.gop)gd=(f/16u)*16u;
                gAge=int(f)-int(gd);
            }
            ivec2 gProj=clamp((lastMV*gAge+2)>>2,-xy,ivec2(p.w,p.height)-n-xy);
            uint gIdx=lane/21,j=lane%21;
            ivec2 g=gIdx==0?ivec2(0):gIdx==1?seed:gProj;
            uint cost=0;
            if(lane<63){
                for(uint i=j;i<uint(n*n/4);i+=21){
                    uint row=i/uint(n/2),x=2*(i%uint(n/2));
                    uint pos=(xy.y+g.y+2*row)*p.w+xy.x+g.x+x;
                    uint pixel=(a[GOLDEN+pos/4]>>(8*(pos&3)))&255;
                    uint original=(srcPairs[8*row+2*(x/4)]>>(8*(x&2)))&255;
                    cost+=uint(abs(int(original)-int(pixel)));
                }
            }
            scores[lane]=cost*4;
            barrier();
            if(lane<3){
                uint total=0;
                for(uint t=0;t<21;t++)total+=scores[lane*21+t];
                scores[lane*21]=total;
            }
            barrier();
            uint c0=scores[0],c1=scores[21]+mvPrice(4*seed),c2=scores[42]+mvPrice(4*gProj);
            uint bestG=c0<=c1?0u:1u;
            uint bestGCost=bestG==0?c0:c1;
            if(c2<bestGCost){bestG=2u;bestGCost=c2;}
            if(bestGCost+((featureFlags2&4096u)!=0?max(16u,src[Ac_Qlookup+qp()]/4):max(16u,src[Ac_Qlookup+qp()]/2))<sad+mvPrice(v)){
                v=bestG==0?ivec2(0):bestG==1?4*seed:4*gProj;
                sad=bestG==0?scores[0]:bestG==1?scores[21]:scores[42];
                if(lane==0)a[REF_ID+cell(b)]=1;
            }
            barrier();
        }else{
            uint j=lane&31;
            ivec2 g=lane<32?ivec2(0):seed;
            uint cost=0;
            for(uint i=j;i<uint(n*n/4);i+=32){
                uint row=i/uint(n/2),x=2*(i%uint(n/2));
                uint pos=(xy.y+g.y+2*row)*p.w+xy.x+g.x+x;
                uint pixel=(a[GOLDEN+pos/4]>>(8*(pos&3)))&255;
                uint original=(srcPairs[8*row+2*(x/4)]>>(8*(x&2)))&255;
                cost+=uint(abs(int(original)-int(pixel)));
            }
            scores[lane]=cost*4;
            barrier();
            if(lane<2){
                uint total=0;
                [[unroll]] for(uint j=0;j<32;j++)total+=scores[lane*32+j];
                scores[lane*32]=total;
            }
            barrier();
            uint price=mvPrice(4*seed);
            bool zero=scores[0]<=scores[32]+price;
            uint alt=zero?scores[0]:scores[32];
            if(alt+(zero?0:price)+((featureFlags2&4096u)!=0?max(16u,src[Ac_Qlookup+qp()]/4):max(16u,src[Ac_Qlookup+qp()]/2))<sad+mvPrice(v)){
                v=zero?ivec2(0):4*seed;
                sad=alt;
                if(lane==0)a[REF_ID+cell(b)]=1;
            }
            barrier();
        }
        uint price=mvPrice(4*seed);
        if(compoundEnable!=0 && n==16){
            ivec2 pt=xy+2*ivec2(col,row);
            uint pos=pt.y*p.w+pt.x;
            int original=int(sampleSrc(pos));
            uint l=routePred(pt,lastMV,previous()),g0=routePixel(GOLDEN,pos);
            uint gs=routePixel(GOLDEN,pos+seed.y*int(p.w)+seed.x);
            ivec2 projected=clamp(lastMV*int(age),max(-xy*4,ivec2(-768)),min((ivec2(p.w,p.height)-n-xy)*4,ivec2(768)));
            uint gp=jevV2!=0?routePred(pt,projected,GOLDEN):g0;
            uvec4 pred=(uvec4(l,l,sampleRef(pos),l)+uvec4(g0,gs,g0,gp)+1)>>1;
            pairsSad[lane]=uvec4(abs(ivec4(pred)-original))*4;
            barrier();
            if(lane<8){
                uvec4 sum=uvec4(0);
                for(uint j=lane;j<64;j+=8)sum+=pairsSad[j];
                pairsSad[lane]=sum;
            }
            barrier();
            if(lane==0){
                uvec4 sum=uvec4(0);
                for(uint j=0;j<8;j++)sum+=pairsSad[j];
                uvec4 costs=sum+uvec4(mvPrice(lastMV),mvPrice(lastMV)+price,0,mvPrice(lastMV)+mvPrice(projected));
                uint pick=costs.x<=costs.y?0:1;
                if(costs.z<costs[pick])pick=2;
                if(jevV2!=0 && costs.w<costs[pick])pick=3;
                uint single=sad+mvPrice(v)+(refId(cell(b))==1?max(16u,step/2):0);
                bool win=costs[pick]+(jevV2!=0?max(24u,step/2):compoundPenalty(step))<single;
                scores[0]=win?pick:4;
                scores[1]=sum[pick];
                if(win){
                    a[REF_ID+cell(b)]=2;
                    a[MV2+cell(b)]=pick==3?packMV(projected):pick==1?packMV(4*seed):0;
                }
            }
            barrier();
            if(scores[0]<4){
                v=scores[0]==2?ivec2(0):lastMV;
                sad=scores[1];
            }
            barrier();
        }
    }
    if(lane==0){
        if(teacher() && n==16){
            uint r=recordAt(id)+30;
            h[r]-=sad+mvPrice(v)+(refId(cell(b))!=0?((featureFlags2&4096u)!=0?max(16u,src[Ac_Qlookup+qp()]/4):max(16u,src[Ac_Qlookup+qp()]/2)):0);
        }
        a[at]=packMV(v);
        atomicAdd(a[CTRL+21],sad);
        if(((v.x|v.y)&3)!=0)atomicAdd(a[CTRL+14],1);
    }
    // Phase 11 decides this for 16x16 blocks after the motion field passes.
    // Experiment bit 33: allow the 16x16 proxy decision here as well.
    if(queueTest()==0 && advanced() && (!phase11() || n==8) && sad>uint(n*n)*4)intraProxy(b,id,lane,sad);
}

