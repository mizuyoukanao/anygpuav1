// Quantizer, lambda and bit estimates. Integer only: every decision must be
// identical on all devices.
int dqLookup(int q){
    if(q<=0)return 64;
    q--;
    return DQ[q%24]<<(q/24);
}
uint mulShift8(uint x,uint y){
    uint hi,lo;umulExtended(x,y,hi,lo);
    return hi>=256u?0xffffffffu:(hi<<24)|(lo>>8);
}
// Squared-error lambda per bit, scaled by 256. The step is dq/64.
uint lambdaSSE(int dq,uint scale){uint s=uint(dq)>>2;return max(1u,(s*s)/scale);}
// The matching weight for sums of absolute differences, scaled by 256.
uint lambdaSAD(int dq){return uint(dq)*5u/4u;}

// One transform line: load, transform and store with constant indices only.
// LOAD and STORE see the position k; STORE reads dctLine[k].
#define LINE(N,LOAD,DCT,STORE) {[[unroll]] for(uint k=0u;k<N;k++)dctLine[k]=LOAD;DCT();[[unroll]] for(uint k=0u;k<N;k++){STORE}}
#define FORWARD16(LG,LOAD,STORE) if(LG==2u)LINE(4u,LOAD,dctForward4,STORE) else if(LG==3u)LINE(8u,LOAD,dctForward8,STORE) \
    else if(LG==4u)LINE(16u,LOAD,dctForward16,STORE)
#define INVERSE16(LG,LOAD,STORE) if(LG==2u)LINE(4u,LOAD,dctInverse4,STORE) else if(LG==3u)LINE(8u,LOAD,dctInverse8,STORE) \
    else if(LG==4u)LINE(16u,LOAD,dctInverse16,STORE)
#define FORWARD(LG,LOAD,STORE) FORWARD16(LG,LOAD,STORE) else if(!FAST)LINE(32u,LOAD,dctForward32,STORE)
#define INVERSE(LG,LOAD,STORE) INVERSE16(LG,LOAD,STORE) else if(!FAST)LINE(32u,LOAD,dctInverse32,STORE)
int scanIndex(int x,int y,int n){
    int d=x+y;
    return d<n?d*(d+1)/2+x:n*n-(2*n-1-d)*(2*n-d)/2+x-(d-n+1);
}
// Quantizes one coefficient of the unscaled forward transform. "zone" is the
// rounding offset in 1/64 of a step.
int quantize(int f,int dq,int zone){
    int v=(abs(f)>>7)+((dq*zone)>>6);
    int l=v<dq?0:v/dq;
    return f<0?-l:l;
}
int dequantize(int level,int dq,uint lg){
    int v=min(((abs(level)*dq)+4)>>(lg==5u?4:3),level<0?32768:32767);
    return level<0?-v:v;
}
// Identity still has two normative scale/round steps and a signed row clip.
int inverseIdentity(int level,int dq,uint lg){
    ivec2 s=DCT_SHIFT[lg-2u];
    int scale=IDTX_SCALE[lg-2u],v=dequantize(level,dq,lg);
    v=clamp((v*scale+(1<<(s.x-1)))>>s.x,-32768,32767);
    return (v*scale+(1<<(s.y-1)))>>s.y;
}
// Rounding offset: smaller towards high frequencies.
int roundingZone(int x,int y,bool intra){
    int d=min(x+y,12);
    return intra?28-d:22-d;
}
// Approximate cost of one coefficient inside the coded range, in 1/8 bit.
uint levelBits(int level){
    uint l=uint(abs(level));
    if(l==0u)return 5u;
    if(l==1u)return 21u;
    if(l==2u)return 32u;
    return 34u+16u*log2u(l)-(l<8u?8u:0u);
}
