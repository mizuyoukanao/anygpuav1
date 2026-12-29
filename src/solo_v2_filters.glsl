// Adapted from deblock.comp and cdef.comp. After motion compensation
// the half-resolution pyramid and old reference become filter scratch.
// All reads within a pass use the immutable output of the preceding pass.
uint lfLevel(uint plane){
    uint level=uint(max(0,int(qp())-40))*32/215;
    if(phase10())level=level*7/8;
    // Experiment bits 6/7: weaker (*3/4) or stronger (*5/4) deblocking.
    if((featureFlags2&64u)!=0)level=level*3/4;
    if((featureFlags2&128u)!=0)level=level*5/4;
    return plane==0?(balanced()?level*3/2:level):level*3/4;
}
uint strengthCode(bool uv){
    // A cropped final CDEF unit has no complete 8x8 direction grid.
    if((p.limit>>8)!=0)return 0;
    uint q=qp();
    // Primary-only CDEF. Reserve chroma filtering for coarse quantizers.
    uint pri=uv?uint(max(0,int(q)-175))/20:uint(max(0,int(q)-65))/16;
    return pri<<2;
}
uint damping(){return 3+(qp()>>6);}
shared int values[stageID==10 || stageID==11?64*17:1],outVals[stageID==10 || stageID==11?64*17:1];
#ifdef SOLO_EXT_FMT
int sat(int x){return clamp(x,-(128<<DEPTH_SHIFT),(128<<DEPTH_SHIFT)-1);}
int intensity(int i){return clamp(i,0,MAX_PX);}
#else
int sat(int x){return clamp(x,-128,127);}
int intensity(int i){return clamp(i,0,255);}
#endif
void flatEdge(int center,int r){
    int low=center-1-r,high=center+r;
    int total=(r+1)*values[low];
    [[unroll]] for(int i=1;i<=6;i++)if(i<=r)total+=values[low+i];
    [[unroll]] for(int i=1;i<=12;i++)if(i<=2*r){
        int j=low+i;
        total+=values[min(j+r,high)]-values[max(j-r-1,low)];
        int v=total+values[j];
        if(r!=3)v+=values[j-1]+values[j+1];
        outVals[j]=(v+(r==6?8:4))>>(r==6?4:3);
    }
}
void filterEdge(int center,uint mode){
    uint level=mode&63u;
    if(level==0)return;
    uint length=mode>>6;
    int limit=int(level),blimit=3*limit+4,hev=limit>>4;
#ifdef SOLO_EXT_FMT
    limit<<=DEPTH_SHIFT;blimit<<=DEPTH_SHIFT;hev<<=DEPTH_SHIFT;
#define FLAT_LIMIT (1<<DEPTH_SHIFT)
#else
#define FLAT_LIMIT 1
#endif
    int p0=values[center-1],q0=values[center],p1=values[center-2],q1=values[center+1];
    int diff=max(abs(p1-p0),abs(q1-q0));
    if(diff>limit || 2*abs(p0-q0)+abs(p1-q1)/2>blimit)return;
    bool isFlat=length!=0 && diff<=FLAT_LIMIT;
    // 6 uses 3 pixels per side, 8 and 14 use 4 for filter_mask.
    for(int i=2;i<(length==0?2:length==1?3:4);i++){
        int before=values[center-1-i],after=values[center+i];
        if(max(abs(before-values[center-i]),abs(after-values[center+i-1]))>limit)return;
        if(max(abs(before-p0),abs(after-q0))>FLAT_LIMIT)isFlat=false;
    }
    if(!isFlat){
        bool high=diff>hev;
        int d=sat((high?sat(p1-q1):0)+3*(q0-p0));
        int q=sat(d+4)>>3,b=sat(d+3)>>3;
        outVals[center-1]=intensity(p0+b);outVals[center]=intensity(q0-q);
        if(!high){
            int halfAdjustment=(q+1)>>1;
            outVals[center-2]=intensity(p1+halfAdjustment);outVals[center+1]=intensity(q1-halfAdjustment);
        }
        return;
    }
    if(length==3)for(int k=4;k<7;k++)
        if(max(abs(values[center-1-k]-p0),abs(values[center+k]-q0))>FLAT_LIMIT)length=2;
    // AV1 flat kernels: replicated extremes, one extra centre weight
    // in the 7-tap kernel and three in the 5- and 13-tap kernels.
    if(length==1)flatEdge(center,2);
    else if(length==2)flatEdge(center,3);
    else flatEdge(center,6);
}


shared uint edgeCtrl[stageID==10?18:1];
uint edgeMode(uint x,uint y,bool horizontal,uint plane){
#ifdef SOLO_EXT_FMT
    uint shift=3-(horizontal?sy(plane):sx(plane));
#else
    uint shift=plane==0?3:2;
#endif
    uint coord=horizontal?y:x;
    if(coord==0 || (coord&((1u<<shift)-1))!=0)return 0;
#ifdef SOLO_EXT_FMT
    uvec2 b=uvec2(x,y)>>(uvec2(3)-uvec2(sx(plane),sy(plane)));
#else
    uvec2 b=uvec2(x,y)>>shift;
#endif
    uint here=cell(b),n=a[SHAPE+here];
    // One transform per coded prediction block. Merged inter skips
    // have no internal prediction edges and therefore no internal LF.
    if(((coord>>shift)&(n-1))!=0)return 0;
    uint other=cell(b-(horizontal?uvec2(0,1):uvec2(1,0)));
    uint size=min(n,a[SHAPE+other])<<shift;
    uint kind=plane!=0?(size==4?0:1):size==8?2:3;
    return (kind<<6)|lfLevel(plane);
}
#ifdef SOLO_EXT_FMT
// Each boundary owns half of each adjacent cell. A side with a 16+
// transform owns eight luma pixels, a split owns four. Include inactive
// boundaries in the copy, so every pixel is written exactly once.
void deblock(uint lane){
    if(p.stage==100)return;
    bool horizontal=stageID==11;
    uint pl=gl_WorkGroupID.z,w=p.w>>sx(pl),rows=p.height>>sy(pl);
    uint across=gl_WorkGroupID.y*64+lane;
    if(across>=(horizontal?w:rows))return;
    uint length=horizontal?rows:w,step=8>>(horizontal?sy(pl):sx(pl));
    uint from=horizontal?nativeScratch:nativeCurrent(),to=horizontal?nativePrevious():nativeScratch;
    uint base=planeBase(pl)+(horizontal?across:across*w),stride=horizontal?w:1;
    for(uint k=0;k<2;k++){
        uint c=(gl_WorkGroupID.x*2+k)*step;
        if(c>length)continue;
        uint x=horizontal?across:min(c,w-1),y=horizontal?min(c,rows-1):across;
        uvec2 b=uvec2(x,y)>>(uvec2(3)-uvec2(sx(pl),sy(pl)));
        bool after=c<length && a[SHAPE+cell(b)]==1;
        if(c>0 && c<length)b-=horizontal?uvec2(0,1):uvec2(1,0);
        bool before=c>0 && a[SHAPE+cell(b)]==1;
        if(k!=0 && !before && !after)continue;
        int l=c==0?0:int(before?step/2:step),r=c==length?0:int(after?step/2:step);
        int center=int(lane*17+8);
        for(int j=-l;j<r;j++){
            int v=int(a[from+base+(c+j)*stride]);
            values[center+j]=v;outVals[center+j]=v;
        }
        if(c>0 && c<length)filterEdge(center,edgeMode(x,y,horizontal,pl));
        for(int j=-l;j<r;j++)a[to+base+(c+j)*stride]=uint(outVals[center+j]);
    }
}
#else
// A partial final row has 8-wide Y and 4-wide UV prediction units.
// Duplicate the halo edge to keep adjacent packed chroma writes disjoint.
void shortRow(uint lane,uint plane,uint w,uint height){
    bool horizontal=false;
    uint base=32*gl_WorkGroupID.x,line=height-(8>>uint(plane!=0));
    uint length=w,lines=height;
    if(base>=length)return;
    uint off=planeBase(plane)/4;
    uint from=current()+off,to=HALF+off;
    // One packed load per four adjacent columns, including the halo.
    for(uint j=lane;j<96;j+=64){
        uint u=horizontal?j/2:4*(j%12),v=horizontal?4*(j%2):j/12;
        uint x=horizontal?line+v:base+u-8,y=horizontal?base+u-8:line+v;
        uint word=(x<w && y<height)?a[from+(y*w+x)/4]:0;
        for(uint b=0;b<4;b++){
            uint z=48*v+u+b*(horizontal?48:1);
            int value=int((word>>(8*b))&255u);
            values[z]=value;outVals[z]=value;
        }
    }
    if(lane<18){
        uint u=(lane%9)*4,v=(lane/9)*4;
        uint x=horizontal?line+v:base+u,y=horizontal?base+u:line+v;
        uint edge=0;
        if(x<w && y<height){
            edge=edgeMode(x,y,horizontal,plane);
        }
        edgeCtrl[lane]=edge;
    }
    barrier();
    // At a TU boundary the two filter radii fit the smaller transform.
    // Distinct edges therefore modify disjoint samples, including 4x4.
    for(uint i=lane;i<72;i+=64){
        uint u=(i%9)*4,v=i/9;
        if(base+u!=0 && base+u<length && line+v<lines){
            filterEdge(int(48*v+8+u),edgeCtrl[(v/4)*9+i%9]);
        }
    }
    barrier();
    uint u=horizontal?lane/2:4*(lane%8),v=horizontal?4*(lane%2):lane/8;
    uint x=horizontal?line+v:base+u,y=horizontal?base+u:line+v;
    if(x<w && y<height){
        uint word=0;
        for(uint b=0;b<4;b++){
            uint z=48*v+8+u+b*(horizontal?48:1);
            word|=uint(outVals[z])<<(8*b);
        }
        a[to+(y*w+x)/4]=word;
    }
}
// The main pass owns all 16/8-pixel boundaries, even on mixed strips.
// Only accepted split jobs can have an interior edge. Reuse their indirect
// list and read the immutable input. For chroma a packed word can also
// contain two samples already written by the main pass, so mask the store.
void interiorEdge(uint lane,bool horizontal){
    uint plane=gl_WorkGroupID.y;
    if(plane>=3)return;
    uvec2 b=job(a[CHILD_JOBS+gl_WorkGroupID.x]);
    if(a[SHAPE+cell(b)]!=1)return;
    uint uv=uint(plane!=0),w=p.w>>uv,n=16>>uv,r=4>>uv;
    uint off=(planeBase(plane)+(b.y*w+b.x)*(8>>uv))/4;
    uint from=(horizontal?HALF:current())+off,to=(horizontal?(hiddenFrame()?current():previous()):HALF)+off;
    uint x=4*(lane%(n/4)),y=lane/(n/4);
    uint pos=(y*w+x)/4;
    if(y<n){
        uint word=a[from+pos];
        for(uint i=0;i<4;i++){
            uint j=horizontal?(x+i)*17+y:y*17+x+i;
            values[j]=outVals[j]=int((word>>(i*8))&255);
        }
    }
    barrier();
    if(lane<n)filterEdge(int(17*lane+n/2),((uv==0?2u:0u)<<6)|lfLevel(plane));
    barrier();
    if(y<n){
        uint mask=0,word=0;
        for(uint i=0;i<4;i++){
            uint j=horizontal?(x+i)*17+y:y*17+x+i,dist=horizontal?y:x+i;
            if(dist>=n/2-r && dist<n/2+r){
                mask|=255u<<(8*i);
                word|=uint(outVals[j])<<(8*i);
            }
        }
        if(mask!=0)a[to+pos]=(a[to+pos]&~mask)|word;
    }
}
// Each group owns the samples on both sides of one edge. No halo
// duplication on the common path. Even a 14-tap filter fits in 16 samples.
void deblock(uint lane){
    uint plane=gl_WorkGroupID.z,uv=uint(plane!=0),w=p.w>>uv,height=p.height>>uv;
    bool horizontal=stageID==11;
    if(p.stage==100){interiorEdge(lane,horizontal);return;}
    uint span=16>>uv,rows=64,center=gl_WorkGroupID.x*span,line=gl_WorkGroupID.y*rows;
    uint length=horizontal?height:w,across=horizontal?w:height;
    if(!horizontal && (p.height&8)!=0){
        across-=8>>uv;
        if(gl_WorkGroupID.y==(across+rows-1)/rows){
            shortRow(lane,plane,w,height);
            return;
        }
    }
    if(center>=length+span/2 || line>=across)return;
    uint from=horizontal?HALF:current(),to=horizontal?(hiddenFrame()?current():previous()):HALF;
    uint off=planeBase(plane)/4,level=lfLevel(plane);
    bool activeEdge=level!=0 && center!=0 && center<length;
    // One extra element per line avoids power-of-two LDS bank conflicts.
    uint pitch=span+1;
    for(uint j=lane;j<16*span;j+=64){
        uint u=horizontal?j/16:4*(j%(span/4));
        uint v=horizontal?4*(j%16):j/(span/4);
        uint along=center+u-span/2;
        uint x=horizontal?line+v:along,y=horizontal?along:line+v;
        if(along>=length || line+v>=across)continue;
        uint pos=off+(y*w+x)/4,word=a[from+pos];
        if(!activeEdge){a[to+pos]=word;continue;}
        [[unroll]] for(uint k=0;k<4;k++){
            uint z=v*pitch+u+k*(horizontal?pitch:1);
            values[z]=int((word>>(8*k))&255);outVals[z]=values[z];
        }
    }
    if(!activeEdge)return;
    barrier();
    if(line+lane<across){
        uint control=edgeMode(horizontal?line+lane:center,horizontal?center:line+lane,horizontal,plane);
        if(control!=0)filterEdge(int(lane*pitch+span/2),control);
    }
    barrier();
    for(uint j=lane;j<16*span;j+=64){
        uint u=horizontal?j/16:4*(j%(span/4));
        uint v=horizontal?4*(j%16):j/(span/4);
        if(line+v>=across)continue;
        uint along=center+u-span/2;
        uint x=horizontal?line+v:along,y=horizontal?along:line+v;
        uint result=0;
        [[unroll]] for(uint k=0;k<4;k++)
            result|=uint(outVals[v*pitch+u+k*(horizontal?pitch:1)])<<(8*k);
        a[to+off+(y*w+x)/4]=result;
    }
}
#endif
// Two extra whole columns on each side keep the source loads aligned.
// Out-of-frame neighbours are marked with a sentinel.
shared int taps[stageID==12?16*12+2*12*8:1];
shared int lineCosts[stageID==12?64:1];
shared int costs[8];
shared int direction,variance;

shared uint pixels[stageID==12?96:1];
const int divTable[9]=int[9](0,840,420,280,210,168,140,120,105);
// Packed signed offsets (+2 bias) avoid private dynamically indexed tables.
ivec2 cdefOffset(int d,int k){
    uint a=k==0?0x22233333U:0x12344444U,b=k==0?0x33332221U:0x44443210U;
    return ivec2((a>>(4*d))&15,(b>>(4*d))&15)-2;
}
void loadPatch(uint t,uvec2 loc,bool uv){
    uint plane=uv?1+t/24:0;
    uint j=uv?t%24:t,pitch=uv?12:16,base=uv?192+96*(plane-1):0;
    uint w=p.w>>uint(uv),height=p.height>>uint(uv);
    uint x=loc.x*(uv?4:8)+4*(j%(pitch/4))-4;
    uint y=loc.y*(uv?4:8)+j/(pitch/4)-2;
    bool valid=x<w && y<height;
    uint word=valid?a[(hiddenFrame()?current():previous())+(planeBase(plane)+y*w+x)/4]:0;
    [[unroll]] for(uint k=0;k<4;k++)taps[base+4*j+k]=valid?int((word>>(8*k))&255):-1;
}
// Each lane covers a line and its wrapped continuation. For each of
// the eight directions, the eight lanes together use all 64 samples.
void findDirection(){
    int lane=int(gl_LocalInvocationIndex),line=lane&7;
    for(int k=lane;k<64;k+=int(gl_WorkGroupSize.x)){
    int dir=k>>3;
    int first=0,second=0,len=0;
    [[unroll]] for(int j=0;j<8;j++){
        int sub=(dir&1)!=0?j/2:dir==0 || dir==4?j:0;
        int u=(dir==3 || dir==4 || dir==5)?7-j:j;
        int v=(line-sub)&7;
#ifdef SOLO_EXT_FMT
        int value=(taps[36+(dir>=5?u*16+v:v*16+u)]>>DEPTH_SHIFT)-128;
#else
        int value=taps[36+(dir>=5?u*16+v:v*16+u)]-128;
#endif
        if(line>=sub){first+=value;len++;}
        else second+=value;
    }
    lineCosts[k]=(first*first)*divTable[len]+(second*second)*divTable[8-len];
    }
    barrier();
    if(lane<8){
        int total=0;
        [[unroll]] for(int i=0;i<8;i++)total+=lineCosts[lane*8+i];
        costs[lane]=total;
    }
    barrier();
    if(lane==0){
        int best=0;
        [[unroll]] for(int i=1;i<8;i++)if(costs[i]>costs[best])best=i;
        direction=best;
        variance=(costs[best]-costs[(best+4)&7])>>10;
    }
    barrier();
}
int constrained(int diff,int strength,int shift){
    int m=abs(diff);
    return sign(diff)*min(m,max(0,strength-(m>>shift)));
}
uint filtered(int at,int pitch,uint strength,bool chroma){
    int center=taps[at];
    if(strength==0)return uint(center);
    int pri=int(strength>>2),dir=direction;
#ifdef SOLO_EXT_FMT
    pri<<=DEPTH_SHIFT;
    if(chroma && SSX!=SSY){
        const int remap[8]=int[](7,0,2,4,5,6,6,6);
        dir=remap[dir];
    }
#endif
    if(!chroma){
        int f=clamp(findMSB(variance>>6),0,12);
        pri=variance==0?0:(pri*(4+f)+8)>>4;
    }
    int damping=int(damping())-int(chroma);
#ifdef SOLO_EXT_FMT
    damping+=int(DEPTH_SHIFT);
#endif
    int sp=max(0,damping-findMSB(pri));
    int sum=0;
    [[unroll]] for(int k=0;k<2;k++){
        ivec2 delta=cdefOffset(dir,k);
#ifdef SOLO_EXT_FMT
        int coeff=((pri>>DEPTH_SHIFT)&1)!=0?3:4-2*k;
#else
        int coeff=(pri&1)!=0?3:4-2*k;
#endif
        [[unroll]] for(int side=-1;side<=1;side+=2){
            int v=taps[at+side*(delta.x+delta.y*pitch)];
            if(v<0)continue;
            sum+=coeff*constrained(v-center,pri,sp);
        }
    }
    // Primary weights sum to 12/16. Constraining cannot move the
    // rounded result outside the input range.
    return uint(center+((sum+8-int(sum<0))>>4));
}
uint packed(uint lane){
    uint first=lane*4;
    return pixels[first]|(pixels[first+1]<<8)|(pixels[first+2]<<16)|(pixels[first+3]<<24);
}

#ifdef SOLO_EXT_FMT
void cdef(uint i,uint t){
    uvec2 loc=uvec2(i%(p.w/8),i/(p.w/8));
    bool applyFilter=a[EOB+leaf(loc)]!=0 && strengthCode(false)!=0;
    for(uint pl=0;pl<3;pl++){
        uint w=p.w>>sx(pl),height=p.height>>sy(pl),bw=8>>sx(pl),bh=8>>sy(pl);
        uint x=loc.x*bw,y=loc.y*bh,base=planeBase(pl);
        uint strength=strengthCode(pl!=0);
        bool enabled=applyFilter && strength!=0;
        if(enabled){
            for(uint j=t;j<192;j+=gl_WorkGroupSize.x){
                uint xx=x+j%16-4,yy=y+j/16-2;
                taps[j]=xx<w && yy<height?int(a[nativePrevious()+base+yy*w+xx]):-1;
            }
            barrier();
            if(pl==0)findDirection();
        }
        for(uint j=t;j<bw*bh;j+=gl_WorkGroupSize.x){
            uint pos=base+(y+j/bw)*w+x+j%bw;
            uint value=enabled?filtered(36+int((j/bw)*16+j%bw),16,strength,pl!=0):a[nativePrevious()+pos];
            pixels[j]=value;
            a[nativeCurrent()+pos]=value;
            if(refreshGolden())a[nativeGolden+pos]=value;
        }
        barrier();
        if(t<bw*bh/4){
            uint j=4*t,pos=base+(y+j/bw)*w+x+j%bw;
            uint word=0;
            for(uint k=0;k<4;k++)word|=(pixels[j+k]>>DEPTH_SHIFT)<<(8*k);
            if(pl==0){
                a[current()+pos/4]=word;
                if(refreshGolden())a[GOLDEN+pos/4]=word;
            }
            if(p.trace!=0){
                if(DEPTH_SHIFT==0)h[RECON+pos/4]=word;
                else{
                    h[RECON+pos/2]=pixels[j]|(pixels[j+1]<<16);
                    h[RECON+pos/2+1]=pixels[j+2]|(pixels[j+3]<<16);
                }
            }
        }
        barrier();
    }
}
#else
void cdef(uint i,uint t){
    uvec2 loc=uvec2(i%(p.w/8),i/(p.w/8));
    bool applyFilter=a[EOB+leaf(loc)]!=0 && strengthCode(false)!=0;
    bool filterUV=applyFilter && strengthCode(true)!=0;
    if(applyFilter){
        for(uint j=t;j<48;j+=gl_WorkGroupSize.x){
            loadPatch(j,loc,false);
            if(filterUV)loadPatch(j,loc,true);
        }
        barrier();
        findDirection();
        if(gl_WorkGroupSize.x>=64u){
            pixels[t]=filtered(36+int((t>>3)*16+(t&7)),16,strengthCode(false),false);
            if(filterUV && t<32u){
                int at=192+28+int((t>>4)*96+((t>>2)&3)*12+(t&3));
                pixels[64+t]=filtered(at,12,strengthCode(true),true);
            }
        }else{
            pixels[t]=filtered(36+int((t>>3)*16+(t&7)),16,strengthCode(false),false);
            pixels[t+32]=filtered(100+int((t>>3)*16+(t&7)),16,strengthCode(false),false);
            if(filterUV){
                int at=192+28+int((t>>4)*96+((t>>2)&3)*12+(t&3));
                pixels[64+t]=filtered(at,12,strengthCode(true),true);
            }
        }
        barrier();
    }
    if(t<24){
        uint plane=t<16?0:1+((t-16)>>2),shift=uint(plane!=0);
        uint row=t<16?t>>1:t&3,dx=t<16?t&1:0;
        uint x=(loc.x<<(1-shift))+dx,y=(loc.y<<(3-shift))+row;
        uint pos=planeBase(plane)/4+y*(p.w>>(2+shift))+x;
        uint value=(t<16?applyFilter:filterUV)?packed(t):a[(hiddenFrame()?current():previous())+pos];
        // The hidden alt-ref filters in place (source is current) and only
        // its GOLDEN copy survives; nothing reads this frame's current plane.
        if(!hiddenFrame())a[current()+pos]=value;
        if(refreshGolden())a[GOLDEN+pos]=value;
        if(p.trace!=0)h[RECON+pos]=value;
    }
}
#endif
