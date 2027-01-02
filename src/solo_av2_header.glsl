// Section 5 OBU headers, the pack stage and rate control.
// Fields are queued as count << 26 | value and serialized by one loop.
const uint HN=STAGE==S_HEADER?1u:0u;
shared uint hField[HN*320u+1u];
uint hBase=0u,hBits=0u,hCount=0u;
void bits(uint n,uint v){hField[hCount]=(n<<26)|v;hCount++;hBits+=n;}
void bit(uint v){bits(1u,v);}
void vlc(uint v){uint n=log2u(v+1u);bits(n,0u);bit(1u);bits(n,v+1u);}
void uniformBits(uint v,uint limit){
    uint l=log2u(limit)+1u,m=(1u<<l)-limit;
    if(v<m)bits(l-1u,v);else{bits(l-1u,(v+m)>>1);bit((v+m)&1u);}
}
void byteAlign(){uint r=(0u-hBits)&7u;if(r!=0u)bits(r,0u);}
void startBits(uint base){hBase=base;hBits=0u;hCount=0u;}
// Writes the queue as big-endian bits.
void flushBits(){
    uint acc=0u,have=0u,at=0u,word=0u;
    for(uint i=0u;i<hCount;i++){
        uint n=hField[i]>>26,v=hField[i]&0x3ffffffu;
        while(n!=0u){
            uint k=min(n,8u-have);
            n-=k;
            acc=(acc<<k)|((v>>n)&((1u<<k)-1u));have+=k;
            if(have==8u){
                word|=acc<<(8u*(at&3u));
                at++;acc=0u;have=0u;
                if((at&3u)==0u){a[hBase+at/4u-1u]=word;word=0u;}
            }
        }
    }
    if((at&3u)!=0u)a[hBase+at/4u]=word;
}
void leb128(uint v){
    for(;;){
        uint b=v&127u;v>>=7;
        bits(8u,b|(v!=0u?128u:0u));
        if(v==0u)break;
    }
}
const uint OBU_SEQ=1u,OBU_TD=2u,OBU_KEY=4u,OBU_TILES=7u,ORDER_BITS=8u;
void sequenceHeader(){
    vlc(0u);                                      // sequence id
    bits(5u,0u);                                  // Main profile
    bit(0u);                                      // not a still picture header
    bits(5u,31u);bit(0u);                         // no level constraints
    vlc(0u);                                      // 4:2:0
    vlc(1u);                                      // 8 bits
    bits(3u,0u);bit(0u);                          // layer config, still
    bits(2u,0u);bits(3u,0u);                      // temporal and embedded layers
    bit(1u);                                      // monotonic output order
    uint wb=log2u(max(W-1u,1u))+1u,hb=log2u(max(H-1u,1u))+1u;
    bits(4u,wb-1u);bits(4u,hb-1u);bits(wb,W-1u);bits(hb,H-1u);
    bit(0u);                                      // crop
    bit(0u);bit(0u);                              // display and decoder models
    bit(0u);bit(0u);                              // 64x64 superblocks
    bit(0u);                                      // separate chroma partitions
    bit(0u);bit(0u);                              // extended partitions, aspect 8
    bit(0u);bit(0u);                              // segmentation
    bit(0u);bit(0u);bit(0u);bit(uint(USE_CFL));bits(2u,0u);bit(0u);bit(0u); // uniform CfL
    bits(4u,0u);                                  // motion modes
    bit(0u);bit(0u);                              // masked compound, temporal motion
    bits(4u,ORDER_BITS-1u);
    bit(0u);bit(1u);                              // reference bank, list reordering off
    bit(GOLDEN?1u:0u);                            // explicit reference map
    bit(1u);bits(4u,GOLDEN?1u:0u);                // reference slots minus one
    bits(3u,0u);
    uniformBits(MAX_DRL-1u,5u);bit(0u);
    uniformBits(0u,3u);bit(0u);
    bits(2u,0u);                                  // compound with the same reference
    bit(0u);bit(0u);                              // TIP, motion trajectories
    bit(0u);bit(0u);bit(0u);bit(0u);              // bawp, cwp, implicit mask, sub-block filter
    bits(2u,0u);bit(0u);bit(0u);bit(0u);bit(0u);bit(0u);bit(0u);bit(0u);
    bit(0u);bit(0u);                              // screen content tools
    bit(0u);bit(0u);                              // fsc, identity
    bit(0u);bit(0u);bit(1u);bit(0u);bit(0u);bit(0u); // secondary tx, chroma DCT only, ddt, tx split, cctx
    bit(0u);bit(0u);                              // tcq, parity hiding
    bit(0u);                                      // averaged CDFs
    bit(0u);bit(0u);                              // delta q
    bits(5u,23u);bit(0u);bits(5u,23u);bit(0u);bits(5u,23u);bit(0u);
    bit(0u);                                      // filters cross tiles
    bit(USE_CDEF?1u:0u);
    bit(0u);bit(0u);bit(uint(USE_CCSO));           // gdf, restoration, ccso
    if(USE_CCSO)bit(1u);                          // 64x64 units
    bit(0u);bit(1u);                              // CDEF skips blocks without residual
    bits(2u,0u);                                  // deblock parameter bits
    bit(0u);bit(0u);bit(0u);                      // tiling, film grain, extension
    bit(1u);byteAlign();
}
void frameHeader(){
    uint q=a[CTRL+C_QP];
    bit(1u);                                      // first tile group
    vlc(0u);vlc(0u);
    if(isInter())bit(1u);
    bit(1u);bit(0u);                              // shown, sequence size
    bits(ORDER_BITS,keyDistance()&((1u<<ORDER_BITS)-1u));
    if(isInter()){
        bit(1u);bit(0u);bits(3u,0u);              // CDFs come from reference 0
        if(GOLDEN){
            // Closed-loop keys leave only slot 0 populated. Keep it as the
            // anchor and refresh slot 1 for LAST on each inter picture.
            bits(2u,(keyDistance()&15u)==0u?3u:2u);
            bit(1u);bits(3u,twoRefs()?2u:1u);bit(uint(keyDistance()!=1u));
            if(twoRefs())bit(0u);
        }else bit(1u);
    }
    bit(0u);                                      // intra block copy
    if(isInter()){
        bit(1u);                                  // quarter-pel motion
        bit(0u);bits(2u,0u);                      // regular 8-tap filter
    }
    bit(0u);                                      // CDFs adapt
    uint lc=src[IN_TILES+64u],lr=src[IN_TILES+65u];
    bit(1u);
    for(uint i=0u;i<src[IN_TILES+68u];i++){bit(i<lc?1u:0u);if(i>=lc)break;}
    for(uint i=0u;i<src[IN_TILES+69u];i++){bit(i<lr?1u:0u);if(i>=lr)break;}
    uint tileBits=src[IN_TILES+66u]+src[IN_TILES+67u];
    if(TILES>1u){bits(tileBits,a[CTRL+C_DONOR+(p.frame&1u)]);bits(2u,3u);}
    bits(8u,q);
    bit(0u);bit(0u);                              // segmentation, matrices
    if(q!=0u)bit(0u);
    if(USE_DEBLOCK){bits(4u,15u);bits(4u,0u);}
    else bits(2u,0u);
    if(USE_CDEF){
        bit(1u);bits(2u,a[CTRL+C_CDEF_DAMP]-3u);bits(3u,0u);
        for(uint i=0u;i<2u;i++){bit(0u);bits(6u,a[CTRL+(i==0u?C_CDEF_Y:C_CDEF_UV)]);}
    }
    if(USE_CCSO){
        uint mask=a[C_CCSO_MASK];
        bit(uint(mask!=0u));
        if(mask!=0u){
            bit(0u);                              // chroma planes only
            for(uint uv=0u;uv<2u;uv++){
                uint enabled=(mask>>uv)&1u;
                bit(enabled);
                if(enabled==0u)continue;
                if(isInter())bits(2u,0u);         // new LUT and new unit map
                bit(1u);bits(2u,0u);bits(3u,3u); // BO only, scale 0, 8 bands
                for(uint k=0u;k<8u;k++){
                    uint v=(a[C_LUT+uv]>>(k*4u))&7u;
                    bits(v,(1u<<v)-1u);
                    if(v!=7u)bit(0u);
                }
            }
        }
    }
    bit(0u);                                      // largest transform
    if(isInter()){bit(uint(COMPOUND && twoRefs()));bit(0u);} // switchable references, no skip mode
    bits(2u,2u);                                  // DCT or identity
    if(TILES>1u)bit(0u);                          // all tiles present
    byteAlign();
}
void writeHeaders(){
    if(gl_GlobalInvocationID.x!=0u)return;
    // The largest tile hands its CDFs to the next frame.
    uint donor=0u,data=0u;
    for(uint t=0u;t<TILES;t++){
        uint n=a[TILE_BYTES+t];
        data+=n+(t+1u<TILES?4u:0u);
        if(n>a[TILE_BYTES+donor])donor=t;
    }
    a[CTRL+C_DONOR+(p.frame&1u)]=donor;
    startBits(HEAD+256u);
    frameHeader();
    flushBits();
    uint frameBytes=hBits/8u;
    uint prefix=0u;
    if(!isInter()){                              // measure the sequence header first
        startBits(HEAD+128u);
        sequenceHeader();flushBits();
        prefix=hBits/8u;
    }
    startBits(HEAD);
    leb128(1u);bits(8u,OBU_TD<<2);
    if(prefix!=0u){
        leb128(prefix+1u);bits(8u,OBU_SEQ<<2);
        for(uint i=0u;i<prefix;i++)bits(8u,(a[HEAD+128u+i/4u]>>(8u*(i&3u)))&255u);
    }
    leb128(1u+frameBytes+data);
    bits(8u,(isInter()?OBU_TILES:OBU_KEY)<<2);
    flushBits();
    uint n=0u,at=0u;
    a[SEG]=0u;a[SEG+1u]=HEAD*4u;at=hBits/8u;
    a[SEG+2u]=at;a[SEG+3u]=(HEAD+256u)*4u;at+=frameBytes;n=2u;
    for(uint t=0u;t<TILES;t++){
        uint col=t%TILE_COLS,row=t/TILE_COLS,y0=tileRowStart(row),y1=tileRowStart(row+1u);
        if(t+1u<TILES){a[SEG+2u*n]=at;a[SEG+2u*n+1u]=(TILE_BYTES+128u+t)*4u;at+=4u;n++;}
        a[SEG+2u*n]=at;a[SEG+2u*n+1u]=(STREAM+(y0*SBW+(y1-y0)*tileColStart(col))*64u*STREAM_CAP)*4u;
        at+=a[TILE_BYTES+t];n++;
    }
    a[SEG+2u*n]=at;
    a[CTRL+C_SEGMENTS]=n;a[CTRL+C_WORDS]=(at+3u)/4u;a[CTRL+C_LAST_BYTES]=at;
    a[CTRL+C_PACK_X]=((at+3u)/4u+63u)/64u;a[CTRL+C_PACK_Y]=1u;a[CTRL+C_PACK_Z]=1u;
}
// One output word per invocation.
void packBytes(){
    uint id=gl_GlobalInvocationID.x;
    if(id>=a[CTRL+C_WORDS])return;
    uint n=a[CTRL+C_SEGMENTS],lo=0u,hi=n,pos=id*4u,word=0u;
    while(hi-lo>1u){uint m=(lo+hi)>>1;if(a[SEG+2u*m]<=pos)lo=m;else hi=m;}
    uint start=a[SEG+2u*lo],end=a[SEG+2u*lo+2u],from=a[SEG+2u*lo+1u];
    if(pos+4u<=end){
        uint s=from+pos-start,sh=8u*(s&3u);
        word=a[s/4u]>>sh;
        if(sh!=0u)word|=a[s/4u+1u]<<(32u-sh);
    }else for(uint k=0u;k<4u;k++){
        while(lo<n && pos+k>=a[SEG+2u*lo+2u])lo++;
        if(lo>=n)break;
        uint s=a[SEG+2u*lo+1u]+pos+k-a[SEG+2u*lo];
        word|=((a[s/4u]>>(8u*(s&3u)))&255u)<<(8u*k);
    }
    host[H_STREAM+id]=word;
}
