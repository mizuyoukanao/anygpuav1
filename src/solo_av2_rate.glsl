// Frame setup and rate control. The controller keeps one size model per frame
// layer in the log domain: log2(bytes) = model + activity - slope * q.
// A large uncompensated SAD relative to local contrast means that the
// next picture cannot easily reuse fine detail from this one.
bool unstablePrediction(){
    return RDOQ && isInter() && a[CTRL+C_SAD]>a[CTRL+C_FLAT]/4u;
}
void setQuantizer(uint q){
    int dq=dqLookup(int(q));
    a[CTRL+C_QP]=q;a[CTRL+C_DQ]=uint(dq);
    // Deblocking thresholds.
    a[CTRL+C_QTHR]=uint(dq+4)>>9;
    a[CTRL+C_SIDE]=uint(max(int(src[TABLE_SIDE+q])+16,0)>>5);
    // CDEF strengths grow with the quantizer step: primary << 2 | secondary.
    uint s=uint(dq)>>6;
    a[CTRL+C_CDEF_Y]=unstablePrediction()?min(s/8u,15u)*4u+min(s/24u,3u):min(s/5u,15u)*4u+min(s/15u,3u);
    a[CTRL+C_CDEF_UV]=min(s/24u,15u)*4u+min(s/80u,3u);
    a[CTRL+C_CDEF_DAMP]=min(3u+q/80u,6u);
}
// Layers: 0 key frame, then P frames at multiples of 16, 4 and 2, odd ones.
const uint LAYERS=5u,KEY_MODEL=665u;
const int LAYER_Q[LAYERS]=int[](-27,-12,-6,0,6);
uint layerOf(uint pos){return pos==0u?0u:(pos&15u)==0u?1u:(pos&3u)==0u?2u:(pos&1u)==0u?3u:4u;}
int layerQuantizer(int base,uint layer){
    int delta=LAYER_Q[layer];
    if(unstablePrediction())delta=delta*2/3;
    return clamp(base+delta,1,255);
}

// Base 2 logarithm with six fractional bits (piecewise linear), and its inverse.
int logOf(uint v){
    uint e=log2u(max(v,1u));
    return int(e*64u+(e>=6u?(v>>(e-6u))&63u:(v<<(6u-e))&63u));
}
uint expOf(int v){
    v=clamp(v,0,22*64);                            // at most 4 MiB a frame
    uint e=uint(v)>>6,f=64u+(uint(v)&63u);
    return e>=6u?f<<(e-6u):f>>(6u-e);
}
// Key frames shrink by half about every 28 quantizer steps, P frames every 20.
int slopeOf(uint layer,int q){return layer==0u?q*16/7:q*16/5;}
// Modes and vectors cost about this much at any quantizer, so the models
// describe only the bytes above it.
const uint OVERHEAD=CW*CH/12u;
uint predictBytes(uint layer,int base,int activity){
    return OVERHEAD+expOf(int(a[CTRL+C_MODEL+layer])+activity-slopeOf(layer,layerQuantizer(base,layer)));
}
uint frameBudget(){return clamp(p.kbps*125u/max(p.fps,1u),1u,1u<<22);}
int activityOf(uint sad){return logOf(sad/64u+UNITS)*3/4;}

// Finds the base quantizer that spends what is left of the GOP on this frame
// and on typical successors, then bounds the size of this one frame.
void chooseQuantizer(int activity){
    uint layer=layerOf(keyDistance()),budget=frameBudget(),n=clamp(p.gop-p.pos,p.gop>1u?16u:1u,240u);
    int usual=int(a[CTRL+C_ACTIVITY]),debt=int(a[CTRL+C_DEBT]);
    int total=max(int(n*budget)-debt,int(n*budget/8u*5u));
    uint rest=n-1u;
    // Static content would take any quantizer. Spending little there leaves
    // room for the next movement, so the quantizer falls slowly and stops at
    // a level that depends on the bits available per pixel. It rises in steps
    // as well: one odd frame must not starve the following ones.
    int density=logOf(budget)-logOf(CW*CH)+61;     // 0 at about 8 Mbps in 1080p60
    int last=int(a[CTRL+C_BASE]),lo=max(clamp(88-density*5/16,8,140),last-(last>150?8:3));
    // Sudden texture increases invalidate the old slope and P models.
    // Budget the new key and its first predictions before observing their sizes.
    if(layer==0u && p.inter!=0u){
        int jump=activity-int(a[CTRL+C_KEY_TEXTURE]);
        if(jump>48){
            lo=max(lo,clamp(172-density*5/16,80,225));
            a[CTRL+C_SEEN]=0u;
        }
    }
    // Avoid spending the reserve on successive refinements of an unchanged key.
    if(layer!=0u && a[CTRL+C_SAD]<UNITS*4u)
        lo=max(lo,int(a[CTRL+C_KEY_Q])-4);
    int hi=last==0?255:clamp(last+16,lo,255);
    while(lo<hi){
        int q=(lo+hi)>>1;
        uint sum=predictBytes(layer,q,activity)+(rest*predictBytes(1u,q,usual)+rest*3u*predictBytes(2u,q,usual)+
            rest*4u*predictBytes(3u,q,usual)+rest*8u*predictBytes(4u,q,usual))/16u;
        if(sum>uint(total))lo=q+1;else hi=q;
    }
    a[CTRL+C_BASE]=uint(lo);
    while(lo<255 && p.gop>1u && predictBytes(layer,lo,activity)>8u*budget)lo++;
    setQuantizer(uint(layerQuantizer(lo,layer)));
}
int textureActivity(){return logOf(a[CTRL+C_TEXTURE]/16u+UNITS)*3/4;}
void beginFrame(){
    if(gl_GlobalInvocationID.x!=0u)return;
    a[CTRL+C_SAD]=0u;a[CTRL+C_FLAT]=0u;a[CTRL+C_TEXTURE]=0u;
    a[CTRL+C_INTER]=p.inter;
    if(USE_CCSO){a[C_CCSO_MASK]=0u;a[C_LUT]=0u;a[C_LUT+1u]=0u;}
    if(p.inter==0u)a[CTRL+C_KEY_AT]=p.frame;
    if(p.kbps!=0u && p.frame==0u){
        // Typical content, replaced by measurements as soon as they exist.
        a[CTRL+C_MODEL]=KEY_MODEL;
        for(uint k=1u;k<LAYERS;k++)a[CTRL+C_MODEL+k]=620u;
        a[CTRL+C_ACTIVITY]=uint(activityOf(UNITS*256u));
        a[CTRL+C_SEEN]=0u;a[CTRL+C_DEBT]=0u;a[CTRL+C_BASE]=0u;
    }
}
// Chooses the quantizer, in P frames after the coarse motion search. A scene
// cut, where that search suddenly fails, turns the frame into a key frame.
void planFrame(){
    if(gl_GlobalInvocationID.x!=0u)return;
    uint sad=a[CTRL+C_SAD],usual=a[CTRL+C_SAD_AVG];
    if((TOOLS&4u)!=0u && isInter() && keyDistance()>=8u && sad>a[CTRL+C_FLAT]/2u && sad/4u>usual+UNITS*16u){
        a[CTRL+C_INTER]=0u;
        a[CTRL+C_KEY_AT]=p.frame;
        // The last key frame says nothing about the new scene.
        a[CTRL+C_MODEL]=max(a[CTRL+C_MODEL],KEY_MODEL);
    }
    if(p.kbps==0u)setQuantizer(uint(layerQuantizer(int(p.q),layerOf(keyDistance()))));
    else chooseQuantizer(isInter()?activityOf(sad):textureActivity());
}
void finishFrame(){
    if(gl_GlobalInvocationID.x!=0u)return;
    uint bytes=a[CTRL+C_LAST_BYTES],sad=a[CTRL+C_SAD];
    int q=int(a[CTRL+C_QP]);
    host[H_BYTES]=bytes;
    host[H_QP]=uint(q);
    host[H_KEY]=isInter()?0u:1u;
    if(isInter())a[CTRL+C_SAD_AVG]=keyDistance()==1u?sad:(a[CTRL+C_SAD_AVG]*3u+sad)>>2;
    if(p.kbps==0u)return;
    if(!isInter()){
        a[CTRL+C_KEY_TEXTURE]=uint(textureActivity());
        a[CTRL+C_KEY_Q]=uint(q);
    }
    int budget=int(frameBudget());
    a[CTRL+C_DEBT]=uint(clamp(int(a[CTRL+C_DEBT])+int(bytes)-budget,-30*budget,240*budget));
    uint layer=layerOf(keyDistance()),seen=a[CTRL+C_SEEN];
    int activity=layer==0u?textureActivity():activityOf(sad),found=logOf(bytes>OVERHEAD*8u/7u?bytes-OVERHEAD:bytes/8u)+slopeOf(layer,q)-activity;
    int off=found-int(a[CTRL+C_MODEL+layer]);
    bool first=(seen&(1u<<layer))==0u,surprise=!first && layer!=0u && abs(off)>80;
    if(layer!=0u){
        // The first P frame describes every P layer until each has its own.
        // Later a surprise means new content, which the other layers share.
        bool fresh=(seen&~1u)==0u;
        if(fresh || surprise)for(uint k=1u;k<LAYERS;k++)if(k!=layer)
            a[CTRL+C_MODEL+k]=uint(int(a[CTRL+C_MODEL+k])+(fresh?off:off/2));
        a[CTRL+C_ACTIVITY]=uint(fresh || surprise?activity:(int(a[CTRL+C_ACTIVITY])*7+activity+4)>>3);
    }
    a[CTRL+C_MODEL+layer]=uint(int(a[CTRL+C_MODEL+layer])+(first || surprise?off:off/2));
    a[CTRL+C_SEEN]=seen|(1u<<layer);
}
