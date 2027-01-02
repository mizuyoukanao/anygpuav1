// Motion vector candidate list of the selected reference and the cheapest way
// to code each block's vector with it. Vectors are 1/8 pel.
ivec2 cand[6];
uint candCount=0u,candSteps=0u;
void addCandidate(ivec2 v){
    if(candCount>=6u)return;
    if(candSteps<16u){
        for(uint i=0u;i<candCount;i++)if(cand[i]==v){candSteps+=i+1u;return;}
        candSteps+=candCount;
    }
    cand[candCount++]=v;
}
// The two single-reference stacks and the joint stack have the same
// spatial scan. For joint DRL 0 the first exact pair has priority over
// the first two complementary singles, then the zero global pair.
uint wantedRef,seenRefs;
ivec2 firstLast,firstGold,pairLast,pairGold;
void addSpatial(uvec2 c){
    uint b=blockAt(c);
    if((b&BLK_INTER)==0u)return;
    bool both=(b&BLK_COMP)!=0u;
    ivec2 v=unpackMv(motionAt(c));
    if(!GOLDEN){
        addCandidate(v);
        return;
    }
    ivec2 g=both?unpackMv(a[MV2+cellIndex(c)]):v;
    if(both && (seenRefs&4u)==0u){pairLast=v;pairGold=g;seenRefs|=4u;}
    if((b&BLK_GOLD)==0u){
        if((seenRefs&1u)==0u)firstLast=v;
        seenRefs|=1u;
        if(wantedRef==0u)addCandidate(v);
    }
    if(both || (b&BLK_GOLD)!=0u){
        if((seenRefs&2u)==0u)firstGold=g;
        seenRefs|=2u;
        if(wantedRef==BLK_GOLD)addCandidate(g);
    }
}
void buildCandidates(uvec2 c,uint n,uvec4 tile,uint ref){
    candCount=0u;candSteps=0u;wantedRef=ref;seenRefs=0u;
    firstLast=ivec2(0);firstGold=ivec2(0);
    bool left=c.x>tile.x,top=c.y>tile.y,edge=(c.y&7u)==0u;
    uint r=c.x+n-1u,b=c.y+n-1u;
    ivec2 ci=ivec2(c),ni=ivec2(n);
    if(left)addSpatial(uvec2(c.x-1u,b));
    if(top)addSpatial(uvec2(r,c.y-1u));
    if(left)addSpatial(uvec2(c.x-1u,c.y));
    if(top && (!edge || n>1u))addSpatial(uvec2(c.x,c.y-1u));
    if(left && ((c.y+n)&7u)!=0u && c.y+n<tile.w && ((c.x&7u)==0u || codedBefore(ci+ivec2(-1,ni.y),c,tile)))
        addSpatial(uvec2(c.x-1u,c.y+n));
    if(top && c.x+n<tile.z && (edge || (((c.x+n)&7u)!=0u && codedBefore(ci+ivec2(ni.x,-1),c,tile))))
        addSpatial(uvec2(c.x+n,c.y-1u));
    if(top && left)addSpatial(c-1u);
    if(left && c.x>=tile.x+2u){
        // A second column, unless it only repeats the first one's block.
        uint nb=blkSize(blockAt(uvec2(c.x-1u,b))),fb=blkSize(blockAt(uvec2(c.x-2u,b)));
        if(fb==0u || fb!=nb)addSpatial(uvec2(c.x-2u,b));
        nb=blkSize(blockAt(uvec2(c.x-1u,c.y)));fb=blkSize(blockAt(uvec2(c.x-2u,c.y)));
        if(fb==0u || fb!=nb)addSpatial(uvec2(c.x-2u,c.y));
    }
    // Clamp to the picture surroundings; positions in 4-pixel units.
    ivec2 lo=-(ci*2+ni*2+4)*32,hi=((ivec2(CW,CH)-ci)*2+4)*32;
    if(ref==BLK_COMP){
        if((seenRefs&4u)==0u){
            pairLast=seenRefs==3u?firstLast:ivec2(0);
            pairGold=seenRefs==3u?firstGold:ivec2(0);
        }
        pairLast=clamp(pairLast,lo,hi);pairGold=clamp(pairGold,lo,hi);
        // Independent DRL 0 predictors for NEAR_NEAR and NEAR_NEW.
        if((seenRefs&1u)==0u)firstLast=projectAnchor(firstGold);
        if((seenRefs&2u)==0u)firstGold=firstLast*int(anchorAge());
        firstLast=clamp(firstLast,lo,hi);firstGold=clamp(firstGold,lo,hi);
        return;
    }
    // For the extended encoder use only exact spatial entries, or the
    // first projected candidate if that list is empty. Later derived DRLs
    // are never emitted. Legacy GOLDEN blocks project to zero.
    if(GOLDEN && candCount==0u)
        addCandidate(ref==BLK_GOLD?firstLast*int(anchorAge()):projectAnchor(firstGold));
    for(uint i=0u;i<candCount;i++)cand[i]=clamp(cand[i],lo,hi);
#ifndef AV2_DECODER
    if(SEARCH_GOLD || COMPOUND)return;
#endif
    if(candCount<6u){
        addCandidate(ivec2(0));
        if(n>4u && candCount>=2u && candCount<6u){
            // Large blocks mix the components of the first vectors.
            ivec2 mixed[6];
            uint m=candCount==2u?2u:6u;
            ivec2 x0=cand[0],x1=cand[1],x2=cand[2];
            mixed[0]=ivec2(x1.x,x0.y);mixed[1]=ivec2(x0.x,x1.y);
            mixed[2]=ivec2(x2.x,x0.y);mixed[3]=ivec2(x0.x,x2.y);
            mixed[4]=ivec2(x2.x,x1.y);mixed[5]=ivec2(x1.x,x2.y);
            for(uint i=0u;i<m && candCount<6u;i++)addCandidate(mixed[i]);
        }
    }
    while(candCount<6u)cand[candCount++]=ivec2(0);
}
uint differenceBits(ivec2 d){
    uint s=uint(abs(d.x)+abs(d.y)),k=s<2u?0u:log2u(s);
    return s==0u?3u:3u+k+k/2u+(d.x!=0?1u:0u)+(d.y!=0?1u:0u)+min(s,3u);
}
void predictMotion(){
    uint id=gl_GlobalInvocationID.x+gl_WorkGroupID.y*gl_NumWorkGroups.x*GX;
    uvec2 c=uvec2(id%STRIDE,id/STRIDE);
    if(c.x>=CW || c.y>=CH || blockOrigin(c)!=c || !isInter())return;
    uint b=blockAt(c),ref=b&(BLK_GOLD|BLK_COMP);
    if((b&BLK_INTER)==0u || (!SEARCH_GOLD && ref==BLK_GOLD)){a[PRED+id]=P_GLOBAL;return;}
    uint n=1u<<blkSize(b);
    ivec2 v=unpackMv(motionAt(c));
    buildCandidates(c,n,tileAt(c),ref);
    if(COMPOUND && ref==BLK_COMP){
        ivec2 g=unpackMv(a[MV2+id]);
        if(v==ivec2(0) && g==ivec2(0))a[PRED+id]=PAIR_GLOBAL;
        else if(v==firstLast){
            a[PRED+id]=g==firstGold?0u:2u;
            a[DIFF2+id]=packMv((g-firstGold)/2);
        }else{
            a[PRED+id]=3u;
            a[DIFF+id]=packMv((v-pairLast)/2);
            a[DIFF2+id]=packMv((g-pairGold)/2);
        }
        return;
    }
    uint word=P_NEW,diff=0u,best=0xffffffffu;
    if(v==ivec2(0)){word=P_GLOBAL;best=3u;}
    for(uint i=0u;i<=MAX_DRL && i<candCount;i++){
        ivec2 d=(v-cand[i])/2;
        uint cost=min(i+1u,MAX_DRL)+(d==ivec2(0)?1u:2u+differenceBits(d));
        if(cost<best){
            best=cost;word=(d==ivec2(0)?P_NEAR:P_NEW)|(i<<2);
            diff=(uint(d.x)&0xffffu)|(uint(d.y)<<16);
        }
    }
    a[PRED+cellIndex(c)]=word;a[DIFF+cellIndex(c)]=diff;
}
