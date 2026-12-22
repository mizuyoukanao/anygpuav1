// AV1 EIGHTTAP_REGULAR, even phases of the 16-phase filters. Outer
// zeros omitted. Four-wide chroma uses the short filter before merging.
const int tap[96]=int[](
 0,0,128,0,0,0,   2,-10,122,18,-4,0, 2,-14,110,38,-10,2, 2,-16,94,58,-12,2,
 2,-14,76,76,-14,2, 2,-12,58,94,-16,2, 2,-10,38,110,-14,2, 0,-4,18,122,-10,2,
 0,0,128,0,0,0,   0,-8,122,18,-4,0, 0,-12,110,38,-8,0, 0,-14,94,58,-10,0,
 0,-12,76,76,-12,0, 0,-10,58,94,-14,0, 0,-8,38,110,-12,0, 0,-4,18,122,-8,0);
bool regular(){return inter() && tapFilter!=0;}
void horizontal(uint job,uint bx,uint by,ivec2 vec){
    bool uv=job>=104;
    uint s=uv?4:8,j=uv?(job-104)%36:job,g=uv?(job-104)/36:0;
    uint width=uv?p.w/2:p.w,height=uv?p.height/2:p.height;
    uint origin=uv?p.w*p.height+(g%2)*(p.w*p.height/4):0;
    int x=int(bx*s+j%s)+(vec.x>>3);
    int y=int(by*s+j/s)+(vec.y>>3)-2;
    uint row=origin+uint(clamp(y,0,int(height)-1))*width;
    int sum=0;
    for(int k=0;k<6;k++){
        int t=tap[(vec.x&7)*6+k+(uv && g<2?48:0)];
        sum+=t*int(sampleY(row+uint(clamp(x+k-2,0,int(width)-1))));
    }
    m[job]=(sum+4)>>3;
}
uint vertical(uint start,uint stride,int phase){
    int sum=0;
    for(uint k=0;k<6;k++)sum+=tap[phase*6+k]*m[start+k*stride];
    return uint(clamp((sum+1024)>>11,0,255));
}
void prediction(uint idx,uint block,uint lane,uint x,uint y,ivec2 mv,out uint pred){
    for(uint j=lane;j<248;j+=64)horizontal(j,x,y,j<104?mv*2:mv);
    barrier();
    uint yhat=vertical(lane,8,(mv.y*2)&7),g=lane/16;
    uint uvhat=vertical(104+g*36+lane%16,4,(mv.y&7)+(g<2?8:0));
    barrier();
    m[lane]=int(yhat);
    m[lane+64]=int(uvhat);
    barrier();
    pred=0;
    if(lane<16){
        for(uint j=0;j<4;j++)pred|=uint(m[lane*4+j])<<(j*8);
        uint word=0;
        for(uint j=0;j<4;j++)word|=uint(m[64+lane*4+j])<<(8*j);
        a[idx*STRIDE+41024+16*block+lane]=word;
    }
    barrier();
}
// Merged skip blocks have width>=16, so their chroma reference uses
// the full filter. Commit only after the final size has been selected.
void wideChroma(uint idx,uint block){
    uint off=idx*STRIDE+41024+16*block+8;
    uint x=idx%(p.w/64)*32+(block%8)*4,y=idx/(p.w/64)*32+(block/8)*4;
    for(uint j=0;j<8;j++){
        uint pos=p.w*p.height+(j/4)*(p.w*p.height/4)+(y+j%4)*(p.w/2)+x;
        savePixels(pos/4,a[off+j]);
    }
}
