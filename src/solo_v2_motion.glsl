// Phase 11 motion field passes, after the block search. The 16x16 blocks form
// a checkerboard. Each propagation pass updates one colour in place from
// vectors of the other colour, so good vectors spread to blocks whose own
// search missed them and no group reads what another one writes. A last pass
// picks the filter and tests intra prediction.
// p.stage: 1 last pass, 2 colour, 4 first visit of this colour.
shared uvec2 cand[stageID==20?16:1];
shared uint quadCost[stageID==20?64:1],winners[stageID==20?2:1],moving;
// Rate of a vector next to its left and top neighbours, in bits.
uint fieldBits(ivec2 v,uint ref,uvec2 l,uvec2 t){
    uint bits=2*ref;
    ivec2 left=unpackMV(l.x),top=unpackMV(t.x);
    if(v==ivec2(0))return bits+3;
    if(v==left || v==top)return bits+2;
    ivec2 d0=abs(v-left),d1=abs(v-top);
    ivec2 d=l.y!=0 && (t.y==0 || d0.x+d0.y<d1.x+d1.y)?d0:d1;
    return bits+uint(5+2*findMSB(d.x+1)+2*findMSB(d.y+1));
}
void propagate(uint id,uint lane){
    // Two blocks per group, eight candidates each, one lane per quadrant.
    uint cols=p.w/32,half2=lane/32,k=(lane%32)/4,q=lane%4;
    id=2*id+half2;
    uint row=id/cols,base8=8*half2;
    bool valid=row<p.height/16,first=(p.stage&4)!=0;
    uvec2 b=2*uvec2(2*(id%cols)+((row^(p.stage>>1)^1)&1),row);
    uint idx=valid?cell(b):0;
    ivec2 xy=ivec2(b)*8;
    if(q==0){
        // Own, direct neighbours, distance 3, zero or a knight move.
        const ivec2 offs[8]=ivec2[](ivec2(0),ivec2(-1,0),ivec2(0,-1),ivec2(1,0),ivec2(0,1),ivec2(-3,0),ivec2(3,0),ivec2(1,-2));
        ivec2 off=offs[k];
        if(!first && (k==5 || k==6))off=off.yx;
        ivec2 nb=ivec2(b)+2*off;
        uvec2 c=uvec2(0);
        if(first && k==7)c.y=1;
        else if(valid && all(greaterThanEqual(nb,ivec2(0))) && all(lessThanEqual(nb+2,ivec2(p.w,p.height)/8))){
            uint at=cell(uvec2(nb));
            c=uvec2(a[MV+at],a[REF_ID+at]+1);
            // A compound neighbour's first vector references LAST; the second
            // vector has no slot in this single-reference field. The block's
            // own candidate (k==0) keeps its compound state.
            if(k!=0 && c.y==3)c.y=1;
        }
        cand[base8+k]=c;
    }
    if(lane%32==0)winners[half2]=~0u;
    if(lane==0)moving=p.stage&4;
    barrier();
    uvec2 c=cand[base8+k],own=cand[base8];
    // In a uniform neighbourhood there is nothing to compare, but the first
    // visit still has to measure the block.
    if(c.y!=0 && c!=own)atomicOr(moving,1);
    barrier();
    if(moving==0)return;
    ivec2 v=unpackMV(c.x);
    bool ok=valid && c.y!=0 && (k==0 || c!=own) && fits(xy,16,v);
    quadCost[lane]=ok?checkerSad(xy+8*ivec2(q&1,q>>1),v,c.y==2?GOLDEN:previous()):0;
    barrier();
    if(q==0 && ok){
        uint sad=2*(quadCost[lane]+quadCost[lane+1]+quadCost[lane+2]+quadCost[lane+3]);
        quadCost[lane]=sad;
        atomicMin(winners[half2],(sad+src[Ac_Qlookup+qp()]*fieldBits(v,c.y-1,cand[base8+1],cand[base8+2])/64)*8+k);
    }
    barrier();
    if(lane%32==0 && valid){
        k=winners[half2]&7;
        a[MV+idx]=cand[base8+k].x;a[REF_ID+idx]=cand[base8+k].y-1;
        a[QUADCOST+idx]=quadCost[lane+4*k];
    }
}
shared uint halo[stageID==20?105:1],source[stageID==20?64:1],softAcross[stageID==20?120:1];
shared int across[stageID==20?120:1];
shared uvec4 sums[stageID==20?64:1];
void decide(uint id,uint lane){
    uvec2 b=job(id);
    uint idx=cell(b),step=src[Ac_Qlookup+qp()];
    ivec2 xy=ivec2(b)*8,size=ivec2(p.w,p.height);
    uvec2 own=uvec2(a[MV+idx],a[REF_ID+idx]);
    uint cost=a[QUADCOST+idx],filterKind=0;
    ivec2 v=unpackMV(own.x);
    source[lane]=SOURCE_WORD(SRC+(uint(xy.y)+lane/4)*(p.w/4)+uint(xy.x)/4+lane%4);
    // Residuals this small vanish in the quantizer with either filter.
    // Experiment bit 4: trial every subpel block, not only the costly ones.
    if(!lowLatency() && ((featureFlags2&16u)!=0 || cost>=step/2) && ((v.x|v.y)&3)!=0){
        // SAD of both filters on every other column of the middle rows.
        uint from=own.y==1?GOLDEN:previous();
        ivec2 at=xy+ivec2(0,4)+(v>>2)-3;
        for(uint j=lane;j<105;j+=64){
            int y=clamp(at.y+int(j/7),0,size.y-1),x=(at.x>>2)+int(j%7);
            uint word=a[from+y*(size.x/4)+clamp(x,0,size.x/4-1)];
            if(x<0)word=(word&255)*0x01010101u;
            if(x>=size.x/4)word=(word>>24)*0x01010101u;
            halo[j]=word;
        }
        ivec2 phase=2*(v&3);
        uvec4 h=uvec4(polishTaps(phase.x,0u),polishTaps(phase.x,2u));
        uvec2 hs=polishTaps(phase.x,1u);
        uvec4 t=uvec4(polishTaps(phase.y,0u),polishTaps(phase.y,2u));
        uvec2 ts=polishTaps(phase.y,1u);
        barrier();
        for(uint j=lane;j<120;j+=64){
            uint at4=uint(at.x&3)+2*(j&7),w=(j>>3)*7+(at4>>2),k=8*(at4&3);
            uint w0=halo[w],w1=halo[w+1],w2=(at4>>2)+2<7?halo[w+2]:0;
            if(k!=0){w0=(w0>>k)|(w1<<(32-k));w1=(w1>>k)|(w2<<(32-k));}
            int regular=(filterEight(w0,w1,h.xy)+2)>>2,crisp=(filterEight(w0,w1,h.zw)+2)>>2;
            across[j]=(regular&65535)|(crisp<<16);
            if(smoothOn())softAcross[j]=uint((filterEight(w0,w1,hs)+2)>>2)&65535;
        }
        barrier();
        ivec2 sum=ivec2(0);
        int softSum=0;
        [[unroll]] for(int k=0;k<8;k++){
            int word=across[lane+8*k],s=8*(k&3);
            sum+=ivec2(bitfieldExtract(int(t[k>>2]),s,8)*bitfieldExtract(word,0,16),bitfieldExtract(int(t[2+(k>>2)]),s,8)*(word>>16));
            if(smoothOn())softSum+=bitfieldExtract(int(ts[k>>2]),s,8)*int(softAcross[lane+8*k]);
        }
        uint x=2*(lane&7);
        int px=int((source[(4+(lane>>3))*4+(x>>2)]>>(8*(x&3)))&255);
        uint softErr=smoothOn()?uint(abs(clamp((softSum+512)>>10,0,255)-px)):0;
        sums[lane]=uvec4(abs(clamp((sum+512)>>10,ivec2(0),ivec2(255))-px),softErr,0);
        barrier();
        if(lane<8){
            uvec4 line=uvec4(0);
            [[unroll]] for(uint i=0;i<64;i+=8)line+=sums[lane+i];
            sums[lane]=line;
        }
        barrier();
        uvec4 total=uvec4(0);
        [[unroll]] for(uint i=0;i<8;i++)total+=sums[i];
        total*=4;
        // Experiment bit 5: tighter switch margin lets SHARP win more often.
        uint margin=(featureFlags2&32u)!=0?step/16:step*3/32;
        filterKind=(total.y+margin<total.x)?2u:0u;
        cost=min(total.x,total.y);
        if(smoothOn() && total.z+margin<cost){filterKind=1;cost=total.z;}
        barrier();
    }
    if(lane==0){a[FILTER+idx]=filterKind;}
    if(cost<=1024)return;
    // Intra test on every other row and column with the causal source edges.
    uvec2 local=tileLocal(b);
    uint x=2*(lane&7),y=2*(lane>>3),start=(b.y*p.w+b.x)*8;
    uint l=local.x!=0?sampleSrc(start-1+y*p.w):129,u=local.y!=0?sampleSrc(start-p.w+x):127;
    quadCost[lane]=(local.x!=0?l:0)+(local.y!=0?u:0);
    barrier();
    uint sum=0,cnt=8*(uint(local.x!=0)+uint(local.y!=0));
    [[unroll]] for(uint i=0;i<8;i++)sum+=quadCost[i*9];
    int dc=cnt!=0?int((sum+cnt/2)/cnt):128;
    sums[lane]=uvec4(abs(ivec3(dc,l,u)-int((source[4*y+(x>>2)]>>(8*(x&3)))&255)),0);
    barrier();
    if(lane<8){
        uvec4 line=sums[lane];
        [[unroll]] for(uint i=8;i<64;i+=8)line+=sums[lane+i];
        sums[lane]=line;
    }
    barrier();
    if(lane!=0)return;
    uvec4 total=uvec4(0);
    for(uint i=0;i<8;i++)total+=sums[i];
    uint best=min(total.x,min(total.y,total.z))*4;
    if(best*3/2+512<cost){
        a[INTRA+idx]=1;
        a[MV+idx]=0;
        a[FILTER+idx]=0;
        atomicAdd(a[CTRL+16],1);
    }
}
