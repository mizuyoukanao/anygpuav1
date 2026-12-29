// Native-depth samples occupy one uint per pixel. Motion search also uses
// an 8-bit luma pyramid so SAD costs and the trained thresholds stay in scale.
const uint SURFACE=1920*1088*3,NATIVE=232u<<18;
uint nativeCurrent(){return NATIVE+SURFACE*(1u-surfaceParity());}
uint nativePrevious(){return NATIVE+SURFACE*surfaceParity();}
const uint nativeGolden=NATIVE+2*SURFACE,nativeScratch=NATIVE+3*SURFACE;
uint sx(uint pl){return pl==0?0:SSX;}
uint sy(uint pl){return pl==0?0:SSY;}
uint planeBase(uint pl){return pl==0?0:p.w*p.height+(pl-1)*((p.w*p.height)>>(SSX+SSY));}
uint planeOffset(uint side,uint pl){return pl==0?0:side*side+(pl-1)*((side*side)>>(SSX+SSY));}
uint coeffBase(uint idx,uint pl,uint side){return COEFF+192*idx+planeOffset(side,pl);}
int nativeSource(uint pos){
    if(DEPTH_SHIFT==0)return int((src[SRC+pos/4]>>(8*(pos&3)))&255);
    return int((src[SRC+pos/2]>>(16*(pos&1)))&1023);
}
uint meWord(uint i){
    if(DEPTH_SHIFT==0)return src[SRC+i];
    uint lo=(src[SRC+2*i]>>2)&0xff00ff,hi=(src[SRC+2*i+1]>>2)&0xff00ff;
    return (lo&255)|((lo>>8)&65280)|(hi<<16)|((hi&0xff0000)<<8);
}
bool rectangular(uint pl){return pl!=0 && SSX!=SSY;}
uint scanOffset(uint n,bool rect){
    if(rect)return n==4?Scan_4x8:n==8?Scan_8x16:Scan_16x32;
    return n==32?Scan_32x32:n==16?Scan_16x16:n==8?Scan_8x8:Scan_4x4;
}
uint scanRank(uint n,bool rect,uint pos){
    uint at=rect?(n==4?Inv_Scan_4x8:n==8?Inv_Scan_8x16:Inv_Scan_16x32):
        n==32?Inv_Scan_32x32:n==16?Inv_Scan_16x16:n==8?Inv_Scan_8x8:Inv_Scan_4x4;
    return src[at+pos];
}
