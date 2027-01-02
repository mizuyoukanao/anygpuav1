// Motion compensation, transform coding and closed-loop reconstruction of one
// 32x32 region holding blocks of 8, 16 and 32 pixels. Planes are packed as
// Y 32x32, U 16x16, V 16x16; lanes 0..31 own luma lines, 32..47 U, 48..63 V.
const uint TX=STAGE==S_INTER?1u:0u;
shared int tWork[TX*3072u+1u];                     // filtered pairs, later residual (0..) and levels (1536..)
shared uint tPred[TX*384u+1u];
int predicted(uint i){return int(tPred[i>>2]>>(8u*(i&3u)))&255;}
shared uint tSize[TX*16u+1u],tOwner[TX*16u+1u],tMv[TX*16u+1u];
// Per block and plane: last position + 1, bits, squared errors, coded flag.
shared uint tEob[TX*48u+1u],tBits[TX*48u+1u],tErrPred[TX*48u+1u],tErrRec[TX*48u+1u],tCoded[TX*48u+1u];
const uint T_LEV=1536u;

uint regionOffset(uint pl){return pl==0u?0u:768u+256u*pl;}
uint regionWidth(uint pl){return pl==0u?32u:16u;}
// Plane, line and block layout of a lane.
void laneLine(uint lane,out uint pl,out uint line){
    pl=lane<32u?0u:lane<48u?1u:2u;
    line=pl==0u?lane:(lane&15u);
}
uint blockOf(uint pl,uint x,uint y){uint s=pl==0u?3u:2u;return tOwner[(y>>s)*4u+(x>>s)];}
uint planeOf(uint i){return i<1024u?0u:i<1280u?1u:2u;}

shared uint tGold[TX*16u+1u],tGoldError[TX*16u+1u];
shared uint tLive[TX*48u+1u],tAny;
int midPair(uint p0,uint p1,uint p2,uint p3,uint p4,uint p5,int t[6]){
    int s=int(p0&0xff00ffu)*t[0]+int(p1&0xff00ffu)*t[1]+int(p2&0xff00ffu)*t[2]+int(p3&0xff00ffu)*t[3]+
        int(p4&0xff00ffu)*t[4]+int(p5&0xff00ffu)*t[5]+0x20002;
    int lo=bitfieldExtract(s,0,16),hi=(s-lo)>>16;
    return ((lo>>2)&0xffff)|((hi>>2)<<16);
}
// Transforms, quantizes and reconstructs the live blocks. Columns, rows, then
// the inverse rows and columns; a line crosses several blocks.
// Gain in 1/256 squared steps relative to dropping the coefficient.
// Compare nearest and one smaller magnitude, with an extra significance
// cost at high frequencies. Saturate large gains before the prefix sum.
int rdLevel(int f,int dq,int d,bool uv,out int gain){
    int v=abs(f)>>7,mag=(v+dq/2)/dq;
    int frac=((v-mag*dq)*256)/dq;
    // Chroma has its own skip and significance contexts; charge more
    // for weak chroma levels before spending bits on their runs.
    int weight=(uv?((TOOLS&1024u)!=0u?32:46):20)+3*min(d,12);
    int bits=int(levelBits(mag)),lower=mag>1?int(levelBits(mag-1)):0;
    if(mag>0 && 256+2*frac<((bits-lower)*weight>>3)){
        mag--;frac+=256;bits=lower;
    }
    int l=min(mag,64);
    gain=l==0?-8:max(0,l*(l*256+2*frac)-((bits*weight)>>3));
    return f<0?-mag:mag;
}
uint gainStart(uint c,uint pl){
    // Scan-order scratch is contiguous in Morton order for all square sizes.
    return regionOffset(pl)+morton(uvec2(c&3u,c>>2))*(pl==0u?64u:16u);
}
void codeResidual(int dq,uvec2 cell){
    uint pl,line;
    laneLine(gl_LocalInvocationID.x,pl,line);
    uint w=regionWidth(pl),org=regionOffset(pl),unit=pl==0u?8u:4u,lg0=pl==0u?3u:2u;
    for(uint at=0u,n;at<w;at+=n){
        uint c=(at/unit)*4u+line/unit,lg=lg0+tSize[c],i=org+at*w+line;
        n=unit<<tSize[c];
        if(tLive[tOwner[c]*3u+pl]==0u)continue;
        int s=int(lg)-1;
        FORWARD(lg,tWork[i+k*w],tWork[i+k*w]=(dctLine[k]+((1<<s)>>1))>>s;)
    }
    barrier();
    for(uint at=0u,n;at<w;at+=n){
        uint c=(line/unit)*4u+at/unit,lg=lg0+tSize[c],b=tOwner[c]*3u+pl,i=org+line*w+at;
        n=unit<<tSize[c];
        if(tLive[b]==0u)continue;
        uint y=line&(n-1u),bits=0u,last=0u;
        FORWARD(lg,tWork[i+k],
            // Preserve the transformed rows until all lanes have finished reading.
            int l=RDOQ?dctLine[k]:quantize(dctLine[k],dq,roundingZone(int(k),int(y),false));
            tWork[T_LEV+i+k]=l;
            if(!RDOQ && l!=0){last=max(last,uint(scanIndex(int(k),int(y),int(n)))+1u);bits+=levelBits(l);}
        )
        if(last!=0u){atomicMax(tEob[b],last);atomicAdd(tBits[b],bits);}
    }
    barrier();
    if(RDOQ){
        uint lane=gl_LocalInvocationID.x;
        for(uint i=lane;i<1536u;i+=GX){
            uint q=planeOf(i),r=i-regionOffset(q),stride=regionWidth(q),x=r%stride,y=r/stride;
            uint c=blockOf(q,x,y),b=c*3u+q;
            if(tLive[b]==0u)continue;
            int n=(q==0u?8:4)<<tSize[c],xx=int(x)&(n-1),yy=int(y)&(n-1);
            uint idx=uint(scanIndex(xx,yy,n));
            int gain,l=rdLevel(tWork[T_LEV+i],dq,xx+yy,q!=0u,gain);
            tWork[T_LEV+i]=l;
            tWork[gainStart(c,q)+idx]=gain;
            if(l!=0)atomicMax(tEob[b],idx+1u);
        }
        barrier();
        // Maximize the accumulated gain minus the EOB bin and suffix cost.
        // Blocks and planes scan independently, including the all-zero choice.
        if(lane<48u && tEob[lane]!=0u){
            uint start=gainStart(lane/3u,lane%3u),pick=0u;
            int total=0,best=0;
            for(uint j=0u;j<tEob[lane];j++){
                int g=tWork[start+j];total+=g;
                int score=total-16*(3+findMSB(j+1u));
                if(g>=0 && score>best){best=score;pick=j+1u;}
            }
            tEob[lane]=pick;
        }
        barrier();
        for(uint i=lane;i<1536u;i+=GX){
            uint q=planeOf(i),r=i-regionOffset(q),stride=regionWidth(q),x=r%stride,y=r/stride;
            uint c=blockOf(q,x,y),b=c*3u+q;
            if(tEob[b]==0u)continue;
            int n=(q==0u?8:4)<<tSize[c];
            if(uint(scanIndex(int(x)&(n-1),int(y)&(n-1),n))>=tEob[b])tWork[T_LEV+i]=0;
            else if(tWork[T_LEV+i]!=0)atomicAdd(tBits[b],levelBits(tWork[T_LEV+i]));
        }
        barrier();
    }
    for(uint at=0u,n;at<w;at+=n){
        uint c=(line/unit)*4u+at/unit,lg=lg0+tSize[c],i=org+line*w+at;
        n=unit<<tSize[c];
        if(tEob[tOwner[c]*3u+pl]==0u)continue;
        int s=DCT_SHIFT[lg-2u].x;
        INVERSE(lg,dequantize(tWork[T_LEV+i+k],dq,lg),tWork[i+k]=clamp((dctLine[k]+((1<<s)>>1))>>s,-32768,32767);)
    }
    barrier();
    for(uint at=0u,n;at<w;at+=n){
        uint c=(at/unit)*4u+line/unit,lg=lg0+tSize[c],b=tOwner[c]*3u+pl,i=org+at*w+line,err=0u;
        n=unit<<tSize[c];
        if(tEob[b]==0u)continue;
        int s=DCT_SHIFT[lg-2u].y;
        uvec2 o=cell*unit+uvec2(line,at);
        INVERSE(lg,tWork[i+k*w],
            int v=clamp(predicted(i+k*w)+((dctLine[k]+((1<<s)>>1))>>s),0,255);
            int d=v-pixel(F_SRC,pl,o.x,o.y+k);
            tWork[i+k*w]=v;err+=uint(d*d);
        )
        atomicAdd(tErrRec[b],err);
    }
    barrier();
}

// Q4 intermediates must not be clipped before compound averaging. The
// upper half of tWork is unused until residual coding starts.
#ifdef AV2_DECODER
const bool SECOND_REF=(TOOLS&16u)!=0u;
#else
const bool SECOND_REF=(TOOLS&6144u)!=0u;
#endif
shared uint tAnchor[TX*16u+1u];
uvec4 bytes4(uint w){return (uvec4(w)>>uvec4(0,8,16,24))&255u;}
uint pack4(uvec4 v){return v.x|(v.y<<8)|(v.z<<16)|(v.w<<24);}
void storePredictor(uint o,uint c,ivec4 q,bool second){
    if(SECOND_REF && second && tGold[c]==0u)return;
    ivec4 v=(q+512)>>10;
    if(SECOND_REF){
        uint i=T_LEV+o*2u;
        ivec4 mid=(q+32)>>6;
        if(!second){
            tWork[i]=int(packLevels(mid.x,mid.y));tWork[i+1u]=int(packLevels(mid.z,mid.w));
        }else if(tGold[c]==BLK_COMP){
            ivec2 z=ivec2(tWork[i],tWork[i+1u]);
            ivec4 last=ivec4(bitfieldExtract(z,0,16),z>>16).xzyw;
            v=(last+mid+16)>>5;
        }
    }
    tPred[o]=pack4(uvec4(clamp(v,0,255)));
}
void predictInter(uint lane,uvec2 cell,bool second){
    uint frame=second?F_GOLD:refFrame();
    // Static regions need no interpolation. Keep the decision uniform so
    // the entire group can skip both passes and their shared-memory traffic.
    uint motion=0u;
    for(uint j=0u;j<16u;j++)motion|=second?tAnchor[j]:tMv[j];
    if(motion==0u){
        for(uint i=lane*4u;i<1536u;i+=4u*GX){
            uint pl=planeOf(i),r=i-regionOffset(pl),w=regionWidth(pl);
            uvec2 o=cell*(pl==0u?8u:4u)+uvec2(r%w,r/w);
            uint v=a[pixelWord(frame,pl,o.x,o.y)];
            if(SECOND_REF)storePredictor(i>>2,blockOf(pl,r%w,r/w),ivec4(bytes4(v))<<10,second);
            else tPred[i>>2]=v;
        }
        barrier();
        return;
    }
    // Horizontal filter: 16 luma cells x 13 rows, then 32 chroma cells x 9 rows.
    // Pixels x and x + 2 share a multiplication; the results stay paired.
    for(uint t=lane;t<496u;t+=GX){
        bool luma=t<208u;
        uint r=luma?t:t-208u,rows=luma?13u:9u,k=r/rows,row=r%rows,c=luma?k:k&15u,pl=luma?0u:1u+(k>>4);
        int n=luma?8:4;
        ivec2 v=unpackMv(second?tAnchor[c]:tMv[c]),cc=ivec2(cell)+ivec2(c&3u,c>>2);
        uint f=luma?uint(v.x&7)*2u:uint(v.x&15)+(tSize[c]==0u?16u:0u);
        uvec4 q=fetchFrom(frame,pl,cc*n+(luma?v>>3:v>>4)+ivec2(-2,int(row)-2));
        uint o=luma?t*4u:832u+r*2u;
        if((luma?v.x&7:v.x&15)==0){
            uint x=(q.x>>16)|(q.y<<16);
            tWork[o]=int((x&0xff00ffu)<<4);tWork[o+1u]=int(((x>>8)&0xff00ffu)<<4);
            if(luma){x=(q.y>>16)|(q.z<<16);tWork[o+2u]=int((x&0xff00ffu)<<4);tWork[o+3u]=int(((x>>8)&0xff00ffu)<<4);}
            continue;
        }
        int t6[6];
        for(uint i=0u;i<6u;i++)t6[i]=tap(f,i+1u);
        uint p0=q.x,p1=(q.x>>8)|(q.y<<24),p2=(q.x>>16)|(q.y<<16),p3=(q.x>>24)|(q.y<<8),p4=q.y,p5=(q.y>>8)|(q.z<<24);
        tWork[o]=midPair(p0,p1,p2,p3,p4,p5,t6);
        tWork[o+1u]=midPair(p0>>8,p1>>8,p2>>8,p3>>8,p4>>8,p5>>8,t6);
        if(luma){
            p0=p4;p1=p5;p2=(q.y>>16)|(q.z<<16);p3=(q.y>>24)|(q.z<<8);p4=q.z;p5=(q.z>>8)|(q.w<<24);
            tWork[o+2u]=midPair(p0,p1,p2,p3,p4,p5,t6);
            tWork[o+3u]=midPair(p0>>8,p1>>8,p2>>8,p3>>8,p4>>8,p5>>8,t6);
        }
    }
    barrier();
    // A lane owns four columns. Two packed horizontal pairs make a row.
    // Slide the six-tap window through registers, with no indexed local array.
    {
        bool luma=lane<32u;
        uint k=luma?lane>>1:lane-32u,c=k&15u,pl=luma?0u:1u+(k>>4);
        uint n=luma?8u:4u,w=regionWidth(pl),h=luma?(lane&1u)*2u:0u;
        int vy=unpackMv(second?tAnchor[c]:tMv[c]).y;
        uint f=luma?uint(vy&7)*2u:uint(vy&15)+(tSize[c]==0u?16u:0u);
        uint from=luma?k*52u+h:832u+k*18u,step_=n/2u;
        uint o=(regionOffset(pl)+((c>>2)*w+(c&3u))*n+2u*h)/4u;
        int t6[6];
        for(uint i=0u;i<6u;i++)t6[i]=tap(f,i+1u);
        ivec4 a0=ivec4(0),a1=a0,a2=a0,a3=a0,a4=a0;
        bool direct=(f&15u)==0u;
        for(uint i=direct?2u:0u;i<(direct?n+2u:n+5u);i++){
            uint addr=from+i*step_;
            ivec2 row=ivec2(tWork[addr],tWork[addr+1u]);
            ivec4 v=ivec4(bitfieldExtract(row,0,16),row>>16);
            if(direct || i>=5u){
                ivec4 q=direct?v*64:a0*t6[0]+a1*t6[1]+a2*t6[2]+a3*t6[3]+a4*t6[4]+v*t6[5];
                storePredictor(o,c,q,second);
                o+=w/4u;
            }
            a0=a1;a1=a2;a2=a3;a3=a4;a4=v;
        }
    }
    barrier();
}

// A sparse screen update can be cheaper in sample order. Compare both
// reconstructions before committing levels. Only luma can signal IDTX.
shared uint idEnd[TX*16u+1u],idBits[TX*16u+1u],idDist[TX*16u+1u],idUse[TX*16u+1u];
shared int idLevel[STAGE==S_INTER && TRY_IDTX?1024u:1u];
void tryIdentity(uint lane,uvec2 cell,int dq){
    if(lane<16u){idEnd[lane]=0u;idBits[lane]=0u;idDist[lane]=0u;idUse[lane]=0u;}
    barrier();
    for(uint i=lane;i<1024u;i+=GX){
        uint x=i%32u,y=i/32u,c=blockOf(0u,x,y);
        if(tLive[c*3u]==0u)continue;
        uint lg=3u+tSize[c],n=1u<<lg;
        int srcY=pixel(F_SRC,0u,cell.x*8u+x,cell.y*8u+y),pred=predicted(i);
        int d=srcY-pred,level=quantize(d*8192,dq,24);
        idLevel[i]=level;
        if(level!=0){
            uint idx=uint(scanIndex(int(x%n),int(y%n),int(n)));
            atomicMax(idEnd[c],idx+1u);
            atomicAdd(idBits[c],levelBits(level));
        }
        int err=srcY-clamp(pred+inverseIdentity(level,dq,lg),0,255);
        if(err!=0)atomicAdd(idDist[c],uint(err*err));
    }
    barrier();
    // Dense identity levels can reduce SSE while visibly removing texture.
    // Restrict the comparison to sparse updates (at most one coded eighth
    // of the samples at the minimum nonzero level price).
    if(lane<16u && idEnd[lane]!=0u && idBits[lane]<=21u*(8u<<(2u*tSize[lane]))){
        uint b=lane*3u,lambda=lambdaSSE(dq,16u);
        uint cost=tCoded[b]!=0u?tErrRec[b]+mulShift8(lambda,(tBits[b]+tEob[b]*2u+32u)>>3):tErrPred[b];
        // Include the rare transform flag and a conservative zero-run price.
        uint bits=idBits[lane]+idEnd[lane]*3u+64u;
        if(idDist[lane]+mulShift8(lambda,bits>>3)<cost){
            idUse[lane]=EOB_IDTX;tCoded[b]=1u;tEob[b]=idEnd[lane];
            tErrRec[b]=idDist[lane];tBits[b]=idBits[lane]+32u;
        }
    }
    barrier();
    for(uint i=lane;i<1024u;i+=GX){
        uint c=blockOf(0u,i%32u,i/32u);
        if(idUse[c]==0u)continue;
        tWork[T_LEV+i]=idLevel[i];
        tWork[i]=clamp(predicted(i)+inverseIdentity(idLevel[i],dq,3u+tSize[c]),0,255);
    }
    barrier();
}

// Score both the anchor and its average with the refined LAST predictor.
// One work item covers eight luma samples. Keep the signalled anchor vector
// in quarter-pel units even when projected onto LAST by a later block.
const uint GOLD_TRIALS=11u;
shared uint gCost[STAGE==S_INTER && SECOND_REF?16u*(2u*GOLD_TRIALS+1u):1u];
ivec2 goldTrial(ivec2 last,uint k){
    if(k==0u)return ivec2(0);
    if(k==1u)return (last+4)>>3;
    ivec2 ctr=(last*int(anchorAge())+4)>>3;
    return clamp(ctr+ivec2((k-2u)%3u,(k-2u)/3u)-1,ivec2(-256),ivec2(256));
}
// Squared error gives thin high-contrast lines more influence than SAD.
// Couple the per-bit price to the same distortion units.
uint referenceError(uint s,uint r){
    if((TOOLS&16384u)==0u)return sadWord(s,r);
    ivec4 d=ivec4(bytes4(s))-ivec4(bytes4(r));
    d*=d;
    return uint(d.x+d.y+d.z+d.w);
}
uint averageWord(uint x,uint y){return (x|y)-(((x^y)&0xfefefefeu)>>1);}
void chooseReference(uint lane,uvec2 cell,int dq){
    const uint trials=SEARCH_GOLD?GOLD_TRIALS:1u;
    const uint stride=2u*trials+1u;
    for(uint i=lane;i<16u*stride;i+=GX)gCost[i]=0u;
    if(lane==0u)tAny=0u;
    barrier();
    for(uint t=lane;t<128u*trials;t+=GX){
        uint c=(t>>3)&15u,k=t>>7,b=tOwner[c],row=t&7u;
        uvec2 cc=cell+uvec2(c&3u,c>>2);
        if(!cellInside(cc))continue;
        ivec2 last=unpackMv(tMv[c]);
        if(k>0u && last==ivec2(0))continue;
        ivec2 v=goldTrial(last,k);
        uvec2 pos=cc*8u+uvec2(0,row);
        uint at=pixelWord(F_SRC,0u,pos.x,pos.y),o=(c>>2)*64u+row*8u+(c&3u)*2u;
        uvec2 g=fetchFrom(F_GOLD,0u,ivec2(pos)+v).xy;
        uvec2 s=uvec2(a[at],a[at+1u]),r=uvec2(tPred[o],tPred[o+1u]);
        if(k==0u)atomicAdd(gCost[b*stride],referenceError(s.x,r.x)+referenceError(s.y,r.y));
        atomicAdd(gCost[b*stride+1u+k],referenceError(s.x,g.x)+referenceError(s.y,g.y));
        if(COMPOUND)atomicAdd(gCost[b*stride+1u+trials+k],
            referenceError(s.x,averageWord(r.x,g.x))+referenceError(s.y,averageWord(r.y,g.y)));
    }
    barrier();
    if(lane<16u){
        uint b=tOwner[lane],off=b*stride,price=max(1u,((TOOLS&16384u)!=0u?lambdaSSE(dq,16u):lambdaSAD(dq))>>8);
        ivec2 last=unpackMv(tMv[lane]);
        uint best=gCost[off]+price*(last!=ivec2(0)?4u:0u),ref=0u,vec=0u;
        for(uint k=0u;k<(last==ivec2(0)?1u:trials);k++){
            ivec2 v=goldTrial(last,k)*8;
            uint bits=v==ivec2(0)?0u:6u+mvBits(v/2)/2u;
            uint cost=gCost[off+1u+k]+price*(4u+bits);
            if(cost<best && (projectAnchor(v)&1)==ivec2(0)){
                best=cost;ref=BLK_GOLD;vec=packMv(v);
            }
            if(COMPOUND){
                cost=gCost[off+1u+trials+k]+price*(last==ivec2(0)?5u:13u+bits);
                if(cost<best){best=cost;ref=BLK_COMP;vec=packMv(v);}
            }
        }
        tGold[lane]=ref;tAnchor[lane]=vec;
        if(ref!=0u)atomicOr(tAny,1u);
    }
    barrier();
    if(tAny!=0u)predictInter(lane,cell,true);
    barrier();
}

void codeInter(){
    uint lane=gl_LocalInvocationID.x;
    uvec2 cell=gl_WorkGroupID.xy*4u;
    if(cell.x>=CW || cell.y>=CH || !isInter())return;
    int dq=int(a[CTRL+C_DQ]);
    if(lane<16u){
        uvec2 c=cell+uvec2(lane&3u,lane>>2);
        bool in_=c.x<CW && c.y<CH;
        uint s=in_?blkSize(a[BLK+cellIndex(c)]):0u;
        tSize[lane]=s; tGoldError[lane]=0u;tGold[lane]=0u;
        tOwner[lane]=(((lane>>2)>>s)<<s)*4u+(((lane&3u)>>s)<<s);
        tMv[lane]=in_?a[MV+cellIndex(c)]:0u;
    }
    if(lane<48u){tEob[lane]=0u;tBits[lane]=0u;tErrPred[lane]=0u;tErrRec[lane]=0u;tCoded[lane]=0u;}
    barrier();
    predictInter(lane,cell,false);
    if(SECOND_REF && twoRefs())chooseReference(lane,cell,dq);
    for(uint t=lane;t<384u;t+=GX){
        uint i=t*4u,pl=planeOf(i),r=i-regionOffset(pl),w=regionWidth(pl),x=r%w,y=r/w,err=0u;
        uvec2 o=cell*(pl==0u?8u:4u);
        uint word=a[pixelWord(F_SRC,pl,o.x+x,o.y+y)];
        for(uint k=0u;k<4u;k++){
            int d=int((word>>(8u*k))&255u)-predicted(i+k);
            tWork[i+k]=d;err+=uint(d*d);
        }
        if(err!=0u)atomicAdd(tErrPred[blockOf(pl,x,y)*3u+pl],err);
    }
    barrier();
    if(!SECOND_REF && twoRefs()){
        for(uint t=lane;t<256u;t+=GX){
            uint x=(t&7u)*4u,y=t>>3;
            uint o=pixelWord(F_SRC,0u,cell.x*8u+x,cell.y*8u+y);
            atomicAdd(tGoldError[blockOf(0u,x,y)],sadWord(a[o],a[o+F_GOLD*FRAME_WORDS]));
        }
        barrier();
        if(lane<16u){
            uint b=tOwner[lane],n=8u<<tSize[b],v=tGoldError[b]+(lambdaSAD(dq)>>6);
            // Compare MAE with a conservative fraction of the LAST RMS.
            if(v<128u*n*n && (v/n)*(v/n)<tErrPred[b*3u]/2u)tGold[lane]=BLK_GOLD;
        }
        barrier();
        if(lane<48u && tGold[lane/3u]!=0u)tErrPred[lane]=0u;
        barrier();
        for(uint t=lane;t<384u;t+=GX){
            uint i=t*4u,pl=planeOf(i),r=i-regionOffset(pl),w=regionWidth(pl),x=r%w,y=r/w,b=blockOf(pl,x,y);
            if(tGold[b]==0u)continue;
            uvec2 o=cell*(pl==0u?8u:4u);
            uint at=pixelWord(F_SRC,pl,o.x+x,o.y+y),v=a[at+F_GOLD*FRAME_WORDS],err=0u;
            tPred[t]=v;
            for(uint k=0u;k<4u;k++){
                int d=int((a[at]>>(8u*k))&255u)-predicted(i+k);tWork[i+k]=d;err+=uint(d*d);
            }
            atomicAdd(tErrPred[b*3u+pl],err);
        }
        barrier();
    }
    // A residual below the price of a few bits is not worth transforming.
    uint least=mulShift8(uint(dq),uint(dq))>>4;
    if(lane==0u)tAny=0u;
    barrier();
    if(lane<48u){
        tLive[lane]=tErrPred[lane]>least?1u:0u;
        if(tLive[lane]!=0u)atomicOr(tAny,1u);
    }
    barrier();
    if(tAny!=0u)codeResidual(dq,cell);
    // Keep a plane's residual only if it pays for its bits.
    if(lane<48u && tEob[lane]!=0u){
        uint bits=(tBits[lane]+tEob[lane]*2u+32u)>>3;
        tCoded[lane]=tErrRec[lane]+mulShift8(lambdaSSE(dq,16u),bits)<tErrPred[lane]?1u:0u;
    }
    barrier();
    if(TRY_IDTX)tryIdentity(lane,cell,dq);
    for(uint t=lane;t<384u;t+=GX){
        uint i=t*4u,q=planeOf(i),r=i-regionOffset(q),x=r%regionWidth(q),y=r/regionWidth(q),word=0u;
        uvec2 o=cell*(q==0u?8u:4u)+uvec2(x,y);
        bool coded=tCoded[blockOf(q,x,y)*3u+q]!=0u;
        word=tPred[t];
        if(coded)word=uint(tWork[i])|(uint(tWork[i+1u])<<8)|(uint(tWork[i+2u])<<16)|(uint(tWork[i+3u])<<24);
        a[pixelWord(F_REC,q,o.x,o.y)]=word;
        if(coded){
            uint l=levelWord(q,o.x,o.y);
            a[l]=packLevels(tWork[T_LEV+i],tWork[T_LEV+i+1u]);
            a[l+1u]=packLevels(tWork[T_LEV+i+2u],tWork[T_LEV+i+3u]);
        }
    }
    if(lane<16u){
        uvec2 c=cell+uvec2(lane&3u,lane>>2);
        if(c.x<CW && c.y<CH){
            uint b=tOwner[lane]*3u,word=0u;
            if(tCoded[b]!=0u){
                int dc=tWork[T_LEV+(tOwner[lane]>>2)*256u+(tOwner[lane]&3u)*8u];
                word|=tEob[b]|(dc>0?1u<<30:dc<0?2u<<30:0u);
                if(TRY_IDTX)word|=idUse[tOwner[lane]];
            }
            if(tCoded[b+1u]!=0u)word|=tEob[b+1u]<<11;
            if(tCoded[b+2u]!=0u)word|=tEob[b+2u]<<20;
            a[EOB+cellIndex(c)]=word;
            if(tGold[lane]==BLK_GOLD)a[MV+cellIndex(c)]=SECOND_REF?tAnchor[lane]:0u;
            if(COMPOUND && tGold[lane]==BLK_COMP)a[MV2+cellIndex(c)]=tAnchor[lane];
            if(INTRA_P && tSize[lane]<2u){
                uint cost=0u,bits=word==0u?2u:6u;
                for(uint j=b;j<b+3u;j++){
                    cost+=tCoded[j]!=0u?tErrRec[j]:tErrPred[j];
                    if(tCoded[j]!=0u)bits+=(tBits[j]+tEob[j]*4u+24u)>>3;
                }
                a[PRED+cellIndex(c)]=cost+mulShift8(lambdaSSE(dq,16u),bits);
            }
            a[BLK+cellIndex(c)]=tSize[lane]|BLK_INTER|tGold[lane]|(word==0u?BLK_SKIP:0u);
        }
    }
}
// Joins four skipped siblings with one vector: 16 -> 32 -> 64. Blocks of 8x8
// stay apart because their chroma uses the short interpolation filter.
shared uint kBlk[STAGE==S_SKIPMERGE?64u:1u],kMv[STAGE==S_SKIPMERGE?64u:1u];
void mergeSkipped(){
    uint lane=gl_LocalInvocationID.x;
    uvec2 cell=gl_WorkGroupID.xy*8u,c=cell+uvec2(lane&7u,lane>>3);
    bool in_=c.x<CW && c.y<CH;
    if(!isInter())return;
    kBlk[lane]=in_?a[BLK+cellIndex(c)]:0u;
    kMv[lane]=in_?a[MV+cellIndex(c)]:0u;
    barrier();
    for(uint s=1u;s<3u;s++){
        uint side=1u<<s,wide=side*2u,o=((lane>>3)/wide*wide)*8u+(lane&7u)/wide*wide;
        uint b=kBlk[o],v=kMv[o];
        bool same=(b&(BLK_SKIP|BLK_COMP))==BLK_SKIP && blkSize(b)==s;
        for(uint k=1u;k<4u;k++){
            uint q=o+(k>>1)*side*8u+(k&1u)*side;
            same=same && kBlk[q]==b && kMv[q]==v;
        }
        barrier();
        if(same)kBlk[lane]=b+1u;
        barrier();
    }
    if(in_)a[BLK+cellIndex(c)]=kBlk[lane];
}
