// One group per aligned 32x32. All costs here are integer luma proxies.
// Keep the feature extraction independent from the policy for a learned router.
struct RouteFeatures {
    uint sad,zeroSad,quadSpread,mvSpread,variance,qstep;
};
uint splitScore(RouteFeatures f){
    if(f.sad<3*f.qstep+256 || f.quadSpread<max(f.qstep,f.sad/7))return 0;
    return f.quadSpread+f.sad/8+min(f.zeroSad,f.sad)/16;
}
bool preferWide(RouteFeatures f,uint mergedSad){
    if(!inter())return f.variance<180+f.qstep*2;
    return f.mvSpread<=4 && mergedSad<=f.sad+f.qstep && f.sad<14*f.qstep+768;
}
uint routeError(ivec2 xy,ivec2 v,uint refBase,int pixel){
    return uint(abs(pixel-int(routePred(xy,v,refBase))));
}
shared uvec4 features[stageID==15?64:1];
// The L1 medoid is a legal sibling vector. Resolve ties in Morton order.
ivec2 siblingMedoid(uint root,ivec2 origin){
    ivec2 winner=unpackMV(a[MV+root]);
    uint best=0xffffffffu;
    for(uint i=0;i<4;i++){
        ivec2 v=unpackMV(a[MV+root+4*i]);
        if(!fits(origin,32,v))continue;
        uint cost=0;
        for(uint j=0;j<4;j++){
            ivec2 d=abs(v-unpackMV(a[MV+root+4*j]));
            cost+=uint(d.x+d.y);
        }
        if(cost<best){best=cost;winner=v;}
    }
    return winner;
}
shared uint jointAI[stageID==15?64:1];
shared uint jointCost[stageID==15?64:1];
void route(uint id,uint lane){
    uvec2 b=4*uvec2(id%(p.w/32),id/(p.w/32));
    uint root=cell(b),k=lane/16,q=lane/4%4,t=lane%4,idx=root+4*k;
    bool full=b.y+4<=p.height/8;
    if(b.y+2>p.height/8)return;
    bool valid=full || k<2;
    ivec2 v=valid?unpackMV(a[MV+idx]):ivec2(0),consensus=unpackMV(a[MV+root]);
    ivec2 medoid=jev() && inter() && full?siblingMedoid(root,ivec2(b)*8):consensus;
    uint refBase=valid && refId(idx)==1?GOLDEN:previous();
    if(t==0)a[ROUTE+idx+q]=2;
    if(lane%16==0)a[PARENT+idx]=packMV(v);
    if(!inter() && !coded32())return;
    uvec2 sub=2*uvec2(k&1,k>>1)+uvec2(q&1,q>>1);
    ivec2 xy=ivec2(b+sub)*8+2*ivec2(t,0);
    uvec4 f=uvec4(0);
    uint merged=0,mergedAI=0;
    if(valid){
        for(int j=0;j<8;j+=2){
            ivec2 pt=xy+ivec2(0,j);
            uint px=sampleSrc(pt.y*p.w+pt.x);
            f.z+=px;f.w+=px*px;
            if(inter()){
                uint estimate=routePred(pt,v,refBase);
                if(compoundEnable!=0 && refId(idx)==2)
                    estimate=(estimate+routePred(pt,unpackMV(a[MV2+idx]),GOLDEN)+1)>>1;
                f.x+=uint(abs(int(px)-int(estimate)));
                f.y+=uint(abs(int(px)-int(sampleRef(pt.y*p.w+pt.x))));
                if(coded32() && v!=consensus && fits(ivec2(b)*8,32,consensus))
                    merged+=routeError(pt,consensus,refBase,int(px));
                if(jev() && medoid!=consensus && v!=medoid)
                    mergedAI+=routeError(pt,medoid,refBase,int(px));
            }
        }
    }
    memoryBarrierBuffer();
    features[lane]=f;
    jointCost[lane]=v==consensus?f.x:merged;
    jointAI[lane]=medoid==consensus?jointCost[lane]:v==medoid?f.x:mergedAI;
    barrier();
    if(lane!=0)return;
    uint jobID=b.y/2*(p.w/16)+b.x/2;
    uint mask=0,aiSpread=0,aiJoint=0;
    bool legal=full && coded32() && fits(ivec2(b)*8,32,medoid);
    uint best=0,winner=0,total=0,sq=0,sad=0,joint=0,spread=0;
    bool eligible=full && coded32() && fits(ivec2(b)*8,32,consensus);
    uint step=src[Ac_Qlookup+qp()];
    for(uint i=0;i<(full?4u:2u);i++){
        uint at=root+4*i;
        bool intra=a[INTRA+at]!=0;
        if(inter() && (intra || refId(at)!=refId(root))){eligible=false;legal=false;}
        bool pair=compoundEnable!=0 && refId(at)==2;
        if(pair && (a[MV+at]!=a[MV+root] || a[MV2+at]!=a[MV2+root])){eligible=false;legal=false;}
        ivec2 d=abs(unpackMV(a[MV+at])-consensus);
        ivec2 dm=abs(unpackMV(a[MV+at])-medoid);
        uint distance=uint(max(dm.x,dm.y));
        aiSpread=max(aiSpread,distance);
        spread=max(spread,uint(max(d.x,d.y)));
        uint hi=0,lo=65535;
        uvec4 sum=uvec4(0);
        for(uint j=0;j<4;j++){
            uvec4 part=uvec4(0);
            for(uint z=0;z<4;z++){
                uint slot=16*i+4*j+z;
                part+=features[slot];joint+=jointCost[slot];aiJoint+=jointAI[slot];
            }
            sum+=part;lo=min(lo,part.x);hi=max(hi,part.x);
        }
        total+=sum.z;sq+=sum.w;sad+=sum.x;
        RouteFeatures child=RouteFeatures(sum.x*4,sum.y*4,(hi-lo)*4,uint(max(d.x,d.y)),
            (64*sum.w-sum.z*sum.z)>>12,step);
        uint score=splitScore(child);
        if(jev() && inter() && !intra){
            uint childID=jobID+(i&1)+(i>>1)*(p.w/16);
            int margin=vote(2,childID,
                uvec4(scaled(child.sad,step),scaled(child.quadSpread,step),logFeature(child.sad),qp()),
                uvec4(logFeature(child.variance),distance,child.quadSpread*255/max(1u,child.sad),logFeature(child.zeroSad)));
            bool guard=(guarded() || jevV2!=0) && score>0 && (child.sad>64*step || (distance>48 && child.quadSpread>3*step) || margin>=-2048 || monitorJob(childID));
            if(guard && margin<0)atomicAdd(a[CTRL+40],1);
            if(teacher() || guard || margin>=0)mask|=1u<<i;
        }
        if(pair)mask&=~(1u<<i); // 8x8 children use single reference only
        if(!intra && !pair && score>best){best=score;winner=i;}
    }
    RouteFeatures parent=RouteFeatures(sad*4,0,0,spread,(256*sq-total*total)>>16,step);
    bool wide=eligible && preferWide(parent,4*joint);
    if(jevV2!=0 && eligible && refId(root)==2)wide=true;
    if(jev() && inter() && legal){
        int margin=vote(1,jobID,uvec4(scaled(sad,step),scaled(aiJoint,step),aiSpread,qp()),
              uvec4(logFeature(parent.variance),scaled(4*(max(aiJoint,sad)-sad),step),logFeature(sad),logFeature(aiJoint)));
        bool safe=aiSpread<=6 && 4*aiJoint<=4*sad+step && 4*sad<=16*step+768;
        bool guard=(guarded() || jevV2!=0) && (aiSpread>4 || 4*sad>16*step+768 || abs(margin)<2048 || monitorJob(jobID));
        if(adaptive() && !(jevV2!=0 && refId(root)==2)){
            wide=margin>=0 && safe;
            if(guard){
                bool fallback=aiSpread<=4 && 4*aiJoint<=4*sad+step && 4*sad<14*step+768;
                if(wide!=fallback)atomicAdd(a[CTRL+40],1);
                wide=fallback;
            }
            if(wide)a[MV+root]=packMV(medoid);
        }
        if(teacher())a[CONSENSUS+jobID]=packMV(medoid);
    }else if(adaptive() && inter())wide=false;
    if(jevV2!=0 && adaptive() && inter() && best!=0)mask|=1u<<winner;
    if(teacher() && inter()){
        if(legal)a[WIDE_JOBS+atomicAdd(a[WIDE_INDIRECT],1)]=jobID;
        wide=false;
    }
    if(inter() && queueTest()!=0){
        wide=queueTest()==4 && full;
        if(wide)a[MV+root]=0;
        mask=queueTest()==2 || queueTest()==3?(full?15:3):0;
    }
    if(wide){
        for(uint j=0;j<16;j++)a[ROUTE+root+j]=4;
        uint slot=atomicAdd(a[WIDE_INDIRECT],1);
        a[WIDE_JOBS+slot]=jobID;
    }else if((adaptive() || teacher()) && inter()){
        for(uint i=0;i<4;i++)if((mask&(1u<<i))!=0){
            if(queueTest()==3 && jobID+(i&1)+(i>>1)*(p.w/16)>=17)continue;
            uint slot=atomicAdd(a[SPLIT_INDIRECT],1);
            a[SPLIT_JOBS+slot]=jobID+(i&1)+(i>>1)*(p.w/16);
        }
    }else if(split8() && inter() && best!=0){
        // One deterministic winner per group. Queue order is irrelevant.
        atomicAdd(a[CTRL+8],1);
        uint slot=atomicAdd(a[SPLIT_INDIRECT],1);
        a[SPLIT_JOBS+slot]=jobID+(winner&1)+(winner>>1)*(p.w/16);
    }
}
shared uint childCost[stageID==16?64:1],childMV[stageID==16?64:1];
void splitRefine(uint id,uint lane){
    uint jobID=a[SPLIT_JOBS+id];
    uvec2 b=job(jobID);
    uint idx=cell(b),k=lane/16,t=lane%16;
    ivec2 xy=ivec2(b+uvec2(k&1,k>>1))*8;
    ivec2 parent=unpackMV(a[PARENT+idx]),v=parent;
    uint ref=refId(idx);
    if(t==1 || t==2){v=ivec2(0);ref=uint(t==2 && goldenEnable!=0);}
    if(t>=3 && t<=6){
        ivec2 nb=ivec2(b)+ivec2(t==3?-2:t==4?2:0,t==5?-2:t==6?2:0);
        if(all(greaterThanEqual(nb,ivec2(0))) && all(lessThanEqual(nb+2,ivec2(p.w,p.height)/8)))
            v=unpackMV(a[PARENT+cell(uvec2(nb))]);
        ref=0;
    }
    if(t>=7)v+=4*(ivec2((t-7)%3,(t-7)/3)-1);
    uint cost=1000000;
    if(fits(xy,8,v)){
        cost=0;
        if(phase9()){
            for(int j=0;j<8;j++)for(int x=(j&1);x<8;x+=2){
                ivec2 pt=xy+ivec2(x,j);
                cost+=2*routeError(pt,v,ref!=0?GOLDEN:previous(),int(sampleSrc(pt.y*p.w+pt.x)));
            }
        }else{
            for(int j=0;j<8;j+=2)for(int x=0;x<8;x+=2){
                ivec2 pt=xy+ivec2(x,j);
                cost+=4*routeError(pt,v,ref!=0?GOLDEN:previous(),int(sampleSrc(pt.y*p.w+pt.x)));
            }
        }
        if(t!=0)cost+=src[Ac_Qlookup+qp()]*(t<=6?2:4)/8;
    }
    childMV[lane]=packMV(v);
    childCost[lane]=cost;
    barrier();
    if(lane!=0)return;
    atomicAdd(a[CTRL+9],1);
    uint orig=0,alt=0;
    uvec4 choice;
    for(uint i=0;i<4;i++){
        uint pick=i*16;
        orig+=childCost[pick];
        for(uint j=1;j<16;j++)if(childCost[i*16+j]<childCost[pick])pick=i*16+j;
        choice[i]=pick;alt+=childCost[pick];
    }
    int gain=int(orig)-int(alt+2*src[Ac_Qlookup+qp()]+96);
    if(teacher()){
        h[recordAt(jobID)+34]=uint(gain);
        h[recordAt(jobID)+35]=refId(idx);
    }else if(gain<=0 && queueTest()==0)return;
    uint parentRef=refId(idx);
    for(uint i=0;i<4;i++){
        uint at=idx+i,t=choice[i]%16;
        a[MV+at]=childMV[choice[i]];
        a[INTRA+at]=0;a[ROUTE+at]=1;
        if(goldenEnable!=0)a[REF_ID+at]=t==2?1:(t==0 || t>=7)?parentRef:0;
    }
    a[CHILD_JOBS+atomicAdd(a[CHILD_INDIRECT],1)]=jobID;
}

// Teacher probes all legal child transforms, but propagates only splits
// accepted by the production splitRefine test to the next reference.
void restoreTeacher(uint id){
    uint idx=cell(job(id)),r=recordAt(id);
    if(h[r+29]==0 || int(h[r+34])>0)return;
    a[MV+idx]=a[PARENT+idx];
    a[REF_ID+idx]=h[r+35];
    for(uint j=0;j<4;j++)a[ROUTE+idx+j]=2;
}
