// Memory layout and shared accessors. All sizes are 32-bit words unless noted.
// Geometry: PW x PH is the picture padded to whole 64x64 superblocks; CW x CH
// is the coded size in 8x8 cells.
const uint PW=(W+63u)&~63u, PH=(H+63u)&~63u;
const uint CW=(W+7u)/8u, CH=(H+7u)/8u;
const uint SBW=PW/64u, SBH=PH/64u, SBS=SBW*SBH;
const uint STRIDE=PW/8u;                       // cells per row
const uint CELLS=SBS*64u;
const uint TILES=TILE_COLS*TILE_ROWS;

const uint TABLE_SIDE=16u, TABLE_CDF=16u+296u;  // inside the table blob
const uint IN_TILES=16256u;                     // tile starts, in superblocks
const uint IN_PICTURE=16384u;                   // tightly packed I420

const uint CTRL=0u;                             // counters and rate control state
const uint C_QP=0u,C_DQ=1u,C_DEBT=3u,C_LAST_BYTES=4u,C_SEGMENTS=6u,C_CDEF_Y=7u,C_CDEF_UV=8u,C_SIDE=9u,C_QTHR=10u,
    C_WORDS=14u,C_PACK_X=16u,C_PACK_Y=17u,C_PACK_Z=18u,  // the pack dispatch reads its size from here
    C_DONOR=21u,                                // donor tile of each generation, two words
    C_CDEF_DAMP=23u,
    C_SAD=11u,C_FLAT=34u,C_SAD_AVG=35u,C_TEXTURE=36u,    // activity of this frame and before
    C_ACTIVITY=24u,C_SEEN=25u,C_MODEL=26u,C_BASE=31u,    // rate control, five words of C_MODEL
    C_INTER=32u,C_KEY_AT=33u,C_KEY_TEXTURE=37u,C_KEY_Q=38u;
const uint HEAD=64u;                            // assembled headers, 2 KiB
const uint SEG=HEAD+512u;                       // pack segments {start,source}
const uint TILE_BYTES=SEG+4u*256u;              // bytes per tile, size prefixes at +128
const uint FRAMES=TILE_BYTES+256u;
const uint LUMA_WORDS=PW*PH/4u, FRAME_WORDS=LUMA_WORDS*3u/2u;
// Pictures: source, reconstruction, filter scratch and two references.
const uint F_SRC=0u, F_REC=1u, F_TMP=2u, F_REF=3u, F_GOLD=5u;
const uint PYR=FRAMES+6u*FRAME_WORDS;           // 1/4 and 1/8 luma, source then reference
const uint PYR4=LUMA_WORDS/16u, PYR8=LUMA_WORDS/64u, PYR_WORDS=PYR4+PYR8;
const uint BLK=PYR+2u*PYR_WORDS;                // block description per cell
const uint MV=BLK+CELLS;                        // motion per cell, (y<<16)|x, 1/8 pel
const uint EOB=MV+CELLS;                        // coded lengths per block origin
const uint PRED=EOB+CELLS;                      // coded mode per block origin
const uint DIFF=PRED+CELLS;                     // coded motion difference
const uint ME=DIFF+CELLS;                       // search results
const uint LEVELS=ME+CELLS*3u;                  // two 16-bit levels per word
const uint COUNTS=LEVELS+4u*FRAME_WORDS/2u;     // token counts per cell id
// After subpel, ME is scratch again. The second MV must survive through
// motion prediction and the unit flags through the filter and mode passes.
const uint MV2=ME, DIFF2=ME+CELLS, CCSO_MAP=ME+2u*CELLS;
const uint MODE_CAP=72u, Y_CAP=264u, C_CAP=72u;
const uint T_MODES=COUNTS+4u*CELLS;
const uint T_Y=T_MODES+MODE_CAP*CELLS;
const uint T_U=T_Y+Y_CAP*CELLS;
const uint T_V=T_U+C_CAP*CELLS;
const uint STREAM=T_V+C_CAP*CELLS;              // range coder output, 64 words per cell
const uint STREAM_CAP=64u;
const uint CDFS=STREAM+STREAM_CAP*CELLS;
// Two generations of adapted CDFs, one set per tile.
const uint SB_COUNT=CDFS+2u*TILES*CDF_WORDS;
const uint SB_CAP=64u*(MODE_CAP+Y_CAP+2u*C_CAP),TAPE=SB_COUNT+SBS;
const uint ARENA_WORDS=TAPE+SBS*SB_CAP+16u;
const uint MAX_DRL=3u;                          // motion candidate index bits

// Transport: statistics, then the temporal unit.
const uint H_BYTES=0u, H_QP=1u, H_KEY=2u, H_STREAM=64u;

const uint BLK_SKIP=4u, BLK_INTER=8u, BLK_GOLD=4096u, BLK_COMP=8192u;
const uint REF_MASK=BLK_INTER|BLK_GOLD|BLK_COMP;
const bool SEARCH_GOLD=(TOOLS&2064u)==2064u, COMPOUND=(TOOLS&4112u)==4112u;
const bool USE_CCSO=(TOOLS&8192u)!=0u;
const uint C_CCSO_MASK=39u,C_LUT=40u; // mask, then two packed 8-band tables
uint anchorAge(){return ((p.frame-a[C_KEY_AT]-1u)&15u)+1u;}
ivec2 projectAnchor(ivec2 v){
    ivec2 scaled=v*DIV_MULT[anchorAge()];
    return (scaled+8192+min(sign(scaled),ivec2(0)))>>14;
}
const bool USE_CFL=(TOOLS&256u)!=0u, TRY_IDTX=(TOOLS&512u)!=0u;
const uint EOB_IDTX=1u<<29; // unused between the V length and the DC sign class
uint blkSize(uint b){return b&3u;}              // log2(size/8)
uint blkY(uint b){return (b>>4)&15u;}
uint blkUV(uint b){return (b>>8)&15u;}

bool isInter(){return a[CTRL+C_INTER]!=0u;}      // false in key frames, planned or at scene cuts
uint keyDistance(){return p.frame-a[CTRL+C_KEY_AT];}
// Slot 0 is a periodic anchor. The first P after a refresh needs only LAST.
bool twoRefs(){return GOLDEN && (keyDistance()&15u)!=1u;}
uint curFrame(){return F_REF+(p.frame&1u);}
uint refFrame(){return F_REF+((p.frame+1u)&1u);}
uint planeStride(uint plane){return plane==0u?PW:PW/2u;}
uint planeBase(uint f,uint plane){
    return FRAMES+f*FRAME_WORDS+(plane==0u?0u:LUMA_WORDS+(plane-1u)*(LUMA_WORDS/4u));
}
uint pixelWord(uint f,uint plane,uint x,uint y){return planeBase(f,plane)+(y*planeStride(plane)+x)/4u;}
int pixel(uint f,uint plane,uint x,uint y){
    return int(a[pixelWord(f,plane,x,y)]>>(8u*(x&3u)))&255;
}
// Levels share the picture layout: coefficient (cx,cy) sits at its block's pixel.
uint levelWord(uint plane,uint x,uint y){
    uint base=plane==0u?0u:plane==1u?LUMA_WORDS*4u:LUMA_WORDS*5u;
    return LEVELS+(base+y*planeStride(plane)+x)/2u;
}
int levelAt(uint plane,uint x,uint y){
    uint w=a[levelWord(plane,x,y)];
    return (x&1u)==0u?bitfieldExtract(int(w),0,16):int(w)>>16;
}
uint packLevels(int lo,int hi){return (uint(lo)&0xffffu)|(uint(hi)<<16);}

uint morton(uvec2 c){
    uint v=0u;
    for(uint k=0u;k<3u;k++)v|=(((c.x>>k)&1u)|(((c.y>>k)&1u)<<1))<<(2u*k);
    return v;
}
uvec2 unmorton(uint v){
    uvec2 c=uvec2(0u);
    for(uint k=0u;k<3u;k++){c.x|=((v>>(2u*k))&1u)<<k;c.y|=((v>>(2u*k+1u))&1u)<<k;}
    return c;
}
uint cellIndex(uvec2 c){return c.y*STRIDE+c.x;}

// During serial tile decoding keep one superblock row plus the previous
// bottom edge in shared memory. Wide tiles use the backing arena instead.
#ifdef AV2_DECODER
const uint CACHE_W=((SBW+TILE_COLS-1u)/TILE_COLS+1u)*8u;
const bool CACHE_TILE=STAGE==S_RANGE && CACHE_W<=128u;
shared uvec2 tileMeta[CACHE_TILE?9u*CACHE_W:1u];
uint cachedIndex(uvec2 c){return (c.y%9u)*CACHE_W+c.x%CACHE_W;}
void rememberBlock(uvec2 c,uint b,uint mv,uint eob,uint mode){
    if(CACHE_TILE){
        uint info=(uint((eob&0xff800u)!=0u)<<16)|(uint((eob&0x1ff00000u)!=0u)<<17)|(eob&0xc0000000u);
        tileMeta[cachedIndex(c)]=uvec2(b|(mode<<14)|info,mv);
    }
}
#else
const bool CACHE_TILE=false;
#endif
uint blockAt(uvec2 c){
#ifdef AV2_DECODER
    if(CACHE_TILE)return tileMeta[cachedIndex(c)].x&16383u;
#endif
    return a[BLK+cellIndex(c)];
}
uint motionAt(uvec2 c){
#ifdef AV2_DECODER
    if(CACHE_TILE)return tileMeta[cachedIndex(c)].y;
#endif
    return a[MV+cellIndex(c)];
}
uint eobAt(uvec2 c){
#ifdef AV2_DECODER
    if(CACHE_TILE){
        uint v=tileMeta[cachedIndex(c)].x;
        return (v&0xc0000000u)|((v&65536u)>>5)|((v&131072u)<<3);
    }
#endif
    return a[EOB+cellIndex(c)];
}
uvec2 blockOrigin(uvec2 c){uint s=blkSize(blockAt(c));return (c>>s)<<s;}

uint tileColStart(uint k){return src[IN_TILES+k];}
uint tileRowStart(uint k){return src[IN_TILES+32u+k];}
// Tile bounds in cells: x0,y0,x1,y1 (exclusive, clipped to the picture).
uvec4 tileBounds(uint col,uint row){
    return uvec4(tileColStart(col)*8u,tileRowStart(row)*8u,
        min(tileColStart(col+1u)*8u,CW),min(tileRowStart(row+1u)*8u,CH));
}
uvec4 tileAt(uvec2 c){
    uint col=0u,row=0u;
    while(col+1u<TILE_COLS && c.x>=tileColStart(col+1u)*8u)col++;
    while(row+1u<TILE_ROWS && c.y>=tileRowStart(row+1u)*8u)row++;
    return tileBounds(col,row);
}
// True if cell n (same tile) precedes the block at c in coding order.
bool codedBefore(ivec2 n,uvec2 c,uvec4 tile){
    if(n.x<int(tile.x) || n.y<int(tile.y) || n.x>=int(tile.z) || n.y>=int(tile.w))return false;
    uvec2 u=uvec2(n),su=u>>3,sc=c>>3;
    if(su.y!=sc.y)return su.y<sc.y;
    if(su.x!=sc.x)return su.x<sc.x;
    return morton(u&7u)<morton(c&7u);
}

uint log2u(uint v){return uint(findMSB(v));}

// Copies the tight I420 input into padded planes, replicating the last
// column and row. Each invocation writes one word.
void ingest(){
    uint id=gl_GlobalInvocationID.x+gl_WorkGroupID.y*gl_NumWorkGroups.x*GX;
    if(id>=FRAME_WORDS)return;
    if(p.wave!=0u){
        if((keyDistance()&15u)==0u)a[FRAMES+F_GOLD*FRAME_WORDS+id]=a[FRAMES+curFrame()*FRAME_WORDS+id];
        return;
    }
    uint plane=0u,at=id,w=W,h=H,start=0u;
    if(id>=LUMA_WORDS){
        plane=1u+(id-LUMA_WORDS)/(LUMA_WORDS/4u);
        at=(id-LUMA_WORDS)%(LUMA_WORDS/4u);
        w=W/2u;h=H/2u;start=W*H+(plane-1u)*(w*h);
    }
    uint ws=planeStride(plane)/4u,y=min(at/ws,h-1u),x=(at%ws)*4u,word=0u;
    for(uint k=0u;k<4u;k++){
        uint pos=start+y*w+min(x+k,w-1u);
        word|=((src[IN_PICTURE+pos/4u]>>(8u*(pos&3u)))&255u)<<(8u*k);
    }
    a[planeBase(F_SRC,plane)+at]=word;
}
