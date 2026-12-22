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
uint uvPredict(uint uv,ivec2 mv){
    uint stride=p.w/2;
    uint addr=uv+uint((mv.y>>3)*int(stride)+(mv.x>>3));
    return bilinear(addr,stride,uint(mv.x&7),uint(mv.y&7));
}
uint sampleY(uint pos){
    return (a[previous()+pos/4]>>((pos%4)*8))&255;
}
void fractional(uint tileID,uint lane){
    ivec2 v=motion(tileID);
    int dx=v.x*4+int(lane%7)-3,dy=v.y*4+int(lane/7)-3;
    int x=int(tileID%(p.w/64))*64,y=int(tileID/(p.w/64))*64;
    int rows=min(64,int(p.height)-y);
    uint score=1000000;
    if(lane<49 && 4*x+dx>=0 && 4*(x+64)+dx<=4*int(p.w) && 4*y+dy>=0 && 4*(y+rows)+dy<=4*int(p.height)){
        uint u=uint(dx&3),t=uint(dy&3);
        score=lane==24?0:20;
        for(int j=3;j<rows;j+=8)for(int i=3;i<64;i+=8){
            int pos=(y+j)*int(p.w)+x+i;
            uint ref=uint(pos+(dy>>2)*int(p.w)+(dx>>2));
            uint top=(4-u)*sampleY(ref)+u*sampleY(ref+1);
            uint bottom=(4-u)*sampleY(ref+p.w)+u*sampleY(ref+p.w+1);
            int pred=int(((4-t)*top+t*bottom+8)>>4);
            score+=uint(abs(int(src[SRC+pos/4]>>24)-pred));
        }
    }
    costs[lane]=(score<<6)|lane;
    barrier();
    for(uint s=32;s>0;s>>=1){
        if(lane<s)costs[lane]=min(costs[lane],costs[lane+s]);
        barrier();
    }
    if(lane==0){
        int k=int(costs[0]&63);
        if(k!=24)atomicAdd(a[CTRL+14],1);
        a[tileID*STRIDE+2]=packMV(4*v.x+k%7-3,4*v.y+k/7-3);
    }
}
