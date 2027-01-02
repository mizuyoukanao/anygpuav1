// Hierarchical motion search and the choice of block sizes. The coarse levels
// match source against the previous source; full resolution uses the
// reconstructed reference. Vectors are packed as (y << 16) | (x & 0xffff).
uint packMv(ivec2 v){return (uint(v.x)&0xffffu)|(uint(v.y)<<16);}
ivec2 unpackMv(uint v){return ivec2(bitfieldExtract(int(v),0,16),int(v)>>16);}
// Bits of a coded vector difference (any unit), close to the real binarization.
uint mvBits(ivec2 d){
    uint s=uint(abs(d.x)+abs(d.y));
    return s==0u?1u:2u+2u*log2u(s+1u);
}
const uint UNITS=CELLS/4u,UW=STRIDE/2u,QUADS=CELLS/16u,QW=STRIDE/4u;
const uint ME_COARSE=ME,ME_MIDDLE=ME+QUADS,ME_FULL=ME+QUADS+UNITS,FULL_WORDS=10u;

uint pyrBase(uint which,uint level){
    // which: 0 current source, 1 previous source; level: 0 quarter, 1 eighth
    uint slot=which==0u?p.frame&1u:(p.frame&1u)^1u;
    return PYR+slot*PYR_WORDS+level*PYR4;
}
uint sadWord(uint p,uint q){
    uvec4 x=uvec4(p,p>>8,p>>16,p>>24)&255u,y=uvec4(q,q>>8,q>>16,q>>24)&255u;
    uvec4 d=max(x,y)-min(x,y);
    return d.x+d.y+d.z+d.w;
}
shared uint pTexture;
// Halvings of the picture. The first level also sums how far pixels lie from
// the mean of their 4x4 block, which tells the rate control what a key frame costs.
void pyramid(){
    uint lane=gl_LocalInvocationID.x,id=gl_GlobalInvocationID.x+gl_WorkGroupID.y*gl_NumWorkGroups.x*GX,lv=p.wave,texture_=0u;
    if(lane==0u)pTexture=0u;
    barrier();
    if(id<(lv==0u?PYR4:PYR8)){
        uint ws=lv==0u?PW/16u:PW/32u,x=(id%ws)*4u,y=id/ws,word=0u;
        if(lv==0u){
            for(uint k=0u;k<4u;k++){
                uint w[4];
                uvec2 s=uvec2(0u);
                for(uint r=0u;r<4u;r++){
                    w[r]=a[pixelWord(F_SRC,0u,(x+k)*4u,y*4u+r)];
                    s+=uvec2(w[r]&0xff00ffu,(w[r]>>8)&0xff00ffu);
                }
                uint t=s.x+s.y,mean=((t&0xffffu)+(t>>16)+8u)>>4;
                for(uint r=0u;r<4u;r++)texture_+=sadWord(w[r],mean*0x1010101u);
                word|=mean<<(8u*k);
            }
        }else{
            uint from=pyrBase(0u,0u),fs=PW/16u;
            for(uint k=0u;k<4u;k++){
                uint sum=2u;
                for(uint r=0u;r<2u;r++){
                    uint px=(x+k)*2u;
                    uint w=a[from+(y*2u+r)*fs+px/4u]>>(8u*(px&2u));
                    sum+=(w&255u)+((w>>8)&255u);
                }
                word|=(sum>>2)<<(8u*k);
            }
        }
        a[pyrBase(0u,lv)+id]=word;
        if(texture_!=0u)atomicAdd(pTexture,texture_);
    }
    barrier();
    if(lane==0u && pTexture!=0u)atomicAdd(a[CTRL+C_TEXTURE],pTexture/64u);
}
int pyrPixel(uint base,uint level,ivec2 at){
    ivec2 size=ivec2(PW,PH)>>(level==0u?2:3);
    at=clamp(at,ivec2(0),size-1);
    return int(a[base+uint(at.y*size.x+at.x)/4u]>>(8*(at.x&3)))&255;
}

// Four pixels to the right of "at", clamped to the picture.
uint pyrWord(uint base,uint level,ivec2 at){
    ivec2 size=ivec2(PW,PH)>>(level==0u?2:3);
    at.y=clamp(at.y,0,size.y-1);
    if(at.x>=0 && at.x+4<=size.x){
        uint i=uint(at.y*size.x+at.x),s=8u*(i&3u),w=base+i/4u;
        return s==0u?a[w]:(a[w]>>s)|(a[w+1u]<<(32u-s));
    }
    return uint(pyrPixel(base,level,at)|(pyrPixel(base,level,at+ivec2(1,0))<<8)|(pyrPixel(base,level,at+ivec2(2,0))<<16)|
        (pyrPixel(base,level,at+ivec2(3,0))<<24));
}
// Shared by all search stages; at most one of them is live in a pipeline.
const uint ME_REF=STAGE==S_COARSE?440u:STAGE==S_INTEGER?132u:1u;    // packed pixels
const uint ME_SRC=STAGE==S_MIDDLE?16u:STAGE==S_COARSE?16u:STAGE==S_INTEGER?64u:1u;
shared uint mRef[ME_REF],mSrc[ME_SRC];
shared uint mPick[STAGE==S_INTEGER?5u:1u];
shared uint mBest,mCost[STAGE==S_INTEGER?224u:STAGE==S_MIDDLE?25u:STAGE==S_PARTITION?64u:1u];
shared uint mVec[STAGE==S_PARTITION?64u:4u];

// +-128 pixels around zero at 1/8 resolution, one vector per 32x32.
void coarseSearch(){
    uint lane=gl_LocalInvocationID.x;
    ivec2 at=ivec2(gl_WorkGroupID.xy)*4-2;
    uint cur=pyrBase(0u,1u),ref=pyrBase(1u,1u);
    // Eleven words a row leave room for unaligned reads.
    for(uint i=lane;i<440u;i+=GX)mRef[i]=pyrWord(ref,1u,at+ivec2(int(i%11u)*4,i/11u)-16);
    if(lane<16u)mSrc[lane]=pyrWord(cur,1u,at+ivec2(int(lane&1u)*4,lane>>1));
    if(lane==0u)mBest=0xffffffffu;
    barrier();
    uint best=0xffffffffu;
    uint side=FAST?17u:33u;
    for(uint c=lane;c<side*side;c+=GX){
        ivec2 d=ivec2(c%side,c/side)*(FAST?2:1);
        uint sum=0u;
        uint s=8u*(uint(d.x)&3u);
        for(uint k=0u;k<8u;k++){
            uint o=(uint(d.y)+k)*11u+(uint(d.x)>>2);
            uvec3 q=uvec3(mRef[o],mRef[o+1u],mRef[o+2u]);
            uvec2 v=s==0u?q.xy:(q.xy>>s)|(q.yz<<(32u-s));
            sum+=sadWord(mSrc[2u*k],v.x)+sadWord(mSrc[2u*k+1u],v.y);
        }
        ivec2 v=d-16;
        best=min(best,((sum*2u+uint(abs(v.x)+abs(v.y)))<<11)|c);
    }
    atomicMin(mBest,best);
    barrier();
    if(lane==0u){
        ivec2 v=ivec2((mBest&2047u)%side,(mBest&2047u)/side)*(FAST?2:1)-16;
        a[ME_COARSE+gl_WorkGroupID.y*QW+gl_WorkGroupID.x]=packMv(v);
    }
}

// Quarter resolution, one vector per 16x16: best of the neighbourhood, then +-2.
void middleSearch(){
    uint lane=gl_LocalInvocationID.x;
    ivec2 unit=ivec2(gl_WorkGroupID.xy),at=unit*4-2;
    uint cur=pyrBase(0u,0u),ref=pyrBase(1u,0u);
    if(lane<16u)mSrc[lane]=pyrWord(cur,0u,at+ivec2((lane&1u)*4u,lane>>1));
    if(lane<25u)mCost[lane]=0u;
    barrier();
    const ivec2 AROUND[5]=ivec2[](ivec2(0,0),ivec2(-1,0),ivec2(1,0),ivec2(0,-1),ivec2(0,1));
    // Seven candidates, eight lanes each; every lane sums a share of the window.
    ivec2 quads=ivec2(QW,CELLS/STRIDE/4u);
    uint k=lane%8u,part=lane/8u;
    ivec2 v=ivec2(0);
    if(k<5u){
        ivec2 q=clamp(unit/2+AROUND[k],ivec2(0),quads-1);
        v=unpackMv(a[ME_COARSE+uint(q.y)*QW+uint(q.x)])*2;
    }else if(k==6u){
        v=unpackMv(a[MV+cellIndex(uvec2(unit)*2u)]);
        v=(v+16)>>5;
    }
    if(k<7u){
        uint sum=0u;
        for(uint x=0u;x<2u;x++)sum+=sadWord(mSrc[part*2u+x],pyrWord(ref,0u,at+v+ivec2(x*4u,part)));
        atomicAdd(mCost[k],sum);
    }
    barrier();
    if(lane==0u){
        uint best=0xffffffffu,pick=0u;
        for(uint i=0u;i<7u;i++){uint c=mCost[i]*8u+(i==5u?0u:i==0u?1u:2u);if(c<best){best=c;pick=i;}}
        mBest=pick;

    }
    barrier();
    if(lane<25u)mCost[lane]=0u;
    if(lane==mBest)mVec[0]=packMv(v);
    barrier();
    if(lane==0u)mBest=0xffffffffu;
    ivec2 centre=unpackMv(mVec[0]);
    for(uint t=lane;t<200u;t+=GX){
        uint c=t/8u,row=t&7u,sum=0u;
        ivec2 d=centre+ivec2(c%5u,c/5u)-2;
        for(uint x=0u;x<2u;x++)sum+=sadWord(mSrc[row*2u+x],pyrWord(ref,0u,at+d+ivec2(x*4u,row)));
        atomicAdd(mCost[c],sum);
    }
    barrier();
    // Rank all candidates concurrently, preserving the raster tie break.
    if(lane<25u){
        ivec2 o=ivec2(lane%5u,lane/5u)-2;
        uint cost=mCost[lane]*4u+uint(abs(o.x)+abs(o.y));
        atomicMin(mBest,(cost<<5)|lane);
    }
    barrier();
    if(lane==0u){
        uint iBest=mBest&31u,sad=mCost[iBest];
        ivec2 pick=centre+ivec2(iBest%5u,iBest/5u)-2;
        uint mean=32u,flat_=0u;
        for(uint i=0u;i<16u;i++)mean+=(mSrc[i]&0xff00ffu)+((mSrc[i]>>8)&0xff00ffu);
        mean=((mean&65535u)+(mean>>16))>>6;
        for(uint i=0u;i<16u;i++)flat_+=sadWord(mSrc[i],mean*0x1010101u);
        atomicAdd(a[CTRL+C_SAD],sad);
        atomicAdd(a[CTRL+C_FLAT],flat_);
        a[ME_MIDDLE+gl_WorkGroupID.y*UW+gl_WorkGroupID.x]=packMv(pick*4);
    }
}

// Sixteen reference pixels to the right of "at", clamped to the coded picture.
uvec4 fetchFrom(uint f,uint pl,ivec2 at){
    ivec2 size=ivec2(CW,CH)*(pl==0u?8:4);
    at.y=clamp(at.y,0,size.y-1);
    uvec4 v;
    if(at.x>=0 && at.x+16<=size.x){
        uint w=pixelWord(f,pl,uint(at.x),uint(at.y)),s=8u*(uint(at.x)&3u);
        v=uvec4(a[w],a[w+1u],a[w+2u],a[w+3u]);
        if(s!=0u)v=(v>>s)|(uvec4(v.yzw,a[w+4u])<<(32u-s));
    }else for(int k=0;k<4;k++){
        v[k]=0u;
        for(int i=0;i<4;i++)v[k]|=uint(pixel(f,pl,uint(clamp(at.x+4*k+i,0,size.x-1)),uint(at.y)))<<(8*i);
    }
    return v;
}
uvec4 fetchWords(uint pl,ivec2 at){return fetchFrom(refFrame(),pl,at);}
// Full resolution, +-3 around the middle vector plus the zero vector. Stores
// the best vector and cost of the 16x16 block and of its four 8x8 blocks.
void integerSearch(){
    uint lane=gl_LocalInvocationID.x;
    // Opposite checkerboard colours never read one another within a dispatch.
    bool propagate=(TOOLS&128u)!=0u;
    uvec2 unit=gl_WorkGroupID.xy;
    if(propagate)unit.x=unit.x*2u+((unit.y^p.wave)&1u);
    if(unit.x*2u>=CW || unit.y*2u>=CH || !isInter())return;
    uint at=ME_MIDDLE+unit.y*UW+unit.x;
    ivec2 centre=unpackMv(a[at]),base=ivec2(unit)*16;
    ivec2 left=unit.x>0u?unpackMv(a[at-1u]):ivec2(0),above=unit.y>0u?unpackMv(a[at-UW]):ivec2(0);
    uint square=(propagate && p.wave==1u?5u:7u)-(FAST?2u:0u);
    uint grid=square*square,count=grid+(propagate?(p.wave==1u?6u:2u):1u);
    ivec2 extra[6];extra[0]=ivec2(0);
    if(propagate){
        extra[1]=(unpackMv(a[MV+cellIndex(unit*2u)])+4)>>3;
        if(p.wave==1u){
            uint full=ME_FULL+(unit.y*UW+unit.x)*FULL_WORDS;
            extra[2]=unit.x>0u?unpackMv(a[full-FULL_WORDS]):centre;
            extra[3]=unit.x*2u+2u<CW?unpackMv(a[full+FULL_WORDS]):centre;
            extra[4]=unit.y>0u?unpackMv(a[full-UW*FULL_WORDS]):centre;
            extra[5]=unit.y*2u+2u<CH?unpackMv(a[full+UW*FULL_WORDS]):centre;
            left=extra[2];above=extra[4];
        }
    }
    for(uint r=lane;r<22u;r+=GX){                  // six words a row: 22 pixels and two spare
        ivec2 p=base+centre-3+ivec2(0,r);
        uvec4 v=fetchWords(0u,p),w=fetchWords(0u,p+ivec2(16,0));
        for(uint k=0u;k<4u;k++)mRef[r*6u+k]=v[k];
        mRef[r*6u+4u]=w.x;mRef[r*6u+5u]=w.y;
    }
    for(uint i=lane;i<64u;i+=GX)mSrc[i]=a[pixelWord(F_SRC,0u,uint(base.x)+(i&3u)*4u,uint(base.y)+(i>>2))];
    for(uint i=lane;i<count*4u;i+=GX)mCost[i]=0u;
    barrier();
    for(uint t=lane;t<count*16u;t+=GX){                 // one row of one candidate
        uint c=t>>4,y=t&15u,x=c%square+3u-square/2u,s=8u*(x&3u),o=(c/square+3u-square/2u+y)*6u+(x>>2);
        uvec4 v;
        if(c<grid){
            v=uvec4(mRef[o],mRef[o+1u],mRef[o+2u],mRef[o+3u]);
            if(s!=0u)v=(v>>s)|(uvec4(v.yzw,mRef[o+4u])<<(32u-s));
        }else v=fetchWords(0u,base+ivec2(0,y)+extra[c-grid]);
        o=c*4u+(y>>3)*2u;
        atomicAdd(mCost[o],sadWord(mSrc[y*4u],v.x)+sadWord(mSrc[y*4u+1u],v.y));
        atomicAdd(mCost[o+1u],sadWord(mSrc[y*4u+2u],v.z)+sadWord(mSrc[y*4u+3u],v.w));
    }
    barrier();
    // Each lane ranks one vector. Six low bits retain the original
    // first-minimum tie break (at most 51 candidates).
    if(lane<5u)mPick[lane]=0xffffffffu;
    barrier();
    if(lane<count){
        ivec2 v=lane>=grid?extra[lane-grid]:centre+ivec2(lane%square,lane/square)-int(square/2u);
        uint rate=min(min(mvBits((v-left)*4),mvBits((v-above)*4)),mvBits(v*4));
        uint price=lambdaSAD(int(a[CTRL+C_DQ]))*rate,total=0u;
        for(uint j=0u;j<4u;j++){
            uint sum=mCost[lane*4u+j];total+=sum;
            atomicMin(mPick[j],((sum*256u+price)<<6)|lane);
        }
        atomicMin(mPick[4],((total*256u+price)<<6)|lane);
    }
    barrier();
    if(lane<5u){
        uint c=mPick[lane]&63u;
        ivec2 pick=c>=grid?extra[c-grid]:centre+ivec2(c%square,c/square)-int(square/2u);
        uint o=ME_FULL+(unit.y*UW+unit.x)*FULL_WORDS+(lane==4u?0u:2u+2u*lane);
        a[o]=packMv(pick);a[o+1u]=mPick[lane]>>10;
    }
}

// Bottom-up choice between 8x8, 16x16 and 32x32 for one 32x32 region.
void choosePartition(){
    uint lane=gl_LocalInvocationID.x;
    uvec2 cell=gl_WorkGroupID.xy*4u;
    if(cell.x>=CW || cell.y>=CH || !isInter())return;
    uint lambda=lambdaSAD(int(a[CTRL+C_DQ]))/16u;  // costs are in 1/16 SAD units
    // Per 16x16 quadrant: 0..3 choice (0 split, 1 whole), 4..7 cost, vectors in mVec.
    if(lane<4u){
        uvec2 c=cell+uvec2(lane&1u,lane>>1)*2u;
        mCost[lane]=0u;mCost[4u+lane]=0u;mVec[lane]=0u;
        if(c.x<CW && c.y<CH){
            uint o=ME_FULL+((c.y>>1)*UW+(c.x>>1))*FULL_WORDS,split=0u;
            for(uint k=0u;k<4u;k++)if(c.x+(k&1u)<CW && c.y+(k>>1)<CH)split+=a[o+3u+2u*k]+lambda*7u;
            bool whole=c.x+1u<CW && c.y+1u<CH && a[o+1u]+lambda*5u<=split;
            mCost[lane]=whole?1u:0u;
            mCost[4u+lane]=whole?a[o+1u]+lambda*5u:split;
            mVec[lane]=whole?a[o]:a[o+2u];
        }
    }
    if(lane>=8u && lane<12u)mCost[lane]=0u;
    barrier();
    bool fits=!FAST && cell.x+4u<=CW && cell.y+4u<=CH;
    if(fits)for(uint t=lane;t<128u*2u;t+=GX){
        uint k=t/64u,row=(t&63u)>>1,sum=0u,x0=(t&1u)*16u;
        ivec2 v=unpackMv(mVec[k]);
        ivec2 s=ivec2(cell*8u)+ivec2(x0,row);
        uvec4 r=fetchWords(0u,s+v);
        uint o=pixelWord(F_SRC,0u,uint(s.x),uint(s.y));
        for(uint x=0u;x<4u;x++)sum+=sadWord(a[o+x],r[x]);
        atomicAdd(mCost[8u+k],sum);
    }
    barrier();
    if(lane<16u){
        uvec2 c=cell+uvec2(lane&3u,lane>>2);
        if(c.x>=CW || c.y>=CH)return;
        uint total=mCost[4]+mCost[5]+mCost[6]+mCost[7],best=0xffffffffu,pick=0u;
        if(fits)for(uint k=0u;k<4u;k++){
            uint s=mCost[8u+k]*16u+lambda*(6u+mvBits(unpackMv(mVec[k])*4)/2u);
            if(s<best){best=s;pick=k;}
        }
        uint size,v,q=(lane>>3)*2u+((lane>>1)&1u);
        if(best<=total){size=2u;v=mVec[pick];}
        else if(mCost[q]==1u){size=1u;v=mVec[q];}
        else{
            size=0u;
            v=a[ME_FULL+((c.y>>1)*UW+(c.x>>1))*FULL_WORDS+2u+2u*((c.y&1u)*2u+(c.x&1u))];
        }
        a[BLK+cellIndex(c)]=size|BLK_INTER;
        a[MV+cellIndex(c)]=packMv(unpackMv(v)*8);
    }
}

// Half then quarter-pel refinement with the normative filter taps, per 32x32
// region. Every cell keeps the 14x14 reference pixels its candidates can touch;
// the cells of a block sum their costs. The search rounds to eight bits after
// each pass, so that four pixels fit a word.
const uint SP=STAGE==S_SUBPEL?1u:0u;
shared uint sWin[SP*896u+1u];                      // 16 cells x 14 rows x 4 words
shared uint sMid[SP*1344u+1u];                     // 16 cells x 3 column phases x 14 rows x 2 words
shared uint sCost[SP*64u+1u],sBest[SP*16u+1u];
shared uint sMv[SP*16u+1u],sRel[SP*16u+1u],sNext[SP*16u+1u],sWinner[SP*16u+1u],sOwner[SP*16u+1u],sSize[SP*16u+1u];
// The outer two of the eight taps are zero for every phase.
int tap(uint row,uint k){return bitfieldExtract(int(SUBPEL[row*2u+(k>>2)]),int(8u*(k&3u)),8);}
// Six taps over two pixels at once, 16 bits apart.
uint filterPair(uint p0,uint p1,uint p2,uint p3,uint p4,uint p5,int t[6]){
    int s=int(p0&0xff00ffu)*t[0]+int(p1&0xff00ffu)*t[1]+int(p2&0xff00ffu)*t[2]+int(p3&0xff00ffu)*t[3]+
        int(p4&0xff00ffu)*t[4]+int(p5&0xff00ffu)*t[5]+0x200020;
    int lo=bitfieldExtract(s,0,16),hi=(s-lo)>>16;
    return uint(clamp(lo>>6,0,255))|(uint(clamp(hi>>6,0,255))<<16);
}
uint filterWord(uint p[6],int t[6]){
    return filterPair(p[0],p[1],p[2],p[3],p[4],p[5],t)|
        (filterPair(p[0]>>8,p[1]>>8,p[2]>>8,p[3]>>8,p[4]>>8,p[5]>>8,t)<<8);
}
bool cellInside(uvec2 cc){return cc.x<CW && cc.y<CH;}
// Tests the eight neighbours at distance "step_": the straight ones, then the
// diagonals, which reuse the horizontally filtered columns.
void refineStep(uvec2 cell,int step_,uint lambda){
    uint lane=gl_LocalInvocationID.x;
    for(uint pass=0u;pass<(FAST?1u:2u);pass++){
        for(uint i=lane;i<64u;i+=GX)sCost[i]=0u;
        if(pass==0u)for(uint t=lane;t<672u;t+=GX){
            uint c=t/42u,ph=(t/14u)%3u,row=t%14u;
            if(sNext[sOwner[c]]==0u)continue;
            int x0=unpackMv(sRel[c]).x+(int(ph)-1)*step_,t6[6];
            uint i=c*56u+row*4u,f=uint(x0&7)*2u,o=(c*42u+ph*14u+row)*2u;
            uvec4 q=uvec4(sWin[i],sWin[i+1u],sWin[i+2u],sWin[i+3u]);
            if(x0>=0)q=(q>>8)|(uvec4(q.yzw,0u)<<24);  // byte 0 is now tap 1 of the first pixel
            if(f==0u){
                sMid[o]=(q.x>>16)|(q.y<<16);sMid[o+1u]=(q.y>>16)|(q.z<<16);
                continue;
            }
            for(uint k=0u;k<6u;k++)t6[k]=tap(f,k+1u);
            uint p4=q.y,p5=(q.y>>8)|(q.z<<24);
            sMid[o]=filterWord(uint[](q.x,(q.x>>8)|(q.y<<24),(q.x>>16)|(q.y<<16),(q.x>>24)|(q.y<<8),p4,p5),t6);
            sMid[o+1u]=filterWord(uint[](p4,p5,(q.y>>16)|(q.z<<16),(q.y>>24)|(q.z<<8),q.z,(q.z>>8)|(q.w<<24)),t6);
        }
        barrier();
        // Vertical pass and absolute differences, one row per task.
        for(uint t=lane;t<512u;t+=GX){
            uint c=t>>5,k=(t>>3)&3u,y=t&7u;
            if(sNext[sOwner[c]]==0u)continue;
            int vy=unpackMv(sRel[c]).y,t6[6];
            uint ph=pass==0u && k>=2u?1u:(k&1u)*2u;
            if(pass==1u || k>=2u)vy+=(pass==1u?k>=2u:k==3u)?step_:-step_;
            uint f=uint(vy&7)*2u,i=(c*42u+ph*14u+uint((vy>>3)+1)+y)*2u;
            uvec2 cc=cell+uvec2(c&3u,c>>2),r=uvec2(sMid[i+4u],sMid[i+5u]);
            if(f!=0u){
                for(uint j=0u;j<6u;j++)t6[j]=tap(f,j+1u);
                r.x=filterWord(uint[](sMid[i],sMid[i+2u],r.x,sMid[i+6u],sMid[i+8u],sMid[i+10u]),t6);
                r.y=filterWord(uint[](sMid[i+1u],sMid[i+3u],r.y,sMid[i+7u],sMid[i+9u],sMid[i+11u]),t6);
            }
            uint o=pixelWord(F_SRC,0u,cc.x*8u,cc.y*8u+y);
            atomicAdd(sCost[sOwner[c]*4u+k],sadWord(a[o],r.x)+sadWord(a[o+1u],r.y));
        }
        barrier();
        if(lane<16u && sOwner[lane]==lane && sNext[lane]!=0u){
            for(uint k=0u;k<4u;k++){
                uint cost=sCost[lane*4u+k]*256u+2u*lambda;
                if(cost>=sBest[lane])continue;
                sBest[lane]=cost;
                ivec2 d=pass==1u?ivec2(int(k&1u)*2-1,int(k&2u)-1):k<2u?ivec2(int(k)*2-1,0):ivec2(0,int(k)*2-5);
                sWinner[lane]=packMv(unpackMv(sRel[lane])+d*step_);
            }
        }
        barrier();
    }
    if(lane<16u)sRel[lane]=sWinner[sOwner[lane]];
    barrier();
}
// Straight half-pel neighbours never need a second interpolation pass.
// The regular half-phase is symmetric: [1,-7,38,38,-7,1].
uint halfPair(uint a0,uint a1,uint a2,uint a3,uint a4,uint a5){
    const uint mask=0xff00ffu;
    int v=int((a0&mask)+(a5&mask))-7*int((a1&mask)+(a4&mask))+38*int((a2&mask)+(a3&mask))+0x200020;
    int lo=bitfieldExtract(v,0,16);
    return uint(clamp(lo>>6,0,255))|(uint(clamp((v-lo)>>22,0,255))<<16);
}
uint halfWord(uint a0,uint a1,uint a2,uint a3,uint a4,uint a5){
    return halfPair(a0,a1,a2,a3,a4,a5)|(halfPair(a0>>8,a1>>8,a2>>8,a3>>8,a4>>8,a5>>8)<<8);
}
void refineHalf(uvec2 cell,uint lambda){
    uint lane=gl_LocalInvocationID.x;
    sCost[lane]=0u;
    barrier();
    for(uint t=lane;t<256u;t+=GX){
        uint c=t>>4,row=(t>>1)&7u,h=t&1u,b=sOwner[c];
        if(sNext[b]==0u)continue;
        uint base=c*56u+row*4u+h;
        uint p0=sWin[base+12u],p4=sWin[base+13u],p8=sWin[base+14u];
        uint p1=(p0>>8)|(p4<<24),p2=(p0>>16)|(p4<<16),p3=(p0>>24)|(p4<<8);
        uint p5=(p4>>8)|(p8<<24),p6=(p4>>16)|(p8<<16);
        uvec2 cc=cell+uvec2(c&3u,c>>2);
        uint source=a[pixelWord(F_SRC,0u,cc.x*8u,cc.y*8u+row)+h];
        atomicAdd(sCost[b*4u],sadWord(source,halfWord(p0,p1,p2,p3,p4,p5)));
        atomicAdd(sCost[b*4u+1u],sadWord(source,halfWord(p1,p2,p3,p4,p5,p6)));
        uint r[7];
        [[unroll]] for(uint j=0u;j<7u;j++)r[j]=(sWin[base+4u*j]>>24)|(sWin[base+4u*j+1u]<<8);
        atomicAdd(sCost[b*4u+2u],sadWord(source,halfWord(r[0],r[1],r[2],r[3],r[4],r[5])));
        atomicAdd(sCost[b*4u+3u],sadWord(source,halfWord(r[1],r[2],r[3],r[4],r[5],r[6])));
    }
    barrier();
    if(lane<16u && sNext[lane]!=0u){
        for(uint k=0u;k<4u;k++){
            uint cost=sCost[lane*4u+k]*256u+2u*lambda;
            if(cost>=sBest[lane])continue;
            sBest[lane]=cost;
            sWinner[lane]=packMv(k<2u?ivec2(int(k)*8-4,0):ivec2(0,int(k)*8-20));
        }
    }
    barrier();
    if(lane<16u)sRel[lane]=sWinner[sOwner[lane]];
}
void subpelSearch(){
    uint lane=gl_LocalInvocationID.x;
    uvec2 cell=gl_WorkGroupID.xy*4u;
    if(cell.x>=CW || cell.y>=CH || !isInter())return;
    if(lane<16u){
        uvec2 c=cell+uvec2(lane&3u,lane>>2);
        bool in_=cellInside(c);
        uint s=in_?blkSize(a[BLK+cellIndex(c)]):0u;
        sSize[lane]=s;
        sOwner[lane]=(((lane>>2)>>s)<<s)*4u+(((lane&3u)>>s)<<s);
        sMv[lane]=in_?a[MV+cellIndex(c)]:0u;
        sRel[lane]=0u;sWinner[lane]=0u;sBest[lane]=0u;
    }
    barrier();
    for(uint t=lane;t<224u;t+=GX){
        uint c=t/14u,row=t%14u;
        uvec2 cc=cell+uvec2(c&3u,c>>2);
        if(!cellInside(cc))continue;
        ivec2 at=ivec2(cc)*8+(unpackMv(sMv[c])>>3)+ivec2(-3,int(row)-3);
        uvec4 w=fetchWords(0u,at);
        for(uint k=0u;k<4u;k++)sWin[t*4u+k]=w[k];
        if(row>=3u && row<11u){
            uint o=pixelWord(F_SRC,0u,cc.x*8u,cc.y*8u+row-3u);
            uint p0=(w.x>>24)|(w.y<<8),p1=(w.y>>24)|(w.z<<8);
            atomicAdd(sBest[sOwner[c]],sadWord(a[o],p0)+sadWord(a[o+1u],p1));
        }
    }
    barrier();
    uint lambda=lambdaSAD(int(a[CTRL+C_DQ])),quiet=lambda>>4;
    for(int step_=4;step_>=(FAST?4:2);step_>>=1){
        // Blocks that already match closely keep their vector.
        if(lane<16u){
            if(step_==4)sBest[lane]*=256u;
            sNext[lane]=sOwner[lane]==lane && cellInside(cell+uvec2(lane&3u,lane>>2)) && sBest[lane]>(quiet*64u<<(2u*sSize[lane]))?1u:0u;
        }
        barrier();
        if(FAST)refineHalf(cell,lambda);else refineStep(cell,step_,lambda);
    }
    if(lane<16u)sMv[lane]=packMv(unpackMv(sMv[lane])+unpackMv(sRel[lane]));
    barrier();
    // Join four siblings that ended up with the same vector.
    if(lane<4u){
        uint o=(lane>>1)*8u+(lane&1u)*2u;
        uvec2 c=cell+uvec2(lane&1u,lane>>1)*2u;
        if(sSize[o]==0u && c.x+1u<CW && c.y+1u<CH && sMv[o]==sMv[o+1u] && sMv[o]==sMv[o+4u] && sMv[o]==sMv[o+5u]){
            sSize[o]=1u;sSize[o+1u]=1u;sSize[o+4u]=1u;sSize[o+5u]=1u;
        }
    }
    barrier();
    bool join=!FAST && cell.x+4u<=CW && cell.y+4u<=CH && sSize[0]==1u && sSize[2]==1u && sSize[8]==1u && sSize[10]==1u &&
        sMv[0]==sMv[2] && sMv[0]==sMv[8] && sMv[0]==sMv[10];
    if(lane<16u){
        uvec2 c=cell+uvec2(lane&3u,lane>>2);
        if(c.x<CW && c.y<CH){
            a[BLK+cellIndex(c)]=(join?2u:sSize[lane])|BLK_INTER;
            a[MV+cellIndex(c)]=sMv[lane];
        }
    }
}
