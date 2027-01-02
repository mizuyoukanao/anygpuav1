// Chroma CCSO, 8 luma bands, scale index 0, one flag per 64x64.
// In 4:2:0 the classifier uses the top-left deblocked sample of each
// 2x2 footprint, before CDEF. Apply the offset after CDEF, including skips.
uint ccsoBand(uvec2 uv){
    uint f=USE_DEBLOCK && !USE_CDEF?curFrame():F_REC;
    return uint(pixel(f,0u,uv.x*2u,uv.y*2u))>>5;
}
int ccsoDelta(uint lut,uint k){return CCSO_OFFSET[(lut>>(4u*k))&7u];}
#ifndef AV2_DECODER
const uint CCSO_STATS=CCSO_MAP+SBS;
shared int ccSum[STAGE==S_CC_STATS?16u:1u];
shared uint ccCount[STAGE==S_CC_STATS?16u:1u];
void ccsoStats(){
    uint lane=gl_LocalInvocationID.x,sb=gl_WorkGroupID.y*SBW+gl_WorkGroupID.x;
    if(lane<16u){ccSum[lane]=0;ccCount[lane]=0u;}
    barrier();
    for(uint k=lane;k<1024u;k+=GX){
        uvec2 pos=gl_WorkGroupID.xy*32u+uvec2(k&31u,k>>5);
        if(pos.x>=W/2u || pos.y>=H/2u)continue;
        uint band=ccsoBand(pos);
        for(uint uv=0u;uv<2u;uv++){
            int e=pixel(F_SRC,uv+1u,pos.x,pos.y)-pixel(curFrame(),uv+1u,pos.x,pos.y);
            atomicAdd(ccSum[uv*8u+band],e);
            atomicAdd(ccCount[uv*8u+band],1u);
        }
    }
    barrier();
    if(lane<16u){
        uint o=CCSO_STATS+sb*32u+lane;
        a[o]=uint(ccSum[lane]);a[o+16u]=ccCount[lane];
    }
}
// Pool the positive SSE savings over units, since each unit can decline
// the offset. Limit training to +/-1 and +/-3 for robustness. Even at
// 8192x8192 the reduction stays in range after scaling each gain by 16.
shared ivec4 ccGain[STAGE==S_CC_FIT?64u:1u];
void ccsoFit(){
    uint lane=gl_LocalInvocationID.x,bin=gl_WorkGroupID.x;
    ivec4 gains=ivec4(0);
    const ivec4 offsets=ivec4(1,-1,3,-3);
    for(uint j=lane;j<SBS;j+=GX){
        uint o=CCSO_STATS+j*32u+bin;
        int sum=int(a[o]),n=int(a[o+16u]);
        gains+=max(offsets*(2*sum-n*offsets),ivec4(0))>>4;
    }
    ccGain[lane]=gains;
    barrier();
    for(uint step_=32u;step_>0u;step_>>=1){
        if(lane<step_)ccGain[lane]+=ccGain[lane+step_];
        barrier();
    }
    if(lane==0u){
        uint best=0u,idx=0u;
        uint lambda=max(1u,lambdaSSE(int(a[C_DQ]),16u)>>8);
        for(uint k=0u;k<4u;k++){
            uint g=uint(ccGain[0][k]);
            if(g>best && g>mulShift8(lambda,16u*(k+2u))){best=g;idx=k+1u;}
        }
        atomicOr(a[C_LUT+bin/8u],idx<<((bin&7u)*4u));
        if(best>mulShift8(lambda,16u*(24u+SBS/4u)))atomicOr(a[C_CCSO_MASK],1u<<(bin/8u));
    }
}
#endif
shared uint ccFlags;
void ccsoApply(){
    uint mask=a[C_CCSO_MASK];
    if(mask==0u)return;
    uint lane=gl_LocalInvocationID.x,sb=gl_WorkGroupID.y*SBW+gl_WorkGroupID.x;
#ifdef AV2_DECODER
    uint flags=a[CCSO_MAP+sb];
#else
    if(lane==0u){
        uint flags=0u;
        for(uint uv=0u;uv<2u;uv++)if((mask&(1u<<uv))!=0u){
            int gain=0;
            uint lut=a[C_LUT+uv];
            for(uint k=0u;k<8u;k++){
                uint o=CCSO_STATS+sb*32u+8u*uv+k;
                int d=ccsoDelta(lut,k);
                gain+=d*(2*int(a[o])-d*int(a[o+16u]));
            }
            if(gain>int(lambdaSSE(int(a[C_DQ]),16u)>>8))flags|=1u<<uv;
        }
        ccFlags=flags;a[CCSO_MAP+sb]=flags;
    }
    barrier();
    uint flags=ccFlags;
#endif
    for(uint uv=0u;uv<2u;uv++)if((flags&(1u<<uv))!=0u){
        uint lut=a[C_LUT+uv];
        for(uint t=lane;t<256u;t+=GX){
            uvec2 pos=gl_WorkGroupID.xy*32u+uvec2(4u*(t&7u),t>>3);
            if(pos.x>=CW*4u || pos.y>=CH*4u)continue;
            uint o=pixelWord(curFrame(),uv+1u,pos.x,pos.y);
            ivec4 v=ivec4(bytes4(a[o]));
            for(uint i=0u;i<4u;i++)v[i]+=ccsoDelta(lut,ccsoBand(pos+uvec2(i,0u)));
            a[o]=pack4(uvec4(clamp(v,0,255)));
        }
    }
}
