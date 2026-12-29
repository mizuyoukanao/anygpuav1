// AV1 EIGHTTAP_REGULAR, even phases of the 16-phase filters. Outer
// zeros omitted. Four-wide edge chroma uses the short filter.
// Shared memory limits how many groups run at once, so the prediction is
// packed to bytes unless compound needs its signed intermediate values.
#ifdef SOLO_EXT_FMT
const uint TX_WORDS=wideStage?1024:stageID==0 || stageID>=13?256:1;
shared int tx[TX_WORDS],prediction[TX_WORDS];
shared uint ends[3],dcPred[3];
int predicted(uint i){return prediction[i];}
#else
const uint TX_WORDS=wideStage?1536:stageID==0 || stageID>=13?384:1;
shared int tx[TX_WORDS],prediction[compoundEnable!=0 || TX_WORDS==1?TX_WORDS:TX_WORDS/4];
int predicted(uint i){return compoundEnable!=0?prediction[i]:(prediction[i>>2]>>(8*(i&3)))&255;}
uint predictedWord(uint i){
    if(compoundEnable==0)return uint(prediction[i>>2]);
    return uint(prediction[i])|(uint(prediction[i+1])<<8)|(uint(prediction[i+2])<<16)|(uint(prediction[i+3])<<24);
}
shared uint ends[3],dcPred[3],lastY,prevY;
uint scanTable(uint n){return n==32?Scan_32x32:n==16?Scan_16x16:n==8?Scan_8x8:Scan_4x4;}
uint planeBase(uint plane){return plane==0?0:p.w*p.height+(plane-1)*(p.w*p.height/4);}
uint mcReference;
uint refWord(uint address){
    uint i=mcReference+address/4,s=8*(address%4);
    return s==0?a[i]:((a[i]>>s)|(a[i+1]<<(32-s)));
}
// Fractions are quarters of a luma pixel. Each chroma fraction is one
// eighth, so a pair of byte lanes can be interpolated without carries.
uint bilinear(uint addr,uint stride,uint dx,uint dy){
    uint tl=refWord(addr);
    if((dx|dy)==0)return tl;
    uint tr=refWord(addr+uint(dx!=0)),bl=refWord(addr+uint(dy!=0)*stride);
    uint br=refWord(addr+uint(dy!=0)*stride+uint(dx!=0));
    const uint mask=0x00ff00ffu;
    uint c0=(8-dx)*(8-dy),c1=dx*(8-dy),c2=(8-dx)*dy,c3=dx*dy;
    uint even=(tl&mask)*c0+(tr&mask)*c1+(bl&mask)*c2+(br&mask)*c3;
    uint odd=((tl>>8)&mask)*c0+((tr>>8)&mask)*c1+((bl>>8)&mask)*c2+((br>>8)&mask)*c3;
    return (((even+0x200020u)>>6)&mask)|((((odd+0x200020u)>>6)&mask)<<8);
}
#endif
// Horizontal pass includes the five halo rows needed by the vertical pass.
// Maximum scratch is 32*37 + 2*16*21 signed values, two in each word. The
// Phase 10 quantizer reuses it, one word per coefficient in scan order.
const uint LINE_WORDS=stageID>=13 && tapFilter!=0?(stageID==17?928:272):1;
// Phase 11 can choose the eight-tap SHARP filter, with seven halo rows.
const uint TAPS=(featureFlags2&1u)!=0?8:6,HALO=TAPS-1;
shared int lines[(featureFlags>>31)!=0?TX_WORDS:LINE_WORDS];
int lineAt(uint i){return bitfieldExtract(lines[i>>1],int(16*(i&1)),16);}
uint lineBase(uint pl,uint side){return pl==0?0:side*(side+HALO)+(pl-1)*(side/2)*(side/2+HALO);}
// Pitches include the five halo samples and up to three alignment bytes.
// Replicate the outermost pixel in words beyond either image edge.
// Reuse transform memory before the prediction barrier.
// Halved taps fit signed bytes: k = 0..3 in x, 4..5 in y.
// 0 regular, 1 smooth, 2 sharp (the AV1 switchable filter symbols).
uint mcFilter=0;
uvec2 packedTaps(int phase){
    uvec2 t=uvec2(0);
#ifndef SOLO_EXT_FMT
    if(phase11())
#endif
    {
        if(phase<8 && mcFilter==2)return sharpTaps(phase);
        if(mcFilter==1)return smoothTaps(phase);
        [[unroll]] for(int k=0;k<6;k++)t[(k+1)>>2]|=uint((tap(phase,k)>>1)&255)<<(8*((k+1)&3));
        return t;
    }
    [[unroll]] for(int k=0;k<4;k++)t.x|=uint((tap(phase,k)>>1)&255)<<(8*k);
    [[unroll]] for(int k=4;k<6;k++)t.y|=uint((tap(phase,k)>>1)&255)<<(8*k-32);
    return t;
}
int filterSix(uint lo,uint hi,uvec2 taps){
#ifdef SOLO_DP4A
    // Bias the pixels to signed bytes. The halved taps sum to 64.
    if(phase11())return dot4(int(lo^0x80808080u),int(taps.x))+dot4(int(hi^0x80808080u),int(taps.y))+8192;
    return dot4(int(lo^0x80808080u),int(taps.x))+dot4(int((hi&0xffffu)^0x8080u),int(taps.y))+8192;
#else
    int sum=0;
    [[unroll]] for(int k=0;k<4;k++)sum+=int((lo>>(8*k))&255)*bitfieldExtract(int(taps.x),8*k,8);
    [[unroll]] for(int k=0;k<int(TAPS)-4;k++)sum+=int((hi>>(8*k))&255)*bitfieldExtract(int(taps.y),8*k,8);
    return sum;
#endif
}
int filterEight(uint lo,uint hi,uvec2 taps){
#ifdef SOLO_DP4A
    return dot4(int(lo^0x80808080u),int(taps.x))+dot4(int(hi^0x80808080u),int(taps.y))+8192;
#else
    int sum=0;
    [[unroll]] for(int k=0;k<4;k++)sum+=int((lo>>(8*k))&255)*bitfieldExtract(int(taps.x),8*k,8);
    [[unroll]] for(int k=0;k<4;k++)sum+=int((hi>>(8*k))&255)*bitfieldExtract(int(taps.y),8*k,8);
    return sum;
#endif
}
uvec2 polishTaps(int phase,uint kind){mcFilter=kind;return packedTaps(phase);}
uint haloPitch(uint uv){return phase11()?(wideTx()?(uv==0?44:28):uv==0?28:20):wideTx()?(uv==0?40:24):uv==0?24:16;}
uint haloBase(uint pl){if(phase11())return pl==0?0:wideTx()?44*39+(pl-1)*28*23:28*23+(pl-1)*20*15;if(wideTx())return pl==0?0:40*37+(pl-1)*24*21;return pl==0?0:24*21+(pl-1)*16*13;}
#ifdef SOLO_EXT_FMT
uint reconstructed(uint pos){return shared_a[nativeCurrent()+pos];}
#else
void horizontalMC(uvec2 b,uint side,ivec2 mv,uint lane){
    [[unroll]] for(uint pl=0;pl<3;pl++){
        uint uv=uint(pl!=0),n=side>>uv,pitch=haloPitch(uv);
        ivec2 size=ivec2(p.w,p.height-(p.limit>>8))>>uv,v=uv==0?2*mv:mv;
        if(((v.x|v.y)&7)==0)continue;
        ivec2 origin=ivec2(b)*(8>>uv)+(v>>3)-int(TAPS/2-1);
        for(uint j=lane;j<(n+HALO)*(pitch/4);j+=gl_WorkGroupSize.x){
            int y=clamp(origin.y+int(j/(pitch/4)),0,size.y-1);
            int x=(origin.x>>2)+int(j%(pitch/4));
            uint pos=planeBase(pl)/4+y*(size.x/4)+clamp(x,0,size.x/4-1);
            uint word=a[mcReference+pos];
            if(x<0)word=(word&255)*0x01010101u;
            if(x>=size.x/4)word=(word>>24)*0x01010101u;
            tx[haloBase(pl)/4+j]=int(word);
        }
    }
    barrier();
    [[unroll]] for(uint pl=0;pl<3;pl++){
        uint uv=uint(pl!=0),n=side>>uv,pitch=haloPitch(uv);
        ivec2 v=uv==0?2*mv:mv;
        if(((v.x|v.y)&7)==0)continue;
        uint left=haloBase(pl)+uint(((v.x>>3)-int(TAPS/2-1))&3);
        int coeff=(n==4?8:0)+(v.x&7);
        uint start=(v.y&7)==0?(TAPS/2-1)*n:0,stop=(v.y&7)==0?(n+TAPS/2-1)*n:(n+HALO)*n;
        // The outer taps of the REGULAR filter are zero.
        if(phase11() && mcFilter!=2 && (v.y&7)!=0){start+=n;stop-=n;}
        uvec2 taps=packedTaps(coeff);
        // Two neighbouring samples need at most nine bytes, three words.
        for(uint j=start+2*lane;j<stop;j+=2*gl_WorkGroupSize.x){
            uint at=left+(j>>findMSB(n))*pitch+(j&(n-1)),shift=8*(at&3);
            uint w0=uint(tx[at>>2]),w1=uint(tx[(at>>2)+1]),w2=uint(tx[(at>>2)+2]);
            if(shift!=0){w0=(w0>>shift)|(w1<<(32-shift));w1=(w1>>shift)|(w2<<(32-shift));}
            int even=(filterSix(w0,w1,taps)+2)>>2;
            if(phase11() && shift!=0)w2>>=shift;
            int odd=(filterSix((w0>>8)|(w1<<24),phase11()?(w1>>8)|(w2<<24):w1>>8,taps)+2)>>2;
            lines[(lineBase(pl,side)+j)>>1]=(even&65535)|(odd<<16);
        }
    }
}
// Two horizontally adjacent pixels. Bit 13 biases the products positive.
ivec2 verticalMC(uint pl,uint side,uint i,ivec2 mv){
    uint n=side>>uint(pl!=0),at=lineBase(pl,side)+i;
    int phase=((pl==0?2:1)*mv.y)&7;
    ivec2 sum=ivec2(0);
    if(phase==0){
        int word=lines[(at+(TAPS/2-1)*n)>>1];
        return clamp((ivec2(bitfieldExtract(word,0,16),word>>16)+8)>>4,ivec2(0),ivec2(255));
    }
    int coeff=(n==4?8:0)+phase;
    if(phase11()){
        uvec2 taps=packedTaps(coeff);
        [[unroll]] for(int k=0;k<8;k++){
            if((k==0 || k==7) && mcFilter!=2)continue;
            int word=lines[(at+k*n)>>1];
            sum+=bitfieldExtract(int(taps[k>>2]),8*(k&3),8)*ivec2(bitfieldExtract(word,0,16),word>>16);
        }
        return clamp((sum+512)>>10,ivec2(0),ivec2(255));
    }
    [[unroll]] for(int k=0;k<6;k++){
        int word=lines[(at+k*n)>>1];
        sum+=tap(coeff,k)*ivec2(bitfieldExtract(word,0,16),word>>16);
    }
    return clamp((sum+1024)>>11,ivec2(0),ivec2(255));
}
// AV1 compound predictors retain four fractional bits after round_0=3,
// round_1=7. The common offset cancels in the signed representation.
int compoundPixel(uint pl,uint side,uint i,uint pos,uint w,ivec2 mv){
    ivec2 v=pl==0?2*mv:mv;
    int dx=v.x&7,dy=v.y&7;
    uint addr=pos+uint((v.y>>3)*int(w)+(v.x>>3));
    if((dx|dy)==0)return int(routePixel(mcReference,addr))*16;
    if(tapFilter==0){
        uint k=uint(dx!=0),j=addr+uint(dy!=0)*w;
        int t=(8-dx)*int(routePixel(mcReference,addr))+dx*int(routePixel(mcReference,addr+k));
        int b=(8-dx)*int(routePixel(mcReference,j))+dx*int(routePixel(mcReference,j+k));
        return ((8-dy)*t+dy*b+2)>>2;
    }
    uint at=lineBase(pl,side)+i,n=side>>uint(pl!=0);
    if(phase11()){
        // Eight-tap halo: the block row sits at halo index 3 and the line is x16.
        if(dy==0)return lineAt(at+3*n);
        uvec2 taps=packedTaps(dy);
        int sum=0;
        [[unroll]] for(int k=0;k<8;k++){
            if((k==0 || k==7) && mcFilter!=2)continue;
            sum+=bitfieldExtract(int(taps[k>>2]),8*(k&3),8)*lineAt(at+k*n);
        }
        return (sum+32)>>6;
    }
    if(dy==0)return lineAt(at+2*n);
    int sum=0;
    [[unroll]] for(int k=0;k<6;k++)sum+=tap(dy,k)*lineAt(at+k*n);
    return (sum+64)>>7;
}
uint reconstructed(uint pos){
    // Within one group of the tile pass, neighbours come from earlier barriers.
    if(tilePass())return (shared_a[current()+pos/4]>>(8*(pos&3)))&255;
    return (a[current()+pos/4]>>(8*(pos&3)))&255;
}
#endif
// Smooth predictor weights of all sizes; those of size n start at n - 4.
shared uint smoothWeight[intraOnly?64:1];
shared uint edges[64],corner,chosen;
shared uint modeCosts[7];
shared uint uvEdges[64],uvCorner[2],uvChosen,uvCosts[5];
int predictUV(uint mode,uint pl,uint n,uint i){
    if(mode==0)return int(dcPred[pl]);
    uint x=i%n,y=i/n,base=(pl-1)*32;
    int l=int(uvEdges[base+y]),t=int(uvEdges[base+16+x]);
    if(mode>=9 && mode<=11){
        int wx=int(smoothWeight[n-4+x]),wy=int(smoothWeight[n-4+y]);
        if(mode==10)return (wy*t+(256-wy)*int(uvEdges[base+n-1])+128)>>8;
        if(mode==11)return (wx*l+(256-wx)*int(uvEdges[base+16+n-1])+128)>>8;
        return (wx*l+(256-wx)*int(uvEdges[base+16+n-1])+wy*t+(256-wy)*int(uvEdges[base+n-1])+256)>>9;
    }
    int c=int(uvCorner[pl-1]),dl=abs(t-c),dt=abs(l-c),dc=abs(l+t-2*c);
    return dl<=dt && dl<=dc?l:dt<=dc?t:c;
}
uint uvTxKind(uint uv){return uv==0?0u:uv==10?1u:uv==11?2u:3u;}
int predictY(uint mode,uint n,uint i){
    if(mode==0)return int(dcPred[0]);
    uint x=i%n,y=i/n;
    int l=int(edges[y]),t=int(edges[32+x]);
    if(mode==1)return t;
    if(mode==2)return l;
    if(mode>=9 && mode<=11){
        int wx=int(smoothWeight[n-4+x]),wy=int(smoothWeight[n-4+y]);
        if(mode==10)return (wy*t+(256-wy)*int(edges[n-1])+128)>>8;
        if(mode==11)return (wx*l+(256-wx)*int(edges[32+n-1])+128)>>8;
        return (wx*l+(256-wx)*int(edges[32+n-1])+wy*t+(256-wy)*int(edges[n-1])+256)>>9;
    }
    int c=int(corner),dl=abs(t-c),dt=abs(l-c),dc=abs(l+t-2*c);
    return dl<=dt && dl<=dc?l:dt<=dc?t:c;
}
const uint intraModes[7]=uint[](0,1,2,9,12,10,11);
// The two edges use disjoint lanes. Each contributes one clipped
// sample, independently of the causal order used by the entropy pass.
#ifdef SOLO_EXT_FMT
#include "solo_axes_ext.glsl"
#else
void intraDC(uvec2 b,uint side,uint lane){
    uint width=wideTx()?32:16,k=lane%(width*2);
    uint plane=k<width?0:k<width*3/2?1:2,uv=uint(plane!=0);
    uint n=side>>uv,j=k&((width>>uv)-1);
    uvec2 local=tileLocal(b);
    if(lane<60)smoothWeight[lane]=src[lane<4?Sm_Weights_Tx_4x4+lane:lane<12?Sm_Weights_Tx_8x8+lane-4:lane<28?Sm_Weights_Tx_16x16+lane-12:Sm_Weights_Tx_32x32+lane-28];
    if(lane<7)modeCosts[lane]=0;
    if(lane<5)uvCosts[lane]=0;
    for(uint axis=lane/(2*width);axis<2;axis+=gl_WorkGroupSize.x/(2*width)){
    if(plane==0 && j<n){
        uint pos=(b.y*p.w+b.x)*8;
        uint left=local.x!=0?reconstructed(pos-1):129;
        uint top=local.y!=0?reconstructed(pos-p.w):127;
        edges[axis*32+j]=axis==0?(local.x!=0?reconstructed(pos+j*p.w-1):local.y!=0?top:129)
            :(local.y!=0?reconstructed(pos-p.w+j):local.x!=0?left:127);
        if(lane==0 && axis==0)corner=local.x!=0 && local.y!=0?reconstructed(pos-p.w-1):local.x!=0?left:top;
    }
    if(j<n && local[axis]!=0){
        uint w=p.w>>uv,pos=planeBase(plane)+(b.y*w+b.x)*(8>>uv);
        atomicAdd(dcPred[plane],reconstructed(axis==0?pos+j*w-1:pos-w+j));
    }
    if(qualityPlus() && plane!=0 && j<n){
        uint w=p.w>>1,pos=planeBase(plane)+(b.y*w+b.x)*4;
        uint left=local.x!=0?reconstructed(pos-1):129;
        uint top=local.y!=0?reconstructed(pos-w):127;
        uint base=(plane-1)*32;
        uvEdges[base+axis*16+j]=axis==0?(local.x!=0?reconstructed(pos+j*w-1):local.y!=0?top:129)
            :(local.y!=0?reconstructed(pos-w+j):local.x!=0?left:127);
        if(j==0 && axis==0)uvCorner[plane-1]=local.x!=0 && local.y!=0?reconstructed(pos-w-1):local.x!=0?left:top;
    }
    }
    barrier();
    if(lane<3){
        uint count=(side>>uint(lane!=0))*(uint(local.x!=0)+uint(local.y!=0));
        dcPred[lane]=count==0?128:(dcPred[lane]+count/2)/count;
    }
    barrier();
    const uint thin=phase11() && side>8?2:1;
    const bool hadamard=phase11() && !lowLatency();
    if(advanced()){
        // Each aligned source word is shared by all predictors.
        // Each partial sum fits 16 bits, including the full 16x16 SAD.
        // Phase 11 tests a checkerboard of the block, above 720 rows with
        // Hadamard-transformed 4x4 residuals.
        uvec3 sum=uvec3(0);
        uvec2 sExtra=uvec2(0);
        if(hadamard)for(uint t=lane;t<side*side/32;t+=gl_WorkGroupSize.x){
            uint i=2*t+((8*t/side)&1),bx=4*(i%(side/4)),by=4*(i/(side/4));
            uint words[4];
            [[unroll]] for(uint y=0;y<4;y++)words[y]=src[SRC+(b.y*8+by+y)*(p.w/4)+2*b.x+bx/4];
            [[unroll]] for(uint m=0;m<7;m++){
                ivec4 d[4];
                [[unroll]] for(uint y=0;y<4;y++)[[unroll]] for(uint x=0;x<4;x++)
                    d[y][x]=int((words[y]>>(8*x))&255)-predictY(intraModes[m],side,(by+y)*side+bx+x);
                [[unroll]] for(uint y=0;y<4;y++){
                    ivec2 u=d[y].xy+d[y].zw,v=d[y].xy-d[y].zw;
                    d[y]=ivec4(u.x+u.y,u.x-u.y,v.x+v.y,v.x-v.y);
                }
                ivec4 e0=d[0]+d[2],e1=d[1]+d[3],e2=d[0]-d[2],e3=d[1]-d[3];
                ivec4 z=abs(e0+e1)+abs(e0-e1)+abs(e2+e3)+abs(e2-e3);
                atomicAdd(modeCosts[m],uint(z.x+z.y+z.z+z.w)/thin);
            }
        }else for(uint t=lane;t<side*side/4/thin;t+=gl_WorkGroupSize.x){
            uint j=thin*t+(thin-1)*((8*t/side)&1);
            uint pos=(b.y*8+4*j/side)*(p.w/4)+2*b.x+j%(side/4);
            uint word=src[SRC+pos];
            [[unroll]] for(uint k=0;k<4;k++){
                int px=int((word>>(8*k))&255);
                uint i=4*j+k;
                sum.x+=uint(abs(px-predictY(0,side,i)))+(uint(abs(px-predictY(1,side,i)))<<16);
                sum.y+=uint(abs(px-predictY(2,side,i)))+(uint(abs(px-predictY(9,side,i)))<<16);
                sum.z+=uint(abs(px-predictY(12,side,i)));
                if(phase9()){
                    sExtra.x+=uint(abs(px-predictY(10,side,i)));
                    sExtra.y+=uint(abs(px-predictY(11,side,i)));
                }
            }
        }
        if(hadamard){
        }else if(wideTx()){
            atomicAdd(modeCosts[0],sum.x&65535);atomicAdd(modeCosts[1],sum.x>>16);
            atomicAdd(modeCosts[2],sum.y&65535);atomicAdd(modeCosts[3],sum.y>>16);
            atomicAdd(modeCosts[4],sum.z);
        }else{
            tx[lane]=int(sum.x);tx[lane+64]=int(sum.y);tx[lane+128]=int(sum.z);
            barrier();
            if(lane<24){
                uint total=0;
                for(uint i=lane%8;i<gl_WorkGroupSize.x;i+=8)total+=uint(tx[64*(lane/8)+i]);
                tx[64*(lane/8)+lane%8]=int(total);
            }
            barrier();
            if(lane<5){
                uint total=0;
                [[unroll]] for(uint i=0;i<8;i++)total+=uint(tx[64*(lane/2)+i]);
                modeCosts[lane]=(total>>(16*(lane&1)))&65535;
            }
        }
        if(phase9() && !hadamard){
            atomicAdd(modeCosts[5],sExtra.x);
            atomicAdd(modeCosts[6],sExtra.y);
        }
        barrier();
    }
    if(qualityPlus() && advanced()){
        uint cn=side/2,carea=cn*cn;
        uvec3 usum=uvec3(0);
        uvec2 vsum=uvec2(0);
        for(uint p2=1;p2<=2;p2++){
            uint w2=p.w>>1;
            for(uint t=lane;t<carea/4/thin;t+=gl_WorkGroupSize.x){
                uint j=thin*t+(thin-1)*((8*t/cn)&1);
                uint pos=planeBase(p2)/4+(b.y*4+4*j/cn)*(w2/4)+b.x+j%(cn/4);
                uint word=src[SRC+pos];
                [[unroll]] for(uint k=0;k<4;k++){
                    int px=int((word>>(8*k))&255);
                    uint i=4*j+k;
                    usum.x+=uint(abs(px-predictUV(0,p2,cn,i)));
                    usum.y+=uint(abs(px-predictUV(9,p2,cn,i)));
                    usum.z+=uint(abs(px-predictUV(12,p2,cn,i)));
                    if(phase9()){
                        vsum.x+=uint(abs(px-predictUV(10,p2,cn,i)));
                        vsum.y+=uint(abs(px-predictUV(11,p2,cn,i)));
                    }
                }
            }
        }
        atomicAdd(uvCosts[0],usum.x);
        atomicAdd(uvCosts[1],usum.y);
        atomicAdd(uvCosts[2],usum.z);
        if(phase9()){
            atomicAdd(uvCosts[3],vsum.x);
            atomicAdd(uvCosts[4],vsum.y);
        }
        barrier();
    }
    if(lane==0){
        uint best=0;
        uint nModes=phase9()?7u:5u;
        for(uint i=1;i<nModes;i++)if(modeCosts[i]+(i<=2?side*2:side)/thin<modeCosts[best])best=i;
        chosen=local==uvec2(0)?0:intraModes[best];
        uvChosen=0;
        if(qualityPlus() && local!=uvec2(0)){
            uint ub=0;
            if(uvCosts[1]+side/thin<uvCosts[ub])ub=1;
            if(uvCosts[2]+side/thin<uvCosts[ub])ub=2;
            if(phase9()){
                if(uvCosts[3]+side/thin<uvCosts[ub])ub=3;
                if(uvCosts[4]+side/thin<uvCosts[ub])ub=4;
            }
            uvChosen=ub==0?0:ub==1?9:ub==2?12:ub==3?10:11;
        }
        a[INTRA+cell(b)]=(chosen+1)|(uvChosen<<8);
    }
}
#include "solo_axes.glsl"
#endif
// Phase 7B hook. e = TL, TR, BL, BR squared residual energy (sample units).
shared uint energy[4],txKind;
uint chooseTxType(uvec4 e,uint side,bool isInter,uint mode,uint idx){
    if(jevV2!=0){
        uint total=e.x+e.y+e.z+e.w;
        ivec4 x=ivec4(e*255/max(total,1u));
        ivec4 y=ivec4(findMSB(total+1)*10,qp(),side*8,isInter?255:min(mode*32,254u));
        uint pick=0,r=2635120+14*(idx/4);
        bool trace=p.trace!=0 && (idx&3)==0;
        int best=-2147483647;
        [[unroll]] for(uint k=0;k<5;k++){
            int score=jevScore2(4+k,x,y);
            if(trace)h[r+8+k]=uint(score);
            if((!isInter || k!=4) && score>best){best=score;pick=k;}
        }
        if(trace){
            for(uint j=0;j<4;j++){h[r+j]=uint(x[j]);h[r+4+j]=uint(y[j]);}
            h[r+13]=1+pick;
        }
        return pick;
    }
    uint ratio=isInter?(p.flags>>25):3;
    uint bottom=e.z+e.w,top=e.x+e.y,right=e.y+e.w,left=e.x+e.z;
    uint step=src[Ac_Qlookup+qp()];
    if(bottom+top<step*step*side/8)return 0;
    return uint(bottom>(!isInter && mode==1?2:ratio)*top)
         | (uint(right>(!isInter && mode==2?2:ratio)*left)<<1);
}
// Frames that later ones predict from for longer keep more detail.
uint frameScale(){
    uint pos=p.frame%p.gop;
    uint s=pos==0?6:pos%16==0?12:16;
    // Experiment bit 3: keep more detail (RDOQ lambda 7/8).
    if((featureFlags&8)!=0)s=s*7/8;
    // Experiment bit 10: RDOQ lambda 9/8.
    if((featureFlags2&1024u)!=0)s=s*9/8;
    return s;
}
// Tuned on VMAF, PSNR and SSIM together: luma bits cost more at high frequencies,
// where the loss is least visible, and little for the first few.
const uint LUMA_EOB_LAMBDA=3,CHROMA_LAMBDA=18;
uint rdLambda(uint pl,uint rank){return pl!=0?CHROMA_LAMBDA:rank<6?2:rank<24?7:rank<96?15:28;}
// Phase 10 rate-distortion quantizer. Every step is data parallel:
//  1. provisional magnitudes give each coefficient the AV1 neighbourhood
//     context it would be coded with;
//  2. a coefficient survives if its distortion gain pays for its bits in that
//     context, including what a nonzero adds to its neighbours' contexts;
//  3. a segmented prefix sum over scan order picks the best end of block.
// Gains are in 1/64 of a squared quantizer step, rates in 1/16 bit.
// Provisional magnitudes sit in the low bits of tx, and scan-ordered scores
// replace the consumed interpolation lines, to keep shared memory small.
// Rate of a zero / extra rate of the first nonzero magnitude and sign, by
// position class (DC, x+y==1, x+y<4, rest) and neighbourhood magnitude 0..4.
uint zeroRate(uint cls,uint mag){
    uint v=cls==0?0x20202020u:cls==1?0x2a201307u:cls==2?0x251b0f04u:0x1e140a01u;
    return mag<4?(v>>(8*mag))&255u:(cls==0?32u:cls==1?55u:cls==2?48u:41u);
}
uint firstRate(uint cls,uint mag){
    uint v=cls==0?0x0d0d0d0du:cls==1?0x030c1229u:cls==2?0x0409173au:0x070f214fu;
    return mag<4?(v>>(8*mag))&255u:(cls==0?13u:cls==1?2u:cls==2?2u:3u);
}
uint positionClass(uint x,uint y){return x+y==0?0u:x+y==1?1u:x+y<4?2u:3u;}
#ifndef SOLO_EXT_FMT
shared int chunkSum[96],groupSum[12];
shared uint bestEnd[3],lastRank[3];
uint inverseScan(uint dim){return dim==32?Inv_Scan_32x32:dim==16?Inv_Scan_16x16:dim==8?Inv_Scan_8x8:Inv_Scan_4x4;}
void quantize10(uint idx,uint side,uint lane,bool isInter){
    uint area=side*side,m=area/64,scale=frameScale();
    // The signalled per-SB delta_q must steer the quantizer and reconstruction.
    uint q=aq()?uint(int(qp())+4*qOffset(idx/64)):qp();
    int dc=int(src[Dc_Qlookup+q]),ac=int(src[Ac_Qlookup+q]);
    if(lane<3){bestEnd[lane]=0;ends[lane]=0;lastRank[lane]=0;}
    barrier();
    for(uint j=lane;j<area*3/2;j+=gl_WorkGroupSize.x){
        uint pl=j<area?0:1+uint(j>=area+area/4),dim=pl==0?side:side/2,pos=j&(dim*dim-1);
        int v=abs(tx[j])*(dim==32?128:64),step=pos==0?dc:ac;
        if(v>=32*step){
            uint rank=src[inverseScan(dim)+pos];
            if(rank<(dim==32?(isInter?384u:640u):1024u))atomicMax(lastRank[pl],rank+1);
        }
        tx[j]=(tx[j]<<2)|(int(v>=42*step)+int(v>=106*step)+int(v>=170*step));
    }
    barrier();
    // Most static blocks quantize to nothing. No reader looks past the EOB.
    if((lastRank[0]|lastRank[1]|lastRank[2])==0)return;
    // Reciprocals replace a division per coefficient. |value| <= 2^16.
    uvec2 shift=uvec2(findMSB(uint(dc)),findMSB(uint(ac)))+10;
    uvec2 inverse=uvec2(64u<<shift.x,64u<<shift.y)/uvec2(dc,ac);
    // Scan order stops at the last coefficient that can survive.
    for(uint pl=0;pl<3;pl++){
        uint dim=pl==0?side:side/2,base=pl==0?0:area+(pl-1)*(area/4);
        for(uint rank=lane;rank<lastRank[pl];rank+=gl_WorkGroupSize.x){
            uint pos=src[scanTable(dim)+rank],x=pos&(dim-1),y=pos>>findMSB(dim),j=base+pos;
            int sum=0;
            if(x+1<dim)sum+=tx[j+1]&3;
            if(y+1<dim)sum+=tx[j+dim]&3;
            if(x+1<dim && y+1<dim)sum+=tx[j+dim+1]&3;
            if(x+2<dim)sum+=tx[j+2]&3;
            if(y+2<dim)sum+=tx[j+2*dim]&3;
            uint mag=min(4u,uint(sum+1)/2),cls=positionClass(x,y);
            uint value=uint(abs(tx[j]>>2))*(dim==32?2:1);
            uint v=(value*(pos==0?inverse.x:inverse.y))>>(pos==0?shift.x:shift.y);
            uint lambda=rdLambda(pl,rank)*scale;
            uint r=(v+32)>>6;
            uint rate=zeroRate(cls,mag);
            int gain=0;
            if(r!=0){
                uint first=firstRate(cls,mag)+4*(4-mag);
                // Larger levels saturate the clamped score below.
                gain=r>7?4096:int(2*v*r)-int(64*r*r);
                if(r==1 && gain*256<int(lambda*first)){r=0;gain=0;}
                else rate+=first+(r<2?0:16*(1+findMSB(r)));
            }
            int score=clamp(gain-int(lambda*rate)/256,-1024,3071);
            lines[base+rank]=int((uint(score+1024)<<20)|(uint(tx[j]<0)<<19)|min(r,(1u<<19)-1));
        }
    }
    barrier();
    for(uint c=lane;c<96;c+=gl_WorkGroupSize.x){
        uint pl=c<64?0:c<80?1:2,first=(c-(pl==0?0:pl==1?64:80))*m;
        int sum=0;
        for(uint i=0;i<m && first+i<lastRank[pl];i++)sum+=int(uint(lines[c*m+i])>>20)-1024;
        chunkSum[c]=sum;
    }
    barrier();
    if(lane<12){
        int sum=chunkSum[8*lane];
        [[unroll]] for(uint i=1;i<8;i++){sum+=chunkSum[8*lane+i];chunkSum[8*lane+i]=sum;}
    }
    barrier();
    if(lane<3){
        uint g=lane==0?0:6+2*lane,n=lane==0?8:2;
        int sum=0;
        for(uint i=0;i<n;i++){groupSum[g+i]=sum;sum+=chunkSum[8*(g+i)+7];}
    }
    barrier();
    for(uint c=lane;c<96;c+=gl_WorkGroupSize.x){
        uint pl=c<64?0:c<80?1:2,first=(c-(pl==0?0:pl==1?64:80))*m,best=0;
        int sum=groupSum[c/8]+((c&7)!=0?chunkSum[c-1]:0);
        uint lambda=(pl==0?LUMA_EOB_LAMBDA:CHROMA_LAMBDA)*scale;
        for(uint i=0;i<m && first+i<lastRank[pl];i++){
            uint word=uint(lines[c*m+i]);
            sum+=int(word>>20)-1024;
            if((word&0x7ffffu)==0)continue;
            uint k=first+i+1;
            int score=sum-int(lambda*(2+findMSB(k)))/16;
            if(score>0)best=max(best,(uint(score)<<10)|(k-1));
        }
        if(best!=0)atomicMax(bestEnd[pl],best+1);
    }
    barrier();
    if(lane<3)ends[lane]=bestEnd[lane]==0 ?0:((bestEnd[lane]-1)&1023)+1;
    for(uint j=lane;j<area*3/2;j+=gl_WorkGroupSize.x)tx[j]=0;
    barrier();
    for(uint pl=0;pl<3;pl++){
        uint dim=pl==0?side:side/2,base=pl==0?0:area+(pl-1)*(area/4);
        for(uint rank=lane;rank<ends[pl];rank+=gl_WorkGroupSize.x){
            int word=lines[base+rank],level=word&0x7ffff;
            tx[base+src[scanTable(dim)+rank]]=(word&0x80000)!=0?-level:level;
        }
    }
    barrier();
    for(uint j=lane;j<area*3/2;j+=gl_WorkGroupSize.x){
        uint dim=j<area?side:side/2,pos=j&(dim*dim-1);
        int level=tx[j];
        a[COEFF+idx*96+j]=uint(level);
        if(level!=0)tx[j]=clamp(sign(level)*((abs(level)*(pos==0?dc:ac))>>int(dim==32)),-32768,32767);
    }
    barrier();
}
#endif
void transformBlock(uvec2 b,uint side,uint id,uint lane);
void transform(uint id,uint lane){
    uvec2 b;
    bool isInter=!intraStage();
    if(isInter){
        if(stageID==18){
            uint k=gl_WorkGroupID.y;
            b=job(a[CHILD_JOBS+id])+uvec2(k&1,k>>1);
        }else b=job(stageID==17?a[WIDE_JOBS+id]:id);
        if(stageID==13 && routed() && a[ROUTE+cell(b)]!=2)return;
        if(a[INTRA+cell(b)]!=0)return;
    }else if(stageID==19){
        b=job(a[WIDE_JOBS+id]);
        uvec2 pos=tileLocal(b)/2;
        if(pos.x+pos.y+1!=p.stage)return;
    }else if(inter())b=job(a[LISTS+768*(p.stage-1)+id]);
    else{
        uint tileID=id/(4*th()),row=id%(4*th());
        uvec2 tile=uvec2(tileID%tileCols(),tileID/tileCols());
        uvec2 origin=tileOrigin(tile),end=tileOrigin(tile+1);
        uint y=origin.y+row*2;
        // A 32x32 reads one more 16x16 neighbour along each axis.
        // Encode at diagonal x+y+1 before either successor at x+y+2.
        uint diagonal=p.stage;
        if(y>=min(end.y,p.height/8) || row>diagonal)return;
        uint x=(diagonal-row)*(y+1==p.height/8?1:2);
        if(x+origin.x>=end.x)return;
        b=uvec2(origin.x+x,y);
        if(coded32()){
            bool big=span(b)==2 && a[ROUTE+cell(b)]==4;
            if(big)return;
        }
    }
    transformBlock(b,wideTx()?32:stageID==13?16:(stageID==14 || stageID==18)?8:span(b)*8,id,lane);
}
#ifdef SOLO_EXT_FMT
#include "solo_v2_ext_tx.glsl"
#else
void transformBlock(uvec2 b,uint side,uint id,uint lane){
    const bool isInter=!intraStage();
    uint idx=cell(b),area=side*side;
    bool pair=compoundEnable!=0 && isInter && refId(idx)==2;
    mcReference=isInter && refId(idx)==1?GOLDEN:previous();
    ivec2 mv=unpackMV(a[MV+idx]);
    if(phase11() && isInter)mcFilter=a[FILTER+idx];
    if(teacher() && stageID==17)mv=unpackMV(a[CONSENSUS+a[WIDE_JOBS+id]]);
    if(lane==0){lastY=0;prevY=0;txKind=0;}
    if((multiTx==1 || (multiTx==2 && !isInter)) && lane<4)energy[lane]=0;
    if(lane<3){
        ends[lane]=0;
        dcPred[lane]=0;
    }
    if(!isInter){barrier();intraDC(b,side,lane);}
    if(pair){
        mcReference=GOLDEN;
        ivec2 gmv=unpackMV(a[MV2+idx]);
        if(tapFilter!=0 && ((gmv.x|gmv.y)&7)!=0)horizontalMC(b,side,gmv,lane);
        barrier();
        for(uint j=lane;j<area*3/2;j+=gl_WorkGroupSize.x){
            uint pl=j<area?0:1+uint(j>=area+area/4),uv=uint(pl!=0);
            uint n=side>>uv,i=j&(n*n-1),w=p.w>>uv;
            uint pos=planeBase(pl)+(b.y*(8>>uv)+i/n)*w+b.x*(8>>uv)+i%n;
            prediction[j]=compoundPixel(pl,side,i,pos,w,gmv);
        }
        barrier();
        mcReference=previous();
    }
    bool useTaps=isInter && tapFilter!=0 && ((mv.x|mv.y)&7)!=0;
    if(useTaps)horizontalMC(b,side,mv,lane);
    barrier();
    for(uint j=4*lane;j<area*3/2;j+=4*gl_WorkGroupSize.x){
        uint pl=j<area?0:1+uint(j>=area+area/4),uv=uint(pl!=0);
        uint n=side>>uv,i=j&(n*n-1);
        uvec2 xy=b*(8>>uv)+uvec2(i&(n-1),i>>findMSB(n));
        uint w=p.w>>uv,pos=planeBase(pl)+xy.y*w+xy.x;
        uint pixels=src[SRC+pos/4],pred=dcPred[pl]*0x01010101u;
        ivec2 v=uv==0?2*mv:mv;
        bool planeTaps=useTaps && ((v.x|v.y)&7)!=0;
        if(isInter && !pair && !planeTaps){
            uint ch=(p.height-(p.limit>>8))>>uv;
            int ry=min(int(xy.y)+int(v.y>>3),int(ch)-1);
            uint addr=planeBase(pl)+uint(ry)*w+uint(int(xy.x)+int(v.x>>3));
            pred=bilinear(addr,w,uint(v.x&7),uint(v.y&7));
        }
        if(planeTaps && !pair){
            ivec2 x=verticalMC(pl,side,i,mv),y=verticalMC(pl,side,i+2,mv);
            pred=uint(x.x|(x.y<<8)|(y.x<<16)|(y.y<<24));
        }
        uint sumSq=0,packedPred=0;
        [[unroll]] for(uint k=0;k<4;k++){
            int px=pair?clamp((prediction[j+k]+compoundPixel(pl,side,i+k,pos+k,w,mv)+16)>>5,0,255):
                   int((pred>>(8*k))&255);
            if(!isInter)px=pl==0?predictY(chosen,side,i+k):qualityPlus()?predictUV(uvChosen,pl,n,i+k):int(dcPred[pl]);
            if((multiTx==1 || (multiTx==2 && !isInter)) && !wideTx() && pl==0){
                int r=int((pixels>>(8*k))&255)-px;
                sumSq+=uint(r*r);
            }
            if(compoundEnable!=0)prediction[j+k]=px;
            else packedPred|=uint(px)<<(8*k);
            tx[j+k]=(int((pixels>>(8*k))&255)-px)*4;
        }
        if(compoundEnable==0)prediction[j>>2]=int(packedPred);
        if((multiTx==1 || (multiTx==2 && !isInter)) && !wideTx() && pl==0)
            atomicAdd(energy[uint((i&(side-1))>=side/2)+2*uint(i>=area/2)],sumSq);
    }
    barrier();
    // The 32-point forward column uses shift 4, inverse row shift 2.
    uint plane=lane<side?0:lane<side+side/2?1:2;
    uint n=side>>uint(plane!=0),line=lane&(n-1);
    uint off=plane==0?0:area+(plane-1)*(area/4);
    bool valid=lane<2*side;
    if((multiTx==1 || (multiTx==2 && !isInter)) && !wideTx()){
        if(lane==0)txKind=chooseTxType(uvec4(energy[0],energy[1],energy[2],energy[3]),side,isInter,isInter?0:chosen,idx);
        barrier();
    }
    // A zero luma EOB implies DCT_DCT for inter chroma. Delay its only
    // forward transform until the final (post-trim) luma EOB is known.
    bool serial=multiTx!=0 && isInter && txKind!=0;
    for(uint pass=0;pass<=(serial?1u:0u);pass++){
    uint kind=plane==0?txKind:isInter?(ends[0]!=0?txKind:0):(qualityPlus()?uvTxKind(uvChosen):0u);
    bool activeLine=valid && (!serial || uint(plane!=0)==pass);
    if(activeLine)forwardColumn(off,line,n,kind);
    barrier();
    if(activeLine)forwardRow(off,line,n,kind);
    barrier();
    bool trim=qualityMode() && (side==16 || (phase9() && side==32));
    uint q=aq()?uint(int(qp())+4*qOffset(idx/64)):qp();
    int dc=int(src[Dc_Qlookup+q]),ac=int(src[Ac_Qlookup+q]);
    if(phase10()){
        quantize10(idx,side,lane,isInter);
    }
    else{
    for(uint j=lane+(pass==1?area:0);j<(serial && pass==0?area:area*3/2);j+=gl_WorkGroupSize.x){
        uint pl=j<area?0:1+uint(j>=area+area/4),dim=pl==0?side:side/2;
        uint pos=j&(dim*dim-1),rank=src[(dim==32?Inv_Scan_32x32:dim==16?Inv_Scan_16x16:dim==8?Inv_Scan_8x8:Inv_Scan_4x4)+pos];
        int value=tx[j]*(dim==32?2:1),step=pos==0?dc:ac;
        // A late isolated coefficient also costs all preceding zero symbols.
        int zone=int(pos==0?min(deadzone(),48u):deadzone())+(pl==0?0:16);
        if(pl==0 && p.kbps!=0){
            if(qualityPlus()){
                zone+=rank>=96?40:rank>=48?24:rank>=24?10:rank>=12?2:rank<6?-18:-10;
                if(!isInter && rank>=24)zone-=int(255-qp())/16;
            }else{
                zone+=rank>=96?96:rank>=48?64:rank>=24?36:rank>=12?18:rank<6?-14:-8;
                if(balanced())zone-=rank>=24?16:rank>=12?8:3;
                // Retain more mid-band detail for the large-transform path.
                if(coded32() && balanced()){
                    if(dim==16 && rank>=12)zone-=12;
                    if(dim==32 && rank>=24)zone-=20;
                }
                if(!isInter && rank>=24)zone-=int(255-qp())/12;
            }
        }
        if(perceptual() && pl==0 && rank>=12)zone+=qOffset(idx/64)*(rank>=32?5:2);
        if(trim && pl!=0 && pos!=0)zone+=balanced()?10:100;
        uint limit=(p.limit&255)*dim*dim/64;
        if(p.kbps!=0 && dim==16)limit=min(limit,inter()?(qualityPlus()?224u:128u):256u-qp()*3/4);
        // TX_32X32 uses the full 32-stride scan and a dequant shift
        // of one. Keep EOB below 1024 for the packed ten-bit field.
        if(dim==32)limit=min(limit,p.kbps!=0?(isInter?384u:640u):1023u);
        int level=abs(value)*64<zone*step || rank>=limit?0:sign(value)*((abs(value)+step/2)/step);
        if(level!=0){
            if(trim && pl==0){
                // Rank is unique. The smaller of each arriving entry and
                // its atomic predecessor contributes to the runner-up.
                bool weak=rank>=20 && abs(level)==1 && abs(value)*64<(zone+15)*step;
                uint e=((rank+1)<<11)|(uint(weak)<<10)|pos;
                uint old=atomicMax(lastY,e);
                atomicMax(prevY,min(old,e)>>11);
            }else atomicMax(ends[pl],rank+1);
        }
        a[COEFF+idx*96+j]=uint(level);
        tx[j]=clamp(sign(level)*((abs(level)*step)>>int(dim==32)),-32768,32767);
    }
    barrier();
    if(trim && pass==0){
        if(lane==0){
            uint end=lastY>>11;
            if((lastY&1024)!=0 && end>=prevY+6){
                uint j=lastY&1023;
                a[COEFF+idx*96+j]=0;
                tx[j]=0;
                end=prevY;
            }
            ends[0]=end;
        }
        barrier();
    }
    }
    }
    uint kind=plane==0?txKind:isInter?(ends[0]!=0?txKind:0):(qualityPlus()?uvTxKind(uvChosen):0u);
    if(multiTx!=0 && lane==0)a[TX_TYPE+idx]=ends[0]==0?0:txKind;
    bool residual=(ends[0]|ends[1]|ends[2])!=0;
    if(valid && residual)inverseRow(off,line,n,kind);
    barrier();
    if(valid && residual)inverseColumn(off,line,n,kind);
    if(lane==0)a[EOB+idx]=ends[0]|(ends[1]<<10)|(ends[2]<<20);
    barrier();
    for(uint j=4*lane;j<area*3/2;j+=4*gl_WorkGroupSize.x){
        uint pl=j<area?0:1+uint(j>=area+area/4),uv=uint(pl!=0);
        uint dim=side>>uv,i=j&(dim*dim-1);
        uvec2 xy=b*(8>>uv)+uvec2(i&(dim-1),i>>findMSB(dim));
        uint pos=(planeBase(pl)+xy.y*(p.w>>uv)+xy.x)/4;
        uint word=uint(tx[j])|(uint(tx[j+1])<<8)|(uint(tx[j+2])<<16)|(uint(tx[j+3])<<24);
        if(!residual)word=predictedWord(j);
        // Teacher measures actual reconstructed YUV SSE and an explicit
        // length estimate for each quantized coefficient and leaf header.
        if(teacher() && (stageID==17 || stageID==18 || (stageID==13 && p.stage==1))){
            uint jobID=b.y/2*(p.w/16)+b.x/2;
            uint r=recordAt(jobID)+(stageID==13?31:stageID==17?32:33);
            uint sse=0,rate=0,pixels=src[SRC+pos];
            for(uint k=0;k<4;k++){
                int d=int((word>>(8*k))&255)-int((pixels>>(8*k))&255);
                sse+=uint(d*d);
                int level=abs(int(a[COEFF+idx*96+j+k]));
                if(level!=0)rate+=uint(3+2*findMSB(level));
            }
            if(j==0)rate+=uint(5+findMSB(1+abs(mv.x))+findMSB(1+abs(mv.y)))+
                (ends[0]+ends[1]+ends[2]+3)/4;
            atomicAdd(h[r],sse);atomicAdd(h[r+5],rate);
        }
        if(tilePass())shared_a[current()+pos]=word;
        else a[current()+pos]=word;
        if(p.trace!=0 && !filters())h[RECON+pos]=word;
    }
}
#endif
// Phase 11: one group codes all intra blocks of a tile in dependency order, so
// the whole pass is one dispatch instead of one per tile-local diagonal.
// Slots follow 32x32 units in raster order, then their quadrants. A quadrant in
// a short last row holds two 8x8 blocks.
shared uint slots[stageID==22?32:1];
void tileIntra(uint id,uint lane){
    uvec2 tile=uvec2(id%tileCols(),id/tileCols()),from=tileOrigin(tile),size=tileOrigin(tile+1)-from;
    uint units=size.x/4,count=8*units*((min(size.y,p.height/8-from.y)+3)/4);
    if(lane<32)slots[lane]=0;
    barrier();
    for(uint s=lane;s<count;s+=gl_WorkGroupSize.x){
        uvec2 b=from+4*uvec2(s/8%units,s/8/units)+2*uvec2((s>>1)&1,(s>>2)&1);
        if(b.y>=p.height/8)continue;
        b.x+=s&1;
        if((s&1)!=0 && span(b)==2)continue;
        uint idx=cell(b);
        if(a[INTRA+idx]!=0)atomicOr(slots[s/32],1u<<(s&31));
    }
    barrier();
    for(uint w=0;w<(count+31)/32;w++)for(uint todo=slots[w];todo!=0;todo&=todo-1){
        uint s=32*w+findLSB(todo);
        uvec2 b=from+4*uvec2(s/8%units,s/8/units)+uvec2(2*((s>>1)&1)+(s&1),2*((s>>2)&1));
        transformBlock(b,span(b)*8,0,lane);
        memoryBarrierBuffer();
        barrier();
    }
}
