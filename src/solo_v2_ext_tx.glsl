// Process one plane at a time so three full-resolution 32x32 transforms
// fit in shared memory even with the interpolation halo and RD scores.
shared int work[wideStage?32*39:TX_WORDS==1?1:16*23];
shared int prefixCost[64];
shared uint endScore,lastNative;
shared int groupCost[8];

// Score the four-by-four checkerboard in native sample units. Each lane
// reads the original once and reuses it across all seven predictors.
void nativeSatd(uint start,uint stride,uint w,uint lane){
    for(uint t=lane;t<w*w/32;t+=gl_WorkGroupSize.x){
        uint i=2*t+((8*t/w)&1),bx=4*(i%(w/4)),by=4*(i/(w/4));
        ivec4 pixels[4];
        [[unroll]] for(uint y=0;y<4;y++)[[unroll]] for(uint x=0;x<4;x++)
            pixels[y][x]=nativeSource(start+(by+y)*stride+bx+x);
        for(uint m=0;m<7;m++){
            ivec4 d[4];
            [[unroll]] for(uint y=0;y<4;y++){
                [[unroll]] for(uint x=0;x<4;x++)
                    d[y][x]=pixels[y][x]-predictY(intraModes[m],w,(by+y)*w+bx+x);
                ivec2 u=d[y].xy+d[y].zw,v=d[y].xy-d[y].zw;
                d[y]=ivec4(u.x+u.y,u.x-u.y,v.x+v.y,v.x-v.y);
            }
            ivec4 a0=d[0]+d[2],a1=d[1]+d[3],a2=d[0]-d[2],a3=d[1]-d[3];
            ivec4 z=abs(a0+a1)+abs(a0-a1)+abs(a2+a3)+abs(a2-a3);
            atomicAdd(modeCosts[m],uint(z.x+z.y+z.z+z.w));
        }
    }
}

// Both chroma planes signal one mode. Limit the ADST predictors to
// square transforms up to 16, where their implicit transform is available.
void chooseNativeUV(uvec2 b,uint n,uint lane){
    uvec2 local=tileLocal(b);
    uint stride=p.w>>SSX,mid=128u<<DEPTH_SHIFT;
    uint pos=(b.y*stride+b.x)*(8>>SSX);
    if(lane<5)uvCosts[lane]=0;
    if(lane<n)smoothWeight[n-4+lane]=src[(n==4?Sm_Weights_Tx_4x4:n==8?Sm_Weights_Tx_8x8:Sm_Weights_Tx_16x16)+lane];
    for(uint pl=1;pl<=2;pl++){
        uint at=planeBase(pl)+pos,base=32*(pl-1);
        if(lane<n){
            uint left=local.x!=0?reconstructed(at-1):mid+1;
            uint top=local.y!=0?reconstructed(at-stride):mid-1;
            uvEdges[base+lane]=local.x!=0?reconstructed(at+lane*stride-1):local.y!=0?top:mid+1;
            uvEdges[base+16+lane]=local.y!=0?reconstructed(at-stride+lane):local.x!=0?left:mid-1;
            if(lane==0)uvCorner[pl-1]=local.x!=0 && local.y!=0?reconstructed(at-stride-1):local.x!=0?left:top;
        }
    }
    barrier();
    if(lane<2){
        uint sum=0,count=n*(uint(local.x!=0)+uint(local.y!=0));
        for(uint j=0;j<n;j++){
            if(local.x!=0)sum+=uvEdges[32*lane+j];
            if(local.y!=0)sum+=uvEdges[32*lane+16+j];
        }
        dcPred[1+lane]=count==0?mid:(sum+count/2)/count;
    }
    barrier();
    const uint modes[5]=uint[](0,9,12,10,11);
    for(uint m=0;m<5;m++){
        uint cost=0;
        for(uint pl=1;pl<=2;pl++)for(uint i=lane;i<n*n;i+=gl_WorkGroupSize.x)
            cost+=uint(abs(nativeSource(planeBase(pl)+pos+i/n*stride+i%n)-predictUV(modes[m],pl,n,i)));
        if(cost!=0)atomicAdd(uvCosts[m],cost);
    }
    barrier();
    if(lane==0){
        uint best=0;
        for(uint m=1;m<5;m++)if(uvCosts[m]+(2*n<<DEPTH_SHIFT)<uvCosts[best])best=m;
        uvChosen=local==uvec2(0)?0:modes[best];
        a[INTRA+cell(b)]=(chosen+1)|(uvChosen<<8);
    }
    barrier();
}

void predictNativeIntra(uvec2 b,uint pl,uint start,uint stride,uint w,uint rows,uint lane){
    uvec2 local=tileLocal(b);
    if(phase13() && pl!=0 && w==rows && w<=16){
        if(pl==1)chooseNativeUV(b,w,lane);
        for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x)prediction[i]=predictUV(uvChosen,pl,w,i);
        return;
    }
    uint mid=128u<<DEPTH_SHIFT;
    if(lane==0)dcPred[pl]=0;
    if(lane<7)modeCosts[lane]=0;
    barrier();
    if(lane<rows && local.x!=0)atomicAdd(dcPred[pl],reconstructed(start+lane*stride-1));
    if(lane<w && local.y!=0)atomicAdd(dcPred[pl],reconstructed(start-stride+lane));
    if(pl==0){
        uint left=local.x!=0?reconstructed(start-1):mid+1;
        uint top=local.y!=0?reconstructed(start-stride):mid-1;
        if(lane<w){
            edges[lane]=local.x!=0?reconstructed(start+lane*stride-1):local.y!=0?top:mid+1;
            edges[32+lane]=local.y!=0?reconstructed(start-stride+lane):local.x!=0?left:mid-1;
            smoothWeight[w-4+lane]=src[(w==32?Sm_Weights_Tx_32x32:w==16?Sm_Weights_Tx_16x16:Sm_Weights_Tx_8x8)+lane];
        }
        if(lane==0)corner=local.x!=0 && local.y!=0?reconstructed(start-stride-1):local.x!=0?left:top;
    }
    barrier();
    if(lane==0){
        uint count=uint(local.x!=0)*rows+uint(local.y!=0)*w;
        dcPred[pl]=count==0?mid:(dcPred[pl]+count/2)/count;
    }
    barrier();
    if(pl==0){
        if(phase13() && !lowLatency())nativeSatd(start,stride,w,lane);
        else for(uint m=0;m<7;m++){
            uint cost=0;
            for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x)
                cost+=uint(abs(nativeSource(start+i/w*stride+i%w)-predictY(intraModes[m],w,i)));
            atomicAdd(modeCosts[m],cost);
        }
        barrier();
        if(lane==0){
            uint best=0;
            for(uint m=1;m<7;m++)if(modeCosts[m]+(w<<DEPTH_SHIFT)<modeCosts[best])best=m;
            chosen=local==uvec2(0)?0:intraModes[best];
            a[INTRA+cell(b)]=chosen+1;
        }
        barrier();
    }
    for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x)
        prediction[i]=pl==0?predictY(chosen,w,i):int(dcPred[pl]);
}

int weight8(uvec2 t,int k){return bitfieldExtract(int(t[k>>2]),8*(k&3),8);}
void predictNativeInter(uint idx,uint pl,uvec2 origin,uint w,uint rows,uint lane){
    uint stride=p.w>>sx(pl),height=(p.height-(p.limit>>8))>>sy(pl);
    uint ref=(refId(idx)==1?nativeGolden:nativePrevious())+planeBase(pl);
    ivec2 v=(2*unpackMV(a[MV+idx]))>>ivec2(sx(pl),sy(pl));
    ivec2 pt=ivec2(origin)+(v>>3);
    sharpMC=phase11() && a[FILTER+idx]!=0;
    uvec2 ht=packedTaps((v.x&7)+(w==4?8:0)),vt=packedTaps((v.y&7)+(rows==4?8:0));
    if(((v.x|v.y)&7)==0){
        for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x)
            prediction[i]=int(a[ref+min(height-1,uint(pt.y)+i/w)*stride+uint(pt.x)+i%w]);
        return;
    }
    for(uint i=lane;i<w*(rows+7);i+=gl_WorkGroupSize.x){
        int x=pt.x+int(i%w),y=clamp(pt.y+int(i/w)-3,0,int(height)-1);
        uint line=ref+uint(y)*stride;
        int sum=0;
        if((v.x&7)==0)sum=int(a[line+x])*64;
        else [[unroll]] for(int k=0;k<8;k++)sum+=weight8(ht,k)*int(a[line+clamp(x+k-3,0,int(stride)-1)]);
        work[i]=(sum+2)>>2;
    }
    barrier();
    for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x){
        int sum=0;
        if((v.y&7)==0)sum=work[i+3*w]*64;
        else [[unroll]] for(int k=0;k<8;k++)sum+=weight8(vt,k)*work[i+k*w];
        prediction[i]=clamp((sum+512)>>10,0,MAX_PX);
    }
}

// Normalized distortion and rate are in units of the native quantizer step.
// Prefix costs include zeros up to the last retained coefficient.
void quantNative(uint idx,uint side,uint pl,uint w,uint rows,uint lane){
    uint area=w*rows,scale=frameScale(),at=coeffBase(idx,pl,side);
    uint q=uint(int(qp())+(aq()?4*qOffset(idx/64):0))+(DEPTH_SHIFT!=0?256:0);
    int dc=int(src[Dc_Qlookup+q]),ac=int(src[Ac_Qlookup+q]);
    bool rect=w!=rows;
    uint table=scanOffset(w,rect),limit=min((p.limit&255)*area/64,area==1024?(intraStage()?640u:384u):area);
    if(lane==0){endScore=0;lastNative=0;ends[pl]=0;}
    barrier();
    for(uint i=lane;i<area;i+=gl_WorkGroupSize.x){
        int step=i==0?dc:ac;
        int val=tx[i]*(area>256?2:1);
        int mag=abs(val)*64;
        if(mag>=32*step)atomicMax(lastNative,scanRank(w,rect,i)+1);
        tx[i]=(val<<2)|(int(mag>=42*step)+int(mag>=106*step)+int(mag>=170*step));
    }
    barrier();
    // Coefficients below half a step round to zero. A trailing run
    // of zeros cannot change the score of any preceding EOB candidate.
    limit=min(limit,lastNative);
    if(limit==0)return;
    uint chunk=(area+gl_WorkGroupSize.x-1)/gl_WorkGroupSize.x;
    uint begin=lane*chunk,stop=min(begin+chunk,limit);
    int sum=0;
    for(uint k=begin;k<stop;k++){
        uint i=src[table+k],x=i%w,y=i/w;
        int t=0;
        if(x+1<w)t+=tx[i+1]&3;
        if(y+1<rows)t+=tx[i+w]&3;
        if(x+1<w && y+1<rows)t+=tx[i+w+1]&3;
        if(x+2<w)t+=tx[i+2]&3;
        if(y+2<rows)t+=tx[i+2*w]&3;
        uint mag=min(4u,uint(t+1)/2),cls=positionClass(x,y);
        int value=tx[i]>>2,step=i==0?dc:ac;
        uint v=uint(abs(value)*64/step),r=(v+32)>>6;
        // v is already normalized by the native 10-bit step. Relax only
        // the luma AC deadzone, retaining the chroma and DC bit budgets.
        uint weight=rdLambda(pl,k);
        if(phase13() && DEPTH_SHIFT!=0 && pl==0 && k>=6)weight-=k<24?1:2;
        uint lambda=weight*scale,rate=zeroRate(cls,mag);
        int gain=0;
        if(r!=0){
            uint first=firstRate(cls,mag)+4*(4-mag);
            gain=r>7?4096:int(2*v*r)-int(64*r*r);
            if(r==1 && gain*256<int(lambda*first)){r=0;gain=0;}
            else rate+=first+(r<2?0:16*(1+findMSB(r)));
        }
        int score=clamp(gain-int(lambda*rate)/256,-1024,3071);
        sum+=score;
        work[k]=int((uint(score+1024)<<20)|(uint(value<0)<<19)|min(r,524287u));
    }
    prefixCost[lane]=sum;
    barrier();
    if(lane<gl_WorkGroupSize.x/8){
        int block=0;
        [[unroll]] for(uint i=0;i<8;i++)block+=prefixCost[lane*8+i];
        groupCost[lane]=block;
    }
    barrier();
    sum=0;
    for(uint i=0;i<lane/8;i++)sum+=groupCost[i];
    for(uint i=lane&~7u;i<lane;i++)sum+=prefixCost[i];
    uint best=0;
    for(uint k=begin;k<stop;k++){
        uint word=uint(work[k]);
        sum+=int(word>>20)-1024;
        if((word&524287)==0)continue;
        int score=sum-int((pl==0?LUMA_EOB_LAMBDA:CHROMA_LAMBDA)*scale*(2+findMSB(k+1)))/16;
        if(score>0)best=max(best,(uint(score)<<10)|k);
    }
    atomicMax(endScore,best);
    barrier();
    uint end=endScore==0?0:(endScore&1023)+1;
    if(end==0)return;
    if(lane==0)ends[pl]=end;
    for(uint k=lane;k<area;k+=gl_WorkGroupSize.x){
        uint i=src[table+k];
        int word=k<end?work[k]:0;
        int level=(word&524287)*((word&524288)!=0?-1:1);
        a[at+i]=uint(level);
        int d=clamp(sign(level)*((abs(level)*(i==0?dc:ac))>>int(area>256)),-TX_LIMIT,TX_LIMIT-1);
        tx[i]=rect?(d*2896+2048)>>12:d;
    }
    barrier();
}
void transformBlock(uvec2 b,uint side,uint id,uint lane){
    uint idx=cell(b);
    if(lane<4)energy[lane]=0;
    if(lane==0)txKind=0;
    barrier();
    for(uint pl=0;pl<3;pl++){
        uint w=side>>sx(pl),rows=side>>sy(pl),stride=p.w>>sx(pl);
        uvec2 origin=(b*8)>>uvec2(sx(pl),sy(pl));
        uint start=planeBase(pl)+origin.y*stride+origin.x;
        if(intraStage())predictNativeIntra(b,pl,start,stride,w,rows,lane);
        else predictNativeInter(idx,pl,origin,w,rows,lane);
        barrier();
        for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x){
            int r=nativeSource(start+i/w*stride+i%w)-prediction[i];
            tx[i]=4*r;
            if(multiTx!=0 && intraStage() && pl==0 && !wideTx())atomicAdd(energy[uint(i%w>=w/2)+2*uint(i/w>=rows/2)],uint(r*r)>>(2*DEPTH_SHIFT));
        }
        barrier();
        if(pl==0 && lane==0){
            if(!wideTx() && multiTx!=0 && intraStage())
                txKind=chooseTxType(uvec4(energy[0],energy[1],energy[2],energy[3]),side,false,chosen,idx);
            a[TX_TYPE+idx]=txKind;
        }
        barrier();
        uint kind=pl==0?txKind:phase13() && intraStage() && w==rows && w<=16?uvTxKind(uvChosen):0;
        if(lane<w)forwardColumn(0,lane,rows,kind,w,w!=rows);
        barrier();
        if(lane<rows)forwardRow(0,lane,w,kind,w,w!=rows);
        barrier();
        quantNative(idx,side,pl,w,rows,lane);
        if(ends[pl]==0){
            for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x)
                shared_a[nativeCurrent()+start+i/w*stride+i%w]=uint(prediction[i]);
            barrier();
            continue;
        }
        if(lane<rows)inverseRow(0,lane,w,kind,w,w!=rows);
        barrier();
        if(lane<w)inverseColumn(0,lane,rows,kind,w,w!=rows);
        barrier();
        for(uint i=lane;i<w*rows;i+=gl_WorkGroupSize.x)
            shared_a[nativeCurrent()+start+i/w*stride+i%w]=uint(tx[i]);
        barrier();
    }
    if(lane==0)a[EOB+idx]=ends[0]|(ends[1]<<10)|(ends[2]<<20);
}
