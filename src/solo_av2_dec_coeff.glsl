// Coded magnitude and sign passes use the same reverse diagonal walk.
// The workgroup-local scratch is addressed by scan index, so neighbours
// beyond EOB need no initialization, even on a new block.
shared uint mag[STAGE==S_RANGE?1024u:1u],nonzero[STAGE==S_RANGE?1024u:1u];
uint readRemainder(inout uint avg){
    uint m=log2u(clamp(avg,2u,64u)),cap=min(m+4u,6u),q=0u;
    while(q<cap && bypass(1u)==0u)q++;
    uint v=q<<m;
    if(q<cap)v+=bypass(m);
    else{
        uint k=m+1u,len=k;
        while(len<20u && bypass(1u)==0u)len++;
        v+=(1u<<len)-(1u<<k)+bypass(len);
    }
    avg=(avg+v)>>1;
    return v;
}
void readPlane(uvec2 c,uint b,uvec4 tile,uint pl,inout uint word){
    uint size=blkSize(b),cells=1u<<size,tx=size+uint(pl==0u);
    int n=4<<tx;
    bool inter=(b&BLK_INTER)!=0u,hasTop=c.y>tile.y,hasLeft=c.x>tile.x;
    uint sctx=0u;
    if(pl!=0u)sctx=(hasTop?edgeCoded(pl,c,cells,true):0u)+(hasLeft?edgeCoded(pl,c,cells,false):0u);
    uint skip=pl==2u?C_SKIP_V+2u*(sctx+(((word>>11)&511u)!=0u?6u:0u)):
        C_SKIP+2u*((inter?50u:0u)+tx*10u+sctx+(pl==1u?6u:0u));
    if(flag(skip)!=0u)return;
    uint top=tx==0u?4u:tx==1u?6u:7u,ectx=pl!=0u?2u:inter?1u:0u;
    uint at=tx==0u?C_EOB_BIN_16:tx==1u?C_EOB_BIN_64:tx==2u?C_EOB_BIN_256:C_EOB_BIN_1024;
    uint bin=symbol(at+8u*ectx,top);
    if(bin==7u)bin+=bypass(tx-1u);
    int eob=int(bin);
    if(bin>1u){
        uint k=bin-2u,hi=flag(C_EOB_HI_BIT);
        eob=int(((2u+hi)<<k)|bypass(k));
    }
    word|=uint(eob+1)<<(pl==0u?0u:pl==1u?11u:20u);
    if(inter && pl==0u){
        uint xy=(uint(eob)>>(tx+2u))+(uint(eob)&uint(n-1));
        uint tctx=xy<2u?1u:xy>uint(2*n-4)?2u:0u;
        if(flag(C_TXTP_INTER_DCT_IDTX+2u*(tctx*4u+tx))==0u)word|=EOB_IDTX;
    }
    int d=0,low=pl==0u?10:1;
    while((d<n?(d+1)*(d+2)/2:n*n-(2*n-2-d)*(2*n-1-d)/2)<=eob)d++;
    int start=d<n?d*(d+1)/2:n*n-(2*n-1-d)*(2*n-d)/2;
    int x=eob-start+max(0,d-n+1),y=d-x;
    uint nz=0u;
    // Adjacent diagonals have consecutive scan positions. Maintain the
    // displacement to (x,y+1) and (x,y+2), updating only at a wrap.
    int next=scanIndex(x,y+1,n)-eob,far=scanIndex(x,y+2,n)-eob;
    for(int i=eob;i>=0;i--){
        uint lim=i<low?5u:3u,hrctx=0u,ctx=0u,base=0u;
        if(i==eob){
            uint e=eob==0?0u:1u+uint(eob>(2<<(2u*tx)))+uint(eob>(4<<(2u*tx)));
            if(i<low)base=pl==0u?C_EOB_BASE_Y_TOK_LF+8u*(tx*4u+e):C_EOB_BASE_UV_TOK_LF+8u*e;
            else base=pl==0u?C_EOB_BASE_Y_TOK_HF+4u*(tx*3u+e-1u):C_EOB_BASE_UV_TOK_HF+4u*(e-1u);
            hrctx=i<low && eob>0?7u:0u;
        }else{
            int j=i+next,k=i+far;
            uint r=x+1<n && j+1<=eob?mag[j+1]:0u;
            uint u=y+1<n && j<=eob?mag[j]:0u;
            uint q=x+1<n && y+1<n && k+1<=eob?mag[k+1]:0u;
            uint sum=min(r,lim)+min(u,lim)+min(q,lim);
            if(pl==0u){
                uint rr=x+2<n && k+2<=eob?mag[k+2]:0u;
                uint uu=y+2<n && k<=eob?mag[k]:0u;
                sum+=min(rr,lim)+min(uu,lim);
            }
            sum=(sum+1u)>>1;
            hrctx=(min(r,5u)+min(u,5u)+min(q,5u)+1u)>>1;
            if(pl==0u){
                if(i<low)ctx=d==0?min(sum,8u):d<2?min(sum,6u)+9u:min(sum,4u)+16u;
                else ctx=min(sum,4u)+(d<6?0u:d<8?5u:10u);
                hrctx=min(hrctx,6u)+(i<low && d>0?7u:0u);
                base=i<low?C_BASE_Y_TOK_LF+8u*(tx*33u+ctx):C_BASE_Y_TOK_HF+4u*(tx*20u+ctx);
            }else{
                ctx=min(sum,3u)+(pl==2u?4u:0u);
                hrctx=min(hrctx,3u);
                base=i<low?C_BASE_UV_TOK_LF+8u*ctx:C_BASE_UV_TOK_HF+4u*ctx;
            }
        }
        uint v=i==eob?1u+(lim==3u?symbol3(base):symbol(base,4u)):i<low?magnitude6(base):magnitude4(base);
        if(v==lim && (pl==0u || i>=low))
            v+=magnitude4(pl==0u?(i<low?C_BR_Y_TOK_LF:C_BR_Y_TOK_HF)+4u*hrctx:C_BR_UV_TOK_HF+4u*hrctx);
        mag[i]=v;
        if(v!=0u)nonzero[nz++]=v|(uint(x)<<4)|(uint(y)<<9)|(uint(i)<<14);
        x--;y++;
        if(x<0 || y>=n){
            d--;x=min(d,n-1);y=d-x;
            int step_=d<n-1?d+1:2*n-2-d;
            far=next+step_;next=step_;
        }
    }
    uint avg=0u;
    uvec2 o=c*(pl==0u?8u:4u);
    // Signs and remainders only visit nonzero positions in scan order.
    for(uint k0=0u;k0<nz;k0++){
        uint item=nonzero[k0],v=item&15u;
        x=int(item>>4)&31;y=int(item>>9)&31;
        int i=int(item>>14);
        uint neg,cap=i<low?(pl==0u?8u:5u):6u;
        if(i==0 && pl==0u){
            int balance=0;
            for(uint k=0u;k<cells;k++){
                if(hasTop){uint w=eobAt(uvec2(c.x+k,c.y-1u))>>30;balance+=w==1u?1:w==2u?-1:0;}
                if(hasLeft){uint w=eobAt(uvec2(c.x-1u,c.y+k))>>30;balance+=w==1u?1:w==2u?-1:0;}
            }
            neg=flag(C_DC_SIGN+2u*(balance==0?0u:balance<0?1u:2u));
            word|=(1u+neg)<<30;
        }else neg=bypass(1u);
        if(v==cap)v+=readRemainder(avg);
        if(v>32767u)error_|=16u;
        uint addr=levelWord(pl,o.x+uint(x),o.y+uint(y));
        atomicOr(a[addr],((neg!=0u?0u-v:v)&65535u)<<(16*(x&1)));
    }
}
void decodeTile(){
    uint ti=gl_WorkGroupID.x,lane=gl_LocalInvocationID.x,gen=p.frame&1u;
    uint bank=TABLE_CDF+CDF_WORDS*(uint(p.q>90u)+uint(p.q>140u)+uint(p.q>190u));
    uint from=COUNTS+((gen^1u)*TILES+p.kbps)*CDF_WORDS;
    for(uint i=lane;i<CDF_WORDS;i+=GX){
        uint v=src[bank+i];
        if(p.inter!=0u){
            v=a[from+i];
            if((v&0x8000u)!=0u)v=(v&~63u)|(((v&63u)*3u)>>2);
            if((v>>31)!=0u)v=(v&~0x3f0000u)|(((((v>>16)&63u)*3u)>>2)<<16);
        }
        dcdf[i]=v;
    }
    cursor=src[8192u+ti*2u];limit=src[8193u+ti*2u];
    prefixBase=cursor>>2;
    uint words=min(PREFIX_WORDS,((limit+3u)>>2)-prefixBase+1u);
    for(uint i=lane;i<words;i+=GX)prefix[i]=bigEndianWord(prefixBase+i);
    barrier();
    if(lane==0u){
        window=0u;available=0u;
        uint skip=(cursor&1u)*8u;
        cursor=(cursor&2u)*8u;
        take(skip);
        range_=32768u;code=take(15u);error_=0u;
        uvec4 t=tileBounds(ti%TILE_COLS,ti/TILE_COLS);
        for(uint y=t.y;y<t.w && error_==0u;y+=8u)
        for(uint x=t.x;x<t.z && error_==0u;x+=8u)
        for(uint j=0u;j<64u && error_==0u;){
            uvec2 c=uvec2(x,y)+unmorton(j);
            if(c.x>=CW || c.y>=CH){j++;continue;}
            uint s=readSize(c,t),n=1u<<s,mv;
            if(error_!=0u)break;
            uint pred,mv2,b=readMode(c,s,t,mv,mv2,pred),word=0u;
            if(error_!=0u)break;
            if((b&BLK_SKIP)==0u)for(uint pl=0u;pl<3u;pl++)readPlane(c,b,t,pl,word);
            for(uint k=0u;k<n*n;k++){
                uvec2 pos=c+uvec2(k%n,k/n);
                rememberBlock(pos,b,mv,word,pred);
                uint id=cellIndex(pos);
                a[BLK+id]=b;a[MV+id]=mv;if((b&BLK_COMP)!=0u)a[MV2+id]=mv2;a[EOB+id]=word;
            }
            j+=n*n;
        }
        uint used=prefixBase*32u+cursor-available-15u;
        if((used>>3)+1u!=limit)error_|=32u;
        else{
            uint end=src[IN_PICTURE+((limit-1u)>>2)]>>(8u*((limit-1u)&3u));
            requireBit(end&(255u>>(used&7u)),128u>>(used&7u));
        }
        host[ti]=error_;
    }
    barrier();
    if(ti==p.gop)for(uint i=lane;i<CDF_WORDS;i+=GX)a[COUNTS+(gen*TILES+ti)*CDF_WORDS+i]=dcdf[i];
}
