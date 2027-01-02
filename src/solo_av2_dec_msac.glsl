// One serial arithmetic state per tile. The range is normalized to 15
// fractional bits. 'code' measures distance from the low end of the interval.
shared uint dcdf[STAGE==S_RANGE?CDF_WORDS:1u];
// Stage a prefix cooperatively. Large tiles continue directly in the input.
const uint PREFIX_WORDS=1536u;
shared uint prefix[STAGE==S_RANGE?PREFIX_WORDS:1u];
uint cursor,limit,range_,code,error_,prefixBase;
// Move byte swapping and the partial final word out of the serial MSAC loop.
// cursor counts bits from the aligned word containing the start of the tile.
uint bigEndianWord(uint at){
    if(at*4u>=limit)return 0u;
    uint v=src[IN_PICTURE+at];
    uint n=min(limit-at*4u,4u);
    v=(v>>24)|((v>>8)&0xff00u)|((v<<8)&0xff0000u)|(v<<24);
    return v & (0xffffffffu<<((4u-n)*8u));
}
uint window,available;
uint take(uint n){
    // Consume half-words from pre-swapped input. At most 16 requested
    // bits, so the live suffix and one refill always fit in one register.
    if(available<n){
        uint i=cursor>>5;
        uint w=i<PREFIX_WORDS?prefix[i]:bigEndianWord(prefixBase+i);
        window=(window<<16)|((w>>(16u-(cursor&16u)))&65535u);
        available+=16u;cursor+=16u;
    }
    available-=n;
    return (window>>available)&((1u<<n)-1u);
}
uint bypass(uint n){
    if(n==1u){
        code=code*2u+take(1u);
        uint bit=uint(code>=range_);
        code-=bit*range_;
        return bit;
    }
    // Concatenated bypass symbols divide one enlarged interval into
    // equal subintervals. Keep the numerator within 32 bits.
    uint result=0u;
    while(n>0u){
        uint len=min(n,16u),v=(code<<len)|take(len),q=v/range_;
        code=v-q*range_;result=(result<<len)|q;n-=len;
    }
    return result;
}
const uint floors_[8]=uint[](0u,8u,0xb6u,0xc84u,0xda74u,0xeb863u,0xeca753u,0xeca8642u);
uint symbol(uint at,uint n){
    uint base=at>>1;
    uint pc=dcdf[base+(n>>1)]>>(16u*(n&1u)),count=pc&63u;
    uint rate=((pc>>(12u-(count>>4)*3u))&7u)+(n>2u?3u:2u);
    uint upper=range_,lower=0u,s=0u;
    // Operate on a pair of slots at once. Every distribution has an
    // aligned final pair containing the count, even when n is even.
    for(uint i=0u;i<n;i+=2u){
        uint idx=base+(i>>1),w=dcdf[idx];
        uvec2 f=uvec2(w&65535u,w>>16);
        uvec2 cut=((uvec2(floors_[n])>>uvec2(i*4u,i*4u+4u))&15u)*8u;
        uvec2 bound=(((range_>>8)*((f&~127u)+128u-cut))>>10)<<3;
        bvec2 below=greaterThanEqual(uvec2(code),range_-bound);
        if(i+1u==n){below.y=false;bound.y=0u;}
        if(i==s){
            upper=below.y?bound.y:below.x?bound.x:upper;
            lower=below.y?0u:below.x?bound.y:bound.x;
            s+=uint(below.x)+uint(below.y);
        }
        f=mix(f-(f>>rate),f+((32768u-f)>>rate),below);
        dcdf[idx]=f.x|((i+1u==n?pc+uint(count<32u):f.y)<<16);
    }
    if((n&1u)==0u && count<32u)dcdf[base+(n>>1)]++;
    code-=range_-upper;
    range_=upper-lower;
    uint d=15u-log2u(range_);
    code=(code<<d)|take(d);range_<<=d;
    return s;
}
// Binary contexts fit, including their adaptation state, in a single word.
uint flag(uint at){
    uint w=dcdf[at>>1],f=w&65535u,pc=w>>16,count=pc&63u;
    uint rate=((pc>>(12u-(count>>4)*3u))&7u)+2u;
    uint split=range_-((((range_>>8)*((f&~127u)+64u))>>10)<<3);
    bool one=code>=split;
    f=one?f+((32768u-f)>>rate):f-(f>>rate);
    dcdf[at>>1]=f|((pc+uint(count<32u))<<16);
    code-=one?split:0u;
    range_=one?range_-split:split;
    uint d=15u-log2u(range_);
    code=(code<<d)|take(d);range_<<=d;
    return uint(one);
}
// High-frequency magnitudes use a four-symbol alphabet. Compute the three
// boundaries independently and adapt all slots without read-modify-write loops.
uint magnitude4(uint at){
    uint a0=dcdf[at>>1],a1=dcdf[(at>>1)+1u],pc=a1>>16,count=pc&63u;
    uvec3 f=uvec3(a0&65535u,a0>>16,a1&65535u);
    uint rate=((pc>>(12u-(count>>4)*3u))&7u)+3u;
    uvec3 cuts=range_-((((range_>>8)*((f&~127u)+uvec3(96,64,32)))>>10)<<3);
    bvec3 ge=greaterThanEqual(uvec3(code),cuts);
    uint s=uint(ge.x)+uint(ge.y)+uint(ge.z);
    uint lo=ge.y?(ge.z?cuts.z:cuts.y):(ge.x?cuts.x:0u);
    uint hi=ge.y?(ge.z?range_:cuts.z):(ge.x?cuts.y:cuts.x);
    f=mix(f-(f>>rate),f+((32768u-f)>>rate),ge);
    dcdf[at>>1]=f.x|(f.y<<16);
    dcdf[(at>>1)+1u]=f.z|((pc+uint(count<32u))<<16);
    uint d=15u-log2u(hi-lo);
    code=((code-lo)<<d)|take(d);range_=(hi-lo)<<d;
    return s;
}
// Low-frequency luma uses five thresholds (floor nibbles 3,6,8,b,e).
uint magnitude6(uint at){
    uint w=at>>1,a0=dcdf[w],a1=dcdf[w+1u],a2=dcdf[w+2u],pc=a2>>16,count=pc&63u;
    uvec4 f=uvec4(a0&65535u,a0>>16,a1&65535u,a1>>16);
    uint rate=((pc>>(12u-(count>>4)*3u))&7u)+3u,g=a2&65535u;
    uvec4 cuts=range_-((((range_>>8)*((f&~127u)+uvec4(104,80,64,40)))>>10)<<3);
    uint last=range_-((((range_>>8)*((g&~127u)+16u))>>10)<<3);
    bvec4 ge=greaterThanEqual(uvec4(code),cuts);
    bool end=code>=last;
    uint s=uint(ge.x)+uint(ge.y)+uint(ge.z)+uint(ge.w)+uint(end);
    uint lo=ge.z?(ge.w?(end?last:cuts.w):cuts.z):(ge.y?cuts.y:ge.x?cuts.x:0u);
    uint hi=ge.z?(ge.w?(end?range_:last):cuts.w):(ge.y?cuts.z:ge.x?cuts.y:cuts.x);
    f=mix(f-(f>>rate),f+((32768u-f)>>rate),ge);
    g=end?g+((32768u-g)>>rate):g-(g>>rate);
    dcdf[w]=f.x|(f.y<<16);dcdf[w+1u]=f.z|(f.w<<16);
    dcdf[w+2u]=g|((pc+uint(count<32u))<<16);
    uint d=15u-log2u(hi-lo);
    code=((code-lo)<<d)|take(d);range_=(hi-lo)<<d;
    return s;
}
uint symbol3(uint at){
    uint w=at>>1,a0=dcdf[w],pc=dcdf[w+1u]&65535u,count=pc&63u;
    uvec2 f=uvec2(a0&65535u,a0>>16);
    uint rate=((pc>>(12u-(count>>4)*3u))&7u)+2u;
    uvec2 cuts=range_-((((range_>>8)*((f&~127u)+uvec2(80,40)))>>10)<<3);
    bvec2 ge=greaterThanEqual(uvec2(code),cuts);
    uint lo=ge.y?cuts.y:ge.x?cuts.x:0u;
    uint hi=ge.y?range_:ge.x?cuts.y:cuts.x;
    f=mix(f-(f>>rate),f+((32768u-f)>>rate),ge);
    dcdf[w]=f.x|(f.y<<16);dcdf[w+1u]=pc+uint(count<32u);
    uint d=15u-log2u(hi-lo);
    code=((code-lo)<<d)|take(d);range_=(hi-lo)<<d;
    return uint(ge.x)+uint(ge.y);
}
void requireBit(uint v,uint expected){if(v!=expected)error_|=1u;}
uint splitAt(uvec2 c,uint w,uint h,uvec4 t){
    return flag(C_PART_SPLIT+2u*(partitionContext(c,w,h,t)+4u*max(w,h)));
}
void directionAt(uvec2 c,uint w,uint h,uvec4 t,uint expected){
    uint kind=w==h?(w==3u?6u:w==2u?3u:0u):w>h?(w==3u?5u:2u):(h==3u?4u:1u);
    requireBit(flag(C_PART_DIR+2u*(partitionContext(c,w,h,t)+4u*kind)),expected);
}
uint readSize(uvec2 c,uvec4 t){
    for(uint l=3u;l>0u;l--){
        uvec2 o=(c>>l)<<l;
        uint h=1u<<(l-1u);
        if(c.x!=o.x || (c.y!=o.y && c.y!=o.y+h))continue;
        bool wide=o.x+h<CW,tall=o.y+h<CH,first=c.y==o.y;
        if(wide || !tall){
            if(first && tall){
                if(splitAt(c,l,l,t)==0u){
                    if(c.x+2u*h>CW || c.y+2u*h>CH)error_|=2u;
                    return l;
                }
                directionAt(c,l,l,t,0u);
            }
            bool lower=l<2u || c.y+h/2u<CH;
            if(wide && lower)requireBit(splitAt(c,l,l-1u,t),1u);
            if(wide && (lower || 2u*CH>2u*c.y+h/2u))directionAt(c,l,l-1u,t,1u);
        }else if(first){
            bool right=l<2u || c.x+h/2u<CW;
            if(right)requireBit(splitAt(c,l-1u,l,t),1u);
            if(right || 2u*CW>2u*c.x+h/2u)directionAt(c,l-1u,l,t,0u);
        }
    }
    requireBit(splitAt(c,0u,0u,t),0u);
    return 0u;
}
void readCcso(uvec2 c,uvec4 t){
    if(!USE_CCSO || ((c.x|c.y)&7u)!=0u)return;
    uint sb=(c.y>>3)*SBW+(c.x>>3),mask=a[C_CCSO_MASK],flags=0u;
    for(uint k=0u;k<2u;k++)if((mask&(1u<<k))!=0u){
        uint ctx=c.x==t.x?0u:(a[CCSO_MAP+sb-1u]>>k)&1u;
        flags|=flag(C_CCSO+4u*(k+1u)+2u*ctx)<<k;
    }
    a[CCSO_MAP+sb]=flags;
}
uint readIntra(uvec2 c,uint size,uvec4 t){
    readCcso(c,t);
    uint n=1u<<size;
    uint l=c.x>t.x?blkY(blockAt(c+uvec2(-1,n-1u))):0u;
    uint u=c.y>t.y?blkY(blockAt(c+uvec2(n-1u,-1))):0u;
    uint idx=magnitude4(C_INTRA_Y_SET);
    if(idx==0u){
        uint ctx=uint(l>=M_V)+uint(u>=M_V);
        idx=symbol(C_INTRA_Y_IDX0+8u*ctx,7u);
        if(idx==7u)idx+=symbol(C_INTRA_Y_IDX1+8u*ctx,5u);
    }else{requireBit(idx,1u);idx=13u+bypass(4u);}
    uint mode=idx;
    if(idx>=5u){
        mode=idx==directionIndex(false,l,u,n>1u)?M_V:M_H;
        requireBit(directionIndex(mode==M_H,l,u,n>1u),idx);
    }
    if(USE_CFL && flag(C_CFL+2u*cflContext(c,t))!=0u){
        requireBit(flag(C_CFL_TYPE),0u);
        uint signs=symbol(C_CFL_SIGN,7u)+1u,su=signs/3u,sv=signs%3u;
        int au=su==0u?0:int(symbol(C_CFL_ALPHA+8u*(3u*(su-1u)+sv),7u)+1u);
        int av=sv==0u?0:int(symbol(C_CFL_ALPHA+8u*(3u*(sv-1u)+su),7u)+1u);
        if(size>1u)error_|=4u;
        return size|(mode<<4)|(M_CFL<<8)|cflPack(su==1u?-au:au,sv==1u?-av:av);
    }
    uint uv=symbol(C_INTRA_UV_MODE+(mode>=M_V?8u:0u),7u);
    if(mode>=M_V)uv=uv==0u?mode:uv-1u;
    if(size>1u || (uv>M_PAETH && uv!=mode))error_|=4u;
    return size|(mode<<4)|(uv<<8);
}
ivec2 readDiff(){
    uint k=flag(C_SHELL_SET)!=0u?8u+symbol(C_SHELL_UPPER,N_SHELL_UPPER):symbol(C_SHELL_LOWER,N_SHELL_LOWER);
    uint off=0u;
    if(k<2u)off=flag(C_SHELL_OFFSET_LOW+2u*k);
    else if(k==2u){
        off=flag(C_SHELL_OFFSET_CL2);
        if(off!=0u)off+=bypass(1u);
        if(off==2u)off+=bypass(1u);
    }else for(uint i=0u;i<k;i++)off|=flag(C_SHELL_OFFSET_HI+2u*i)<<i;
    uint shell=off+(k==0u?0u:1u<<k),pair=0u;
    if(shell==0u)return ivec2(0);
    if(shell>=2u)pair=flag(C_COL_COMPONENT);
    if(pair==1u && shell>=4u)pair+=flag(C_COL_COMPONENT+2u);
    if(pair==2u && shell>=6u){
        uint lim=(shell>>1)-1u,b=log2u(lim),m=(2u<<b)-lim,v=bypass(b);
        if(v>=m)v=v*2u+bypass(1u)-m;
        pair+=v;
    }
    ivec2 v=ivec2(pair,shell-pair);
    if(pair*2u!=shell && flag(C_COL_INDEX+2u*min(k,3u))!=0u)v=v.yx;
    return v;
}
ivec2 readSigns(ivec2 v){
    if(v.y!=0 && bypass(1u)!=0u)v.y=-v.y;
    if(v.x!=0 && bypass(1u)!=0u)v.x=-v.x;
    return v;
}
// DRL zero usually resolves at the first spatial neighbour. That candidate
// cannot be displaced by later duplicate elimination or vector mixing.
ivec2 readCandidate(uvec2 c,uint n,uvec4 t,uint drl,uint ref){
    if(drl==0u){
        uvec2 l=uvec2(c.x-1u,c.y+n-1u),u=uvec2(c.x+n-1u,c.y-1u);
        bool left=c.x>t.x && (blockAt(l)&REF_MASK)==ref;
        if(left || (c.y>t.y && (blockAt(u)&REF_MASK)==ref && (c.x==t.x || (blockAt(l)&BLK_COMP)==0u))){
            ivec2 lo=-(ivec2(c)*2+int(n)*2+4)*32,hi=((ivec2(CW,CH)-ivec2(c))*2+4)*32;
            return clamp(unpackMv(motionAt(left?l:u)),lo,hi);
        }
    }
    buildCandidates(c,n,t,ref&BLK_GOLD);
    return cand[drl];
}
uint readMode(uvec2 c,uint size,uvec4 t,out uint mv,out uint mv2,out uint pred){
    mv2=0u;
    pred=0u;
    uint n=1u<<size;
    mv=0u;
    if(!isInter())return readIntra(c,size,t);
    uvec2 nb=neighbours(c,n,t);
    uint intra=c==t.xy?0u:uint((nb.x&BLK_INTER)==0u)+uint((nb.y&BLK_INTER)==0u);
    if(flag(C_INTRA+2u*(intra==2u?3u:intra))==0u)return readIntra(c,size,t);
    uint skip=uint((nb.x&BLK_SKIP)!=0u)+uint((nb.y&BLK_SKIP)!=0u);
    uint b=size|BLK_INTER|(flag(C_SKIP_TXFM+2u*skip)*BLK_SKIP);
    readCcso(c,t);
    if(twoRefs()){
        if((p.fps&65536u)!=0u && flag(C_COMP+2u*compoundContext(nb,c==t.xy))!=0u)b|=BLK_COMP;
        else{
            uint vote=uint(clamp(1+refVote(nb.x)+refVote(nb.y),0,2));
            if(flag(C_SINGLE_REF+2u*vote)==0u)b|=BLK_GOLD;
        }
    }
    uint ref=b&REF_MASK,top=0u,left=0u;
    if(c.y>t.y)top=matchMode(c-uvec2(0,1),ref)|matchMode(uvec2(c.x+n-1u,c.y-1u),ref);
    if(c.x>t.x)left=matchMode(c-uvec2(1,0),ref)|matchMode(uvec2(c.x-1u,c.y+n-1u),ref);
    uint ctx=(top&1u)+(left&1u)+((top|left)&2u);
    if(size==3u && (b&BLK_SKIP)==0u)error_|=8u;
    if((b&BLK_COMP)!=0u){
        requireBit(flag(C_COMP_MODE_JOINT+2u),0u);
        uint m=symbol(C_COMP_MODE+8u*ctx,4u);
        if(m==2u)error_|=8u;
        pred=m==4u?3u:m==1u?2u:0u;
        if(!CACHE_TILE)a[PRED+cellIndex(c)]=pred;
        if(m==3u)return b;
        requireBit(flag(C_DRL_IDX+2u*ctx),0u);
        if(m!=4u)requireBit(flag(C_DRL_IDX+2u*ctx),0u);
        buildCandidates(c,n,t,BLK_COMP);
        ivec2 d0=ivec2(0),d1=ivec2(0);
        if(m==4u)d0=readDiff();
        if(m!=0u)d1=readDiff();
        mv=packMv((m==4u?pairLast:firstLast)+2*readSigns(d0));
        mv2=packMv((m==4u?pairGold:firstGold)+2*readSigns(d1));
        return b;
    }
    uint mode=symbol3(C_INTER_MODE+4u*ctx);
    pred=mode;
    if(!CACHE_TILE)a[PRED+cellIndex(c)]=mode;
    if(mode!=P_GLOBAL){
        uint drl=0u;
        while(drl<MAX_DRL && flag(C_DRL_IDX+2u*(drl*5u+ctx))!=0u)drl++;
        ivec2 v=readCandidate(c,n,t,drl,ref);
        if(mode==P_NEW)v+=2*readSigns(readDiff());
        mv=packMv(v);
    }
    return b;
}
