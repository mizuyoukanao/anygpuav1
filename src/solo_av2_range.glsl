// AV2 MSAC. One workgroup per tile, with a separate compaction pass
// so the serial state machines never wait for a superblock prefix scan.
const uint RN=STAGE==S_RANGE?1u:0u,CP=STAGE==S_COMPACT?1u:0u;
const uint FEED=128u,DIGITS=FEED*26u/16u+8u,BANKS=4u;
shared uint cdf[RN*CDF_WORDS+4u];                 // two 16-bit slots per word
shared uint feed[RN*BANKS*FEED+1u],steps_[RN*2u*FEED+1u];
shared uint owned[RN*2u*32u*FEED/32u+1u];        // ping-pong bitmaps
shared uint digit[RN*3u*DIGITS+1u],ends_[4],sizes_[4];
shared uint cellStart[CP*64u+1u],cellPart[CP*128u+1u];
// Minimum probabilities, (value + 1) / 8 in one nibble per symbol, by N.
const uint MIN_PROB[8]=uint[](0u,0x8u,0xb6u,0xc84u,0xda74u,0xeb863u,0xeca753u,0xeca8642u);

// Adapts the CDFs of one lane in token order. The current CDF stays in
// registers until a token of another context arrives. Each token becomes the
// scaled probabilities at both ends of its interval, 15 bits each; bit 30
// stands for the full range.
uvec4 kLo,kHi;
uint kAt=0u,kN=0u,kCount;
void storeContext(){
    if(kN==0u)return;
    uint w=kAt>>1;
    if(kN<4u)kLo[kN]=kCount;else kHi[kN-4u]=kCount;
    cdf[w]=kLo.x|(kLo.y<<16);
    if(kN>1u)cdf[w+1u]=kLo.z|(kLo.w<<16);
    if(kN>3u){cdf[w+2u]=kHi.x|(kHi.y<<16);cdf[w+3u]=kHi.z|(kHi.w<<16);}
}
uint adaptSymbol(uint token){
    uint at=token>>6,n=(token>>3)&7u,s=token&7u;
    if(at!=kAt || kN==0u){
        storeContext();
        kAt=at;kN=n;
        uint w=at>>1;
        uvec2 x=uvec2(cdf[w],n>1u?cdf[w+1u]:0u);
        kLo=uvec4(x.x&0xffffu,x.x>>16,x.y&0xffffu,x.y>>16);
        if(n>3u){x=uvec2(cdf[w+2u],cdf[w+3u]);kHi=uvec4(x.x&0xffffu,x.x>>16,x.y&0xffffu,x.y>>16);}
        kCount=n>3u?kHi[n-4u]:kLo[n];
    }
    uint count=kCount&63u,rate=((kCount>>(12u-(count>>4)*3u))&7u)+(n>2u?3u:2u);
    uint u=s==0u?0u:s<=4u?kLo[s-1u]:kHi[s-5u],v=s==n?0u:s<4u?kLo[s]:kHi[s-4u];
    if(count<32u)kCount++;
    uvec4 below=uvec4(lessThan(uvec4(0u,1u,2u,3u),uvec4(s)));
    kLo=mix(kLo-(kLo>>rate),kLo+((32768u-kLo)>>rate),notEqual(below,uvec4(0u)));
    if(n>4u){
        below=uvec4(lessThan(uvec4(4u,5u,6u,7u),uvec4(s)));
        kHi=mix(kHi-(kHi>>rate),kHi+((32768u-kHi)>>rate),notEqual(below,uvec4(0u)));
    }
    if(n==1u)return s!=0u?(((u>>7)<<7)+64u)<<15:(1u<<30)|(((v>>7)<<7)+64u);
    uint m=MIN_PROB[n];
    u=s==0u?1u<<30:uint(max(int(u|127u)+1-int(((m>>(4u*s-4u))&15u)*8u),0))<<15;
    v=s==n?0u:uint(max(int(v|127u)+1-int(((m>>(4u*s))&15u)*8u),0));
    return u|v;
}
uint scaleRange(uint r,uint pr){return (((r>>8)*pr)>>10)<<3;}

// Loads the token counts of one superblock and their running sums.
uint loadSuperblock(uint sb){
    uint lane=gl_LocalInvocationID.x,sum=0u;
    if(lane<64u){
        uint at=COUNTS+(sb*64u+lane)*4u,c0=a[at],c1=c0+a[at+1u],c2=c1+a[at+2u];
        sum=c2+a[at+3u];
        cellPart[2u*lane]=c0|(c1<<16);cellPart[2u*lane+1u]=c2;
        cellStart[lane]=sum;
    }
    barrier();
    for(uint k=1u;k<64u;k<<=1){
        uint add=(lane&k)!=0u && lane<64u?cellStart[(lane&~(2u*k-1u))+k-1u]:0u;
        barrier();
        if(add!=0u)cellStart[lane]+=add;
        barrier();
    }
    return cellStart[63];
}
uint fetchToken(uint sb,uint index){
    uint c=0u;
    for(uint k=32u;k!=0u;k>>=1)if(cellStart[c+k-1u]<=index)c+=k;
    if(c!=0u)index-=cellStart[c-1u];
    uint id=sb*64u+c,ends=cellPart[2u*c],c2=cellPart[2u*c+1u];
    if(index<(ends&0xffffu))return a[T_MODES+id*MODE_CAP+index];
    if(index<(ends>>16))return a[T_Y+id*Y_CAP+index-(ends&0xffffu)];
    if(index<c2)return a[T_U+id*C_CAP+index-(ends>>16)];
    return a[T_V+id*C_CAP+index-c2];
}
void compactTokens(){
    uint sb=gl_WorkGroupID.y*SBW+gl_WorkGroupID.x,lane=gl_LocalInvocationID.x;
    uint n=loadSuperblock(sb);
    if(lane==0u)a[SB_COUNT+sb]=n;
    for(uint i=lane;i<n;i+=GX)a[TAPE+sb*SB_CAP+i]=fetchToken(sb,i);
}

// Each contribution to low spans at most four base-65536 digits.
uint digitBase;
void addDigits(uint at,uint lo,uint hi){
    uint h=digitBase+(at>>4)+1u,s=15u-(at&15u);
    uint d0=lo<<s,d1=(s==0u?0u:lo>>(32u-s))|(hi<<s);
    if((d0&0xffffu)!=0u)atomicAdd(digit[h],d0&0xffffu);
    if((d0>>16)!=0u)atomicAdd(digit[h-1u],d0>>16);
    if((d1&0xffffu)!=0u)atomicAdd(digit[h-2u],d1&0xffffu);
    if((d1>>16)!=0u)atomicAdd(digit[h-3u],d1>>16);
}
void addLow(uint t,uint r,uint at){
    if((t>>31)!=0u){
        uint hi,lo;umulExtended(t&0x3ffffffu,r,hi,lo);
        addDigits(at+((t>>26)&31u)+14u,lo,hi);
    }else if((t>>30)==0u)addDigits(at+14u,r-scaleRange(r,t>>15),0u);
}

// Only the output lane touches the unfinished digits or carries into the
// previous words. The fractional part after a batch occupies at most 46 bits.
uint word=0u,base;
uvec3 partial=uvec3(0u);
void emitBatch(uint offset,bool last){
    uint used=((offset+14u)>>4)+2u,whole=offset>>5;
    if(last)addDigits(offset+14u,16383u,0u);
    for(uint i=0u;i<3u;i++)digit[digitBase+1u+i]+=partial[i];
    uint carry=0u;
    for(uint i=used;i>0u;){
        i--;uint t=digit[digitBase+i]+carry;
        digit[digitBase+i]=t&65535u;carry=i==0u?t:t>>16;
    }
    for(uint i=word;carry!=0u && i>0u;){
        i--;uint t=a[base+i]+carry;carry=uint(t<carry);a[base+i]=t;
    }
    if(last){
        uint h=digitBase+(offset>>4)+1u,b=offset&15u;
        digit[h]=(digit[h]&~(65535u>>b))|(32768u>>b);
        digit[h+1u]=0u;
        whole++;
    }
    for(uint i=0u;i<whole;i++)a[base+word+i]=(digit[digitBase+1u+2u*i]<<16)|digit[digitBase+2u+2u*i];
    word+=whole;
    for(uint i=0u;i<3u;i++)partial[i]=2u*whole+1u+i<used?digit[digitBase+2u*whole+1u+i]:0u;
}
uint sbIndex(uint k,uint x0,uint y0,uint width){return (y0+k/width)*SBW+x0+k%width;}
void rangeCode(){
    uint lane=gl_LocalInvocationID.x,ti=gl_WorkGroupID.x;
    if(ti>=TILES)return;
    uint col=ti%TILE_COLS,row=ti/TILE_COLS;
    uint x0=tileColStart(col),x1=tileColStart(col+1u),y0=tileRowStart(row),y1=tileRowStart(row+1u);
    uint gen=p.frame&1u,mine=CDFS+(gen*TILES+ti)*CDF_WORDS;
    uint from=CDFS+((gen^1u)*TILES+a[CTRL+C_DONOR+(gen^1u)])*CDF_WORDS;
    int q=int(a[CTRL+C_QP]);
    bool carry=isInter();
    uint bank=TABLE_CDF+CDF_WORDS*((q>90?1u:0u)+(q>140?1u:0u)+(q>190?1u:0u));
    for(uint i=lane;i<CDF_WORDS;i+=GX){
        uint v=carry?a[from+i]:src[bank+i];
        // Bit 15 marks adaptation slots. Their count, in the low six bits,
        // decays when a table is carried into the next frame.
        if(carry){
            if((v&0x8000u)!=0u)v=(v&~63u)|(((v&63u)*3u)>>2);
            if((v>>31)!=0u)v=(v&~0x3f0000u)|(((((v>>16)&63u)*3u)>>2)<<16);
        }
        cdf[i]=v;
    }
    base=STREAM+(y0*SBW+(y1-y0)*x0)*64u*STREAM_CAP;
    uint width=x1-x0,sbs=(y1-y0)*width,k=0u,taken=0u,r=32768u,at=0u;
    uint sb=y0*SBW+x0,count=a[SB_COUNT+sb],bytes=0u;
    if(SCALAR){
        barrier();
        if(lane==0u){
            // Reference path: one invocation consumes the stream, adapting
            // every symbol in order and accumulating its low end immediately.
            digitBase=0u;
            for(uint i=0u;i<DIGITS;i++)digit[i]=0u;
            uint fill=0u;
            for(k=0u;k<sbs;k++){
                sb=sbIndex(k,x0,y0,width);count=a[SB_COUNT+sb];
                for(uint j=0u;j<count;j++){
                    uint t=a[TAPE+sb*SB_CAP+j];
                    if((t>>31)==0u)t=adaptSymbol(t);
                    addLow(t,r,at);
                    if((t>>31)!=0u)at+=(t>>26)&31u;
                    else{
                        uint x=((t>>30)!=0u?r:scaleRange(r,t>>15))-scaleRange(r,t&32767u);
                        uint d=15u-log2u(x);r=x<<d;at+=d;
                    }
                    if(++fill==FEED){
                        emitBatch(at,false);at&=31u;fill=0u;
                        for(uint i=0u;i<DIGITS;i++)digit[i]=0u;
                    }
                }
            }
            storeContext();emitBatch(at,true);
            bytes=(word-1u)*4u+((at&31u)>>3)+1u;
        }
    }else{
        // Five independent roles fetch, adapt, normalize, add, and carry.
        // Width 32 is a scheduling hint only. No lockstep execution is assumed.
        uint role=lane>>5,f=lane&31u;
        for(uint i=lane;i<2u*FEED;i+=GX)owned[i]=0u;
        for(uint i=lane;i<3u*DIGITS;i+=GX)digit[i]=0u;
        if(lane<4u)sizes_[lane]=0u;
        barrier();
        for(uint cycle=0u;;cycle++){
            uint b=cycle&3u,prev=(cycle-1u)&3u,mid=(cycle-2u)&3u,low=(cycle-3u)&3u;
            if(role==0u){
                uint fill=0u;
                while(k<sbs && fill<FEED){
                    uint take=min(count-taken,FEED-fill);
                    for(uint i=fill+((f-fill)&31u);i<fill+take;i+=32u){
                        uint t=a[TAPE+sb*SB_CAP+taken+i-fill];
                        feed[b*FEED+i]=t;
                        if((t>>31)==0u){
                            uint owner=(((t>>6)*0x9e3779b1u)>>16)&31u;
                            atomicOr(owned[(b&1u)*FEED+(i>>5)*32u+owner],1u<<(i&31u));
                        }
                    }
                    taken+=take;fill+=take;
                    if(taken==count && ++k<sbs){
                        taken=0u;sb=sbIndex(k,x0,y0,width);count=a[SB_COUNT+sb];
                    }
                }
                if(f==0u)sizes_[b]=fill;
            }
            if(role==1u && cycle>=1u){
                for(uint w=0u;w<FEED/32u;w++){
                    uint addr=(prev&1u)*FEED+w*32u+f,m=owned[addr];
                    owned[addr]=0u;
                    while(m!=0u){
                        uint i=prev*FEED+w*32u+uint(findLSB(m));m&=m-1u;
                        feed[i]=adaptSymbol(feed[i]);
                    }
                }
            }
            if(role==2u && f==0u && cycle>=2u){
                uint n=sizes_[mid],o=mid*FEED,to=(mid&1u)*FEED;
                at&=31u;
                for(uint j=0u;j<n;j+=4u){
                    [[unroll]] for(uint k=0u;k<4u;k++){
                        uint i=j+k;
                        if(i>=n)break;
                        uint t=feed[o+i];
                        steps_[to+i]=r|(at<<16);
                        uint h=r>>8,x=(t>>30)!=0u?r:((h*(t>>15))>>7)&~7u;
                        x-=((h*(t&32767u))>>7)&~7u;
                        uint d=142u-(floatBitsToUint(float(x))>>23);
                        r=(t>>31)!=0u?r:x<<d;at+=(t>>31)!=0u?(t>>26)&31u:d;
                    }
                }
                ends_[mid]=at;
            }
            if(role==3u && cycle>=3u){
                digitBase=((cycle-3u)%3u)*DIGITS;
                for(uint i=f;i<sizes_[low];i+=32u){
                    uint s=steps_[(low&1u)*FEED+i];
                    addLow(feed[low*FEED+i],s&65535u,s>>16);
                }
                uint clear=((cycle-2u)%3u)*DIGITS;
                for(uint i=f;i<DIGITS;i+=32u)digit[clear+i]=0u;
            }
            bool last=cycle>=4u && sizes_[low]==0u;
            if(role==4u && f==0u && cycle>=4u){
                digitBase=((cycle-4u)%3u)*DIGITS;
                emitBatch(ends_[b],last);
                if(last)bytes=(word-1u)*4u+((ends_[b]&31u)>>3)+1u;
            }
            barrier();
            if(last)break;
        }
        if(role==1u)storeContext();
    }
    if(lane==(SCALAR?0u:128u)){
        a[TILE_BYTES+ti]=bytes;
        a[TILE_BYTES+128u+ti]=bytes-1u;
        sizes_[0]=word;
    }
    memoryBarrierBuffer();barrier();
    for(uint i=lane;i<sizes_[0];i+=GX){
        uint v=a[base+i];
        a[base+i]=(v>>24)|((v>>8)&0xff00u)|((v<<8)&0xff0000u)|(v<<24);
    }
    for(uint i=lane;i<CDF_WORDS;i+=GX)a[mine+i]=cdf[i];
}
