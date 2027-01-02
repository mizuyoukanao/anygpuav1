// One workgroup per block origin. Uncoded planes already contain zeroes.
shared int residual[STAGE==S_COEFS?1024u:1u];
void inverseBlock(){
    uvec2 c=gl_WorkGroupID.xy;
    if(c.x>=CW || c.y>=CH || blockOrigin(c)!=c)return;
    uint lane=gl_LocalInvocationID.x,b=blockAt(c),word=a[EOB+cellIndex(c)];
    if(blkSize(b)>2u || word==0u)return;
    int dq=int(a[C_DQ]);
    for(uint pl=0u;pl<3u;pl++){
        uint e=pl==0u?word&2047u:pl==1u?(word>>11)&511u:(word>>20)&511u;
        if(e==0u)continue;
        uint lg=blkSize(b)+(pl==0u?3u:2u),n=1u<<lg;
        uvec2 o=c*(pl==0u?8u:4u);
        if(pl==0u && (word&EOB_IDTX)!=0u){
            for(uint i=lane*2u;i<n*n;i+=2u*GX){
                uint x=o.x+i%n,y=o.y+i/n;
                a[levelWord(pl,x,y)]=packLevels(inverseIdentity(levelAt(pl,x,y),dq,lg),
                                                 inverseIdentity(levelAt(pl,x+1u,y),dq,lg));
            }
            continue;
        }
        ivec2 shift=DCT_SHIFT[lg-2u];
        if(lane<n){
            INVERSE(lg,dequantize(levelAt(pl,o.x+k,o.y+lane),dq,lg),
                residual[lane*n+k]=clamp((dctLine[k]+((1<<shift.x)>>1))>>shift.x,-32768,32767);)
        }
        barrier();
        if(lane<n){
            INVERSE(lg,residual[k*n+lane],residual[k*n+lane]=(dctLine[k]+((1<<shift.y)>>1))>>shift.y;)
        }
        barrier();
        for(uint i=lane*2u;i<n*n;i+=2u*GX)
            a[levelWord(pl,o.x+i%n,o.y+i/n)]=packLevels(residual[i],residual[i+1u]);
        barrier();
    }
}
void decodeInter(){
    uvec2 cell=gl_WorkGroupID.xy*4u;
    uint lane=gl_LocalInvocationID.x;
    if(lane<16u){
        uvec2 c=cell+uvec2(lane&3u,lane>>2);
        uint b=blockAt(c),mv=a[MV+cellIndex(c)];
        tSize[lane]=blkSize(b);tOwner[lane]=lane;
        tGold[lane]=b&(BLK_GOLD|BLK_COMP);
        tMv[lane]=(b&BLK_GOLD)!=0u?0u:mv;
        tAnchor[lane]=(b&BLK_COMP)!=0u?a[MV2+cellIndex(c)]:(b&BLK_GOLD)!=0u?mv:0u;
    }
    barrier();
    predictInter(lane,cell,false);
    if(GOLDEN && twoRefs()){
        uint hasAnchor=0u;
        for(uint k=0u;k<16u;k++)hasAnchor|=tGold[k];
        if(hasAnchor!=0u)predictInter(lane,cell,true);
    }
    for(uint i=lane*4u;i<1536u;i+=4u*GX){
        uint pl=planeOf(i),r=i-regionOffset(pl),w=regionWidth(pl);
        uvec2 o=cell*planeCells(pl)+uvec2(r%w,r/w);
        uint b=blockAt(o/planeCells(pl)),word=0u;
        if((b&BLK_INTER)==0u)continue;
        uint pred=tPred[i>>2];
        if((b&BLK_SKIP)!=0u){
            a[pixelWord(F_REC,pl,o.x,o.y)]=pred;
            continue;
        }
        for(uint k=0u;k<4u;k++){
            int v=int((pred>>(8u*k))&255u);
            word|=uint(clamp(v+levelAt(pl,o.x+k,o.y),0,255))<<(8u*k);
        }
        a[pixelWord(F_REC,pl,o.x,o.y)]=word;
    }
}
void decodeIntra(){
    uint ti=gl_WorkGroupID.y,ly=gl_WorkGroupID.x,lane=gl_LocalInvocationID.x;
    uvec4 tile=tileBounds(ti%TILE_COLS,ti/TILE_COLS);
    uvec2 cell=tile.xy+2u*uvec2(p.wave-2u*ly,ly);
    if(cell.x>=tile.z || cell.y>=tile.w || (blockAt(cell)&BLK_INTER)!=0u)return;
    uint span=1u<<blkSize(blockAt(cell));
    if(span>2u)return;
    for(uint i=0u;i<(span==2u?1u:4u);i++){
        uvec2 off=uvec2(i&1u,i>>1),c=cell+off;
        if(c.x>=CW || c.y>=CH)continue;
        uint b=blockAt(c),n=span*8u;
        bool top=c.y>tile.y,left=c.x>tile.x;
        bool ar=top && codedBefore(ivec2(c)+ivec2(span,-1),c,tile);
        bool bl=left && codedBefore(ivec2(c)+ivec2(-1,span),c,tile);
        loadEdges(lane,cell,c*8u,int(n),top,left,ar,bl,!bl || (span==1u && off.y==0u));
        barrier();
        bool cfl=USE_CFL && blkUV(b)==M_CFL;
        if(cfl && lane==0u)cflDc=cflEdge(cell,c*8u,int(n),top,left);
        for(uint pass=0u;pass<(cfl?2u:1u);pass++){
            for(uint t=lane*4u+pass*n*n;t<(cfl && pass==0u?n*n:n*n*3u/2u);t+=4u*GX){
                uint pl=t<n*n?0u:t<n*n*5u/4u?1u:2u,m=pl==0u?n:n/2u;
                uint r=pl==0u?t:t-n*n-(pl-1u)*m*m,x=r%m,y=r/m;
                int dc=edgeAverage(pl,int(m),top,left);
                uvec2 o=c*planeCells(pl)+uvec2(x,y),local=off*planeCells(pl)+uvec2(x,y);
                uint word=0u;
                for(uint k=0u;k<4u;k++){
                    int v=cfl && pl!=0u?cflPixel(dc,cflAC((local+uvec2(k,0))*2u),cflSlope(b,pl)):
                        intraPixel(pl==0u?blkY(b):blkUV(b),pl,int(x+k),int(y),int(m),top,left,dc);
                    v=clamp(v+levelAt(pl,o.x+k,o.y),0,255);
                    iRec[planeOffset(pl)+local.y*planeWidth(pl)+local.x+k]=v;
                    word|=uint(v)<<(8u*k);
                }
                a[pixelWord(F_REC,pl,o.x,o.y)]=word;
            }
            barrier();
        }
    }
}
