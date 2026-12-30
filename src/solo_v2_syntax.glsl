shared uint extent[stageID==1?64:1],vectors[stageID==1?64:1];
void classify(uint sb,uint k){
    uint y=sb/(p.w/64)*8+((k>>1)&1)+((k>>2)&2)+((k>>3)&4);
    uint idx=sb*64+k,n=(p.height%16!=0 && y+1==p.height/8)?1:2;
    if(routed() && y<p.height/8 && n==2)n=a[ROUTE+idx];
    uint root=idx&~(n*n-1);
    bool valid=y<p.height/8;
    extent[k]=valid && inter() && a[INTRA+root]==0 && a[EOB+root]==0 && refId(root)!=2?n:0;
    // The search window is below 256 pixels. Bit 14 is redundant sign
    // extension in the x component and can distinguish reference slots.
    vectors[k]=valid?(a[MV+root]&~16384u)|(refId(root)<<14):0;
    if(phase11() && valid)vectors[k]=(vectors[k]&~8192u)|(a[FILTER+root]<<13);
    if(k<2)a[SB_MASK+2*sb+k]=0;
    barrier();
    for(uint s=4;s<=8;s*=2){
        uint j=k&~(s*s-1),step=s*s/4;
        bool ok=true;
        for(uint i=0;i<4;i++)if(extent[j+i*step]!=s/2 || vectors[j+i*step]!=vectors[j])ok=false;
        barrier();
        if(ok)extent[k]=s;
        barrier();
    }
    a[SHAPE+idx]=max(n,extent[k]);
}
bool topRight(uvec2 b,uint n){
    if(tileLocal(b).y==0 || b.x+n>=tileOrigin(tileFor(b)+1).x)return false;
    uint x=b.x&7,y=b.y&7;
    for(uint s=n;s<8 && (x&s)!=0;s*=2)if((y&s)!=0)return false;
    return true;
}
// AV1 7.10.2 with LAST and GOLDEN, square leaves, no temporal MVP.
// Ignore intra candidates. We need the two highest ranked entries and
// the size of each category for DRL. Preserve insertion order on ties.
uvec2 candMV[8];
uint weight[8],found;
uint matches,targetRef;
void pushCandidate(uint idx,uint w,uint axis){
    uint root=anchor(idx),ref=refId(root);
    if(a[INTRA+root]!=0 || (ref!=targetRef && ref!=2))return;
    matches|=1u<<axis;
    uvec2 v=uvec2(a[MV+root],0);
    if(compoundEnable!=0 && ref==2){
        if(targetRef==1)v.x=a[MV2+root];
        if(targetRef==2)v.y=a[MV2+root];
    }
    for(uint j=0;j<found;j++)if(candMV[j]==v){weight[j]+=w;return;}
    if(found<8){candMV[found]=v;weight[found++]=w;}
}
void findStack(uvec2 b){
    uint idx=cell(b),n=a[SHAPE+idx];
    if(idx!=anchor(idx) || a[INTRA+idx]!=0)return;
    uvec2 local=tileLocal(b);
    uvec2 done=uvec2(0);
    targetRef=refId(idx);
    found=0;matches=0;uint nearSides=0;
    for(uint d=1;d<=5;d+=2){
        if(d==3 && all(greaterThan(local,uvec2(0))))pushCandidate(cell(b-1),4,0);
        for(uint axis=0;axis<2;axis++){
            uint reach=min(6u,2*local[1-axis]);
            if(d>reach || d<=done[axis])continue;
            for(uint j=0;j<n;){
                uvec2 pt=b;
                pt[axis]+=j;pt[1-axis]-=(d+1)/2;
                uint at=cell(pt),s=a[SHAPE+at],len=max(n==8?2u:1u,min(n,s));
                uint inc=2;
                if(s>=n){
                    inc=min(reach-d+1,2*s);
                    done[axis]=inc+d-1;
                }
                pushCandidate(at,len*2*inc,axis);
                j+=len;
            }
        }
        if(d==1){
            if(topRight(b,n))pushCandidate(cell(b+uvec2(n,-1)),4,0);
            nearSides=bitCount(matches);
            for(uint i=0;i<found;i++)weight[i]+=640;
        }
    }
    uvec2 first=uvec2(0),second=uvec2(0);
    uint w0=0,w1=0,nearest=0;
    for(uint i=0;i<found;i++){
        uint w=weight[i];
        if(w>=640)nearest++;
        if(w>w0){second=first;w1=w0;first=candMV[i];w0=w;}
        else if(w>w1){second=candMV[i];w1=w;}
    }
    // AV1 7.10.2.12. For this forward pair each list's different-ref
    // candidates are exactly the other list's same-ref candidates.
    if(goldenEnable!=0 && found<2){
        uvec2 same[2]=uvec2[](uvec2(0),uvec2(0));
        uvec2 counts=uvec2(0);
        for(uint axis=0;axis<2;axis++){
            if(local[1-axis]==0)continue;
            for(uint j=0;j<n && found<2;){
                uvec2 pt=b;pt[axis]+=j;--pt[1-axis];
                uint at=cell(pt),root=anchor(at),ref=refId(root);
                if(a[INTRA+root]==0)for(uint t=0;t<=uint(ref==2);t++){
                    uint v=a[(t==0?MV:MV2)+root];
                    if(targetRef==2){
                        uint r=ref==2?t:ref;
                        if(counts[r]<2){same[counts[r]][r]=v;counts[r]++;}
                    }else if((found==0 || v!=first.x) && (found<2 || v!=second.x)){
                        if(found==0)first.x=v;
                        else if(found==1)second.x=v;
                        found++;
                    }
                }
                j+=a[SHAPE+at];
            }
        }
        if(targetRef==2){
            uvec2 alt[2]=uvec2[](same[0],same[1]);
            for(uint r=0;r<2;r++){
                if(counts[r]==0)alt[0][r]=same[0][1-r];
                if(counts[r]<2)alt[1][r]=same[1-counts[r]][1-r];
            }
            second=found==0 || alt[0]==first?alt[1]:alt[0];
            if(found==0)first=alt[0];
            found=2;
        }
    }
    uint mv=a[MV+idx];
    uint mode=mv==first.x?0:mv==0?1:found>1 && mv==second.x?2:3;
    if(compoundEnable!=0 && targetRef==2){
        uvec2 pair=uvec2(mv,a[MV2+idx]);
        // Prefer a complete predictor, then a single differential, then two.
        mode=pair==first?0:pair==uvec2(0)?6:pair==second?1:
             pair.x==first.x?2:pair.y==first.y?3:7;
        a[PRED2+idx]=first.y;
    }
    a[MODE+idx]=mode|(found<<4)|(nearest<<8)|(nearSides<<12)|(bitCount(matches)<<16);
    a[PRED+idx]=first.x;
}
void component(int v,uint at){
    if(v==0)return;
    sym(at+12,uint(v<0),2);
    uint z=uint(abs(v)-1),d=z>>2;
    uint c=d<2?0:uint(findMSB(d));
    sym(at,c,11);
    if(c==0)sym(at+13,d,2);
    else for(uint i=0;i<c;i++)sym(at+14+i,(d>>i)&1,2);
    sym(at+6+(c==0?2*d:4),z&3,4);
}
bool newAt(uvec2 b){
    uint idx=anchor(cell(b));
    uint ref=refId(idx),mode=a[MODE+idx]&7;
    return a[INTRA+idx]==0 && (ref==2?(mode>=2 && mode!=6):(ref==targetRef && mode==3));
}
void writeDelta(uint mv,uint predictor){
    ivec2 delta=unpackMV(mv)-unpackMV(predictor);
    sym(MvJoint,uint(delta.x!=0)+2*uint(delta.y!=0),4);
    component(delta.y,MvAxis0);
    component(delta.x,MvAxis1);
}
// AV1 switchable filter: a zero global vector never signals one.
uint codedFilter(uint idx){uint mode=a[MODE+idx]&7;return (refId(idx)==2?mode==6:mode==1)?0:2*a[FILTER+idx];}
void filterSyntax(uvec2 b,uvec2 local,uint idx){
    uint mode=a[MODE+idx]&7;
    // The decoder skips the filter symbol for GLOBALMV (single) and GLOBALMV_GLOBALMV (compound).
    if(!phase11() || (refId(idx)==2?mode==6:mode==1))return;
    uint r0=refId(idx)==1?1u:0u,comp=uint(refId(idx)==2);
    uint side[2]=uint[](3u,3u);
    for(uint axis=0;axis<2;axis++)if(local[axis]!=0){
        uvec2 nb=b;--nb[axis];
        uint at=leaf(nb);
        if(a[INTRA+at]==0 && (refId(at)==2 || refId(at)==r0))side[axis]=codedFilter(at);
    }
    uint ctx=side[0]==side[1]?side[0]:side[0]==3?side[1]:side[1]==3?side[0]:3;
    sym(InterpFilter+2*(4u*comp+ctx),codedFilter(idx),3);
}
void interSyntax(uvec2 b,uvec2 local,uint n,uint idx){
    uint data=a[MODE+idx],mode=data&7,num=(data>>4)&15,nearest=(data>>8)&15;
    uint sides=(data>>12)&3,total=data>>16;
    targetRef=refId(idx);
    uint last=0,gold=0,pairs=0;
    for(uint axis=0;axis<2;axis++)if(local[axis]!=0){
        uvec2 nb=b;--nb[axis];
        uint at=leaf(nb);
        if(a[INTRA+at]==0){
            uint ref=refId(at);
            last+=uint(ref!=1);gold+=uint(ref!=0);pairs+=uint(ref==2);
        }
    }
    if(compoundEnable!=0){
        uint avail=uint(local.x!=0)+uint(local.y!=0),numInter=last+gold-pairs;
        uint ctx=avail==0?1:pairs==0?0:pairs==2?4:numInter==2?2:3;
        sym(CompMode+ctx,uint(targetRef==2),2);
        if(targetRef==2){
            uint type=numInter==2?3+uint(pairs>0):pairs==0?2:avail==2?3:4;
            sym(CompRefType+type,0,2);
            sym(UniCompRef+(numInter>0?6:3),0,2);
            sym(UniCompRef+(gold>0?1:4),1,2);
            sym(UniCompRef+(gold>0?2:5),1,2);
        }
    }
    if(targetRef!=2){
    // Forward singles take p1 -> p3 -> p4 (LAST) or p5 (GOLDEN).
    sym(SingleRef+uint(last+gold>0),0,2);
    sym(SingleRef+(last<gold?6u:2u+uint(last>gold)),targetRef,2);
    if(targetRef==0)sym(SingleRef+4+uint(last>0),0,2);
    else sym(SingleRef+8-uint(gold>0),1,2);
    }
    bool touches=false;
    for(uint j=0;j<n;j+=n==8?2:1){
        if(local.x!=0 && newAt(b+uvec2(-1,j)))touches=true;
        if(local.y!=0 && newAt(b+uvec2(j,-1)))touches=true;
    }
    if(topRight(b,n) && newAt(b+uvec2(n,-1)))touches=true;
    uint newCtx=sides==0?uint(total>0):2*sides+uint(!touches);
    if(compoundEnable!=0 && targetRef==2){
        uint refCtx=sides==0?total:sides==1?total+2:5;
        const uint map[15]=uint[](0,1,1,1,1,1,2,3,4,4,4,4,5,6,7);
        sym(CompoundMode+4*map[5*(refCtx>>1)+min(newCtx,4u)],mode,8);
        if(mode==7 || mode==1){
            uint d=uint(mode==1);
            if(num>d+1)sym(Drl+(nearest>d+1?0:nearest==d+1?1:2),0,2);
        }
        if(mode==3 || mode==7)writeDelta(a[MV+idx],a[PRED+idx]);
        if(mode==2 || mode==7)writeDelta(a[MV2+idx],a[PRED2+idx]);
        atomicAdd(a[CTRL+(n==4?43:42)],1);
        if(((a[MV+idx]|a[MV2+idx])&0x30003)!=0)atomicAdd(a[CTRL+44],1);
        return;
    }
    sym(NewMv+newCtx,uint(mode!=3),2);
    if(mode!=3){
        sym(ZeroMv,uint(mode!=1),2);
        if(mode==1)return;
        sym(RefMv+(sides==0?total:sides==1?total+2:5),uint(mode==2),2);
        if(mode==0)return;
    }
    uint drl=uint(mode==2);
    if(num>drl+1)sym(Drl+(nearest>drl+1?0:nearest==drl+1?1:2),0,2);
    if(mode!=3)return;
    writeDelta(a[MV+idx],a[PRED+idx]);
}
#ifdef SOLO_EXT_FMT
uint magnitude(uint at,uint x,uint y,uint n,uint rows){
    return x>=n || y>=rows?0:uint(abs(int(a[at+y*n+x])));
}
#else
uint magnitude(uint at,uint x,uint y,uint n){
    return x>=n || y>=n?0:uint(abs(int(a[at+y*n+x])));
}
uint coeffBase(uint idx,uint plane,uint side){
    return COEFF+idx*96+(plane==0?0:side*side*(plane+3)/4);
}
#endif
// Index of each supported predictor in the compact CDF bank.
uint modeSlot(uint mode){return mode<=2?mode:mode-6;}
// Sum of the DC signs along both edges, set by coefficientHead().
int dcSign;
// Everything a transform block codes before its levels. Returns its EOB.
uint coefficientHead(uvec2 b,uvec2 local,uint idx,uint plane,uint side){
#ifdef SOLO_EXT_FMT
    uint type=uint(plane!=0),n=side>>sx(plane),sz=uint(findMSB(side>>sy(plane)))-2;
#else
    uint type=uint(plane!=0),n=side>>type,sz=uint(findMSB(n))-2;
#endif
    uint at=coeffBase(idx,plane,side),group=sz*2+type-1;
    uint eob=(a[EOB+idx]>>(10*plane))&1023,ctx=type*7;
    dcSign=0;
    for(uint axis=0;axis<2;axis++)if(local[axis]>0){
        bool nonzero=false;
        // DC sign is accumulated over the entire edge in units of 8 luma
        // pixels. An adjacent smaller transform may cover only part of it.
        for(uint j=0;j<side/8;){
            uvec2 pt=b;pt[axis]--;pt[1-axis]+=j;
            uint neighbor=leaf(pt),size=a[SHAPE+neighbor],weight=min(size,side/8);
            if(((a[EOB+neighbor]>>(10*plane))&1023)!=0){
                nonzero=true;
#ifdef SOLO_EXT_FMT
                dcSign+=int(weight*(2u>>(axis==0?sy(plane):sx(plane))))*sign(int(a[coeffBase(neighbor,plane,size*8)]));
#else
                dcSign+=int(weight)*sign(int(a[coeffBase(neighbor,plane,size*8)]));
#endif
            }
            j+=weight;
        }
        ctx+=type*uint(nonzero);
    }
    sym(Txb_Skip+sz*13+ctx,uint(eob==0),2);
    if(eob==0)return 0;
    if(plane==0){
        uint kind=multiTx!=0?a[TX_TYPE+idx]:0;
        if(kind>0 && kind<=3){
            atomicAdd(a[CTRL+44+kind],1);
            atomicAdd(a[CTRL+47+sz],1);
        }
        if(a[INTRA+idx]==0){
            if(multiTx!=1 || sz==3)sym(InterTx+sz,1,2);
            else sym(sz==1?Inter8:Inter16,(sz==1?7:3)+(kind==3?5:kind),sz==1?16:12);
        }else if(sz<3){
            uint slot=modeSlot((a[INTRA+idx]&255u)-1);
            uint symbol=kind==4?0:kind==0?1:kind==3?2:kind+2;
            if(multiTx==1 && inter() && sz==1)sym(Intra_Tx_Type_Set1+4*slot,symbol<=1?symbol:symbol+2,7);
            else sym(Intra_Tx_Type_Set2+(sz-1)*21+3*slot,symbol,5);
        }
    }
    int last=int(eob)-1,e=last==0?0:1+findMSB(last);
#ifdef SOLO_EXT_FMT
    if(rectangular(plane))sym(sz==1?Eob_Pt_32:sz==2?Eob_Pt_128:Eob_Pt_512,uint(e),4+2*sz);
    else sym((sz==0?Eob_Pt_16:sz==1?Eob_Pt_64:sz==2?Eob_Pt_256:Eob_Pt_1024)+type*(sz==3?6:6+2*sz),uint(e),5+2*sz);
#else
    sym((sz==0?Eob_Pt_16:sz==1?Eob_Pt_64:sz==2?Eob_Pt_256:Eob_Pt_1024)+type*(6+2*sz),uint(e),5+2*sz);
#endif
    if(e>=2){
        uint rem=uint(last)-(1u<<(e-1));
        sym(Eob_Extra+group*9+e-2,rem>>(e-2),2);
        for(int j=e-3;j>=0;j--)bit1((rem>>j)&1);
    }
    return eob;
}
#ifdef SOLO_EXT_FMT
void levelTokens(uint at,uint n,uint group,int k,int last){
    bool rect=rectangular(1-(group&1));
    uint rows=rect?2*n:n;
    uint pos=src[scanOffset(n,rect)+k],x=pos&(n-1),y=pos>>findMSB(n);
    uint v=uint(abs(int(a[at+pos])));
    uint r=magnitude(at,x+1,y,n,rows),bot=magnitude(at,x,y+1,n,rows),diag=magnitude(at,x+1,y+1,n,rows);
    if(k==last){
        uint c=k==0?0:k<=int(n*rows/8)?1:k<=int(n*rows/4)?2:3;
        sym(Coeff_Base_Eob+(group*4+c)*2,min(v,3u)-1,3);
    }else{
        uint sum=min(3u,r)+min(3u,bot)+min(3u,diag)+min(3u,magnitude(at,x+2,y,n,rows))+min(3u,magnitude(at,x,y+2,n,rows));
        uint c=pos==0?0:min(4u,(sum+1)/2)+(rect && y<2?11:x+y==1?1:x+y<4?6:21);
        sym(Coeff_Base+(group*26+c)*2,min(3u,v),4);
    }
    if(v>=3){
        uint c=min(6u,(r+bot+diag+1)/2)+(pos==0?0:max(x,y)<2?7:14);
        for(uint i=3;i<=min(v,14u);i+=3)sym(Coeff_Br+(group*21+c)*2,min(v-i,3u),4);
    }
}
void signTokens(uint at,uint n,uint type,int k){
    int v=int(a[at+src[scanOffset(n,rectangular(type))+k]]);
    if(v==0)return;
    if(k==0)sym(Dc_Sign+type*3+(dcSign<0?1:dcSign>0?2:0),uint(v<0),2);
    else bit1(uint(v<0));
    if(abs(v)>=15)token(0x80000000u|uint(abs(v)-14));
}
void coefficients(uvec2 b,uvec2 local,uint idx,uint plane,uint side){
    int last=int(coefficientHead(b,local,idx,plane,side))-1;
    uint type=uint(plane!=0),n=side>>sx(plane),at=coeffBase(idx,plane,side),group=(uint(findMSB(side>>sy(plane)))-2)*2+type-1;
    for(int k=last;k>=0;k--)levelTokens(at,n,group,k,last);
    for(int k=0;k<=last;k++)signTokens(at,n,type,k);
}
#else
void levelTokens(uint at,uint n,uint group,int k,int last){
    uint pos=src[scanTable(n)+k],x=pos&(n-1),y=pos>>findMSB(n);
    uint v=uint(abs(int(a[at+pos])));
    uint r=magnitude(at,x+1,y,n),bot=magnitude(at,x,y+1,n),diag=magnitude(at,x+1,y+1,n);
    if(k==last){
        uint c=k==0?0:k<=int(n*n/8)?1:k<=int(n*n/4)?2:3;
        sym(Coeff_Base_Eob+(group*4+c)*2,min(v,3u)-1,3);
    }else{
        uint sum=min(3u,r)+min(3u,bot)+min(3u,diag)+min(3u,magnitude(at,x+2,y,n))+min(3u,magnitude(at,x,y+2,n));
        uint c=pos==0?0:min(4u,(sum+1)/2)+(x+y==1?1:x+y<4?6:11);
        sym(Coeff_Base+(group*16+c)*2,min(3u,v),4);
    }
    if(v>=3){
        uint c=min(6u,(r+bot+diag+1)/2)+(pos==0?0:max(x,y)<2?7:14);
        for(uint i=3;i<=min(v,14u);i+=3)sym(Coeff_Br+(group*21+c)*2,min(v-i,3u),4);
    }
}
void signTokens(uint at,uint n,uint type,int k){
    int v=int(a[at+src[scanTable(n)+k]]);
    if(v==0)return;
    if(k==0)sym(Dc_Sign+type*3+(dcSign<0?1:dcSign>0?2:0),uint(v<0),2);
    else bit1(uint(v<0));
    if(abs(v)>=15)token(0x80000000u|uint(abs(v)-14));
}
void coefficients(uvec2 b,uvec2 local,uint idx,uint plane,uint side){
    int last=int(coefficientHead(b,local,idx,plane,side))-1;
    uint type=uint(plane!=0),n=side>>type,at=coeffBase(idx,plane,side),group=(uint(findMSB(n))-2)*2+type-1;
    for(int k=last;k>=0;k--)levelTokens(at,n,group,k,last);
    for(int k=0;k<=last;k++)signTokens(at,n,type,k);
}
#endif
// Phase 11 spreads a block with many coefficients over a whole group: lanes
// count the tokens of equal shares of the levels and signs, a prefix sum
// places them, and the shares are then written independently. The header of
// each plane goes through shared memory because it precedes the levels.
// The job list must not share PRED2: compound interSyntax reads PRED2 cells
// in the same stage the syntax workgroups append to the list. QUADCOST is
// dead after the motion passes (and equals PRED2 when compound is off).
const uint HEAVY_JOBS=QUADCOST,HEAVY_EOB=48;
shared uint headCount[stageID==2?3:1],share[stageID==2?64:1],planeTokens[stageID==2?3:1];
shared int signSum[stageID==2?3:1];
void place(uint j,uint word){a[(j<8?head:tape)+j]=word;}
void heavyBlock(uint job,uint lane){
    uint idx=a[HEAVY_JOBS+job],k=idx&63,sb=idx/64;
    uvec2 b=8*uvec2(sb%(p.w/64),sb/(p.w/64))+
        uvec2((k&1)|((k>>1)&2)|((k>>2)&4),((k>>1)&1)|((k>>2)&2)|((k>>3)&4));
    uint side=8*a[SHAPE+idx],first=a[COUNTS+idx];
    uvec3 eob=(uvec3(a[EOB+idx])>>uvec3(0,10,20))&1023;
    if(lane<3){
        stash=16*lane;usedSymbols=0;
        coefficientHead(b,tileLocal(b),idx,lane,side);
        headCount[lane]=usedSymbols;signSum[lane]=dcSign;planeTokens[lane]=0;
        stash=~0u;
    }
    barrier();
    // Levels of plane 0 from last to first, its signs, then planes 1 and 2.
    uvec3 start=uvec3(0,2*eob.x,2*(eob.x+eob.y));
    uint total=start.z+2*eob.z,m=(total+63)/64,sum=0;
    for(uint e=lane*m;e<min(total,(lane+1)*m);e++){
#ifdef SOLO_EXT_FMT
        uint pl=e<start.y?0:e<start.z?1:2,i=e-start[pl],n=side>>sx(pl);
#else
        uint pl=e<start.y?0:e<start.z?1:2,i=e-start[pl],n=side>>uint(pl!=0);
#endif
        uint rank=i<eob[pl]?eob[pl]-1-i:i-eob[pl];
#ifdef SOLO_EXT_FMT
        uint v=uint(abs(int(a[coeffBase(idx,pl,side)+src[scanOffset(n,rectangular(pl))+rank]])));
#else
        uint v=uint(abs(int(a[coeffBase(idx,pl,side)+src[scanTable(n)+rank]])));
#endif
        uint tokens=i>=eob[pl]?uint(v!=0)+uint(v>=15):v<3?1:2+(min(v,14u)-3)/3;
        sum+=tokens;
        atomicAdd(planeTokens[pl],tokens);
    }
    share[lane]=sum;
    barrier();
    tape=TAPE+idx*SLOT;head=inlineAt(b);
    capacity=side/8*(side/8)*SLOT;
    uint at=first,pl=lane/16;
    for(uint q=0;q<pl && q<3;q++)at+=headCount[q]+planeTokens[q];
    if(pl<3 && lane%16<headCount[pl])place(at+lane%16,heads[lane]);
    if(lane==63)a[COUNTS+idx]=at;
    at=first;
    for(uint i=0;i<lane;i++)at+=share[i];
    for(uint e=lane*m;e<min(total,(lane+1)*m);e++){
        pl=e<start.y?0:e<start.z?1:2;
#ifdef SOLO_EXT_FMT
        uint i=e-start[pl],n=side>>sx(pl),type=uint(pl!=0),from=coeffBase(idx,pl,side);
#else
        uint i=e-start[pl],n=side>>uint(pl!=0),type=uint(pl!=0),from=coeffBase(idx,pl,side);
#endif
        uint base16=headCount[0]+(pl>0?headCount[1]:0)+(pl>1?headCount[2]:0);
        usedSymbols=at+base16;
        dcSign=signSum[pl];
#ifdef SOLO_EXT_FMT
        if(i<eob[pl])levelTokens(from,n,(uint(findMSB(side>>sy(pl)))-2)*2+type-1,int(eob[pl]-1-i),int(eob[pl])-1);
        else signTokens(from,n,type,int(i-eob[pl]));
#else
        if(i<eob[pl])levelTokens(from,n,(uint(findMSB(n))-2)*2+type-1,int(eob[pl]-1-i),int(eob[pl])-1);
        else signTokens(from,n,type,int(i-eob[pl]));
#endif
        at=usedSymbols-base16;
    }
}
// A merged 64x64 skip leaves CurrentQIndex unchanged. Find the most
// recent signalled SB in tile raster order (at most 12 SB per tile).
void deltaQuant(uvec2 b,uint sb){
    uvec2 origin=tileOrigin(tileFor(b))/8,end=tileOrigin(tileFor(b)+1)/8;
    uvec2 at=b/8;
    int prev=0;
    while(at!=origin){
        if(at.x==origin.x){at.x=end.x;--at.y;}
        --at.x;
        uint last=at.y*grid().x+at.x;
        if(a[SHAPE+last*64]!=8){prev=qOffset(last);break;}
    }
    int delta=qOffset(sb)-prev;
    uint mag=uint(abs(delta));
    sym(DeltaQ,min(mag,3u),4);
    if(mag>=3){bit1(0);bit1(0);bit1(0);bit1(mag-3);} // only 3 or 4
    if(mag!=0)bit1(uint(delta<0));
}
void syntaxBlock(uvec2 b){
    uint idx=cell(b),n=a[SHAPE+idx];
    if(idx!=anchor(idx))return;
    tape=TAPE+idx*SLOT;head=inlineAt(b);
    capacity=n*n*SLOT;
    usedSymbols=0;
    uvec2 local=tileLocal(b);
    uint west=local.x==0?0:cell(b-uvec2(1,0)),top=local.y==0?0:cell(b-uvec2(0,1));
    for(uint s=8;s>=2;s/=2){
        if(((b.x|b.y)&(s-1))!=0)continue;
        uint ctx=uint(local.y>0 && a[SHAPE+top]<s)+2*uint(local.x>0 && a[SHAPE+west]<s);
        uint at=(s==8?Partition_W64:s==4?Partition_W32:Partition_W16)+5*ctx;
        if(b.y+s/2>=p.height/8)edgeSplit(at);
        else sym(at,s==n?0:3,10);
        if(s==n)break;
    }
    if(n==1)sym(Partition_W8,0,4);
    bool skip=a[EOB+idx]==0;
    uint ctx=uint(local.x>0 && a[EOB+leaf(b-uvec2(1,0))]==0)+uint(local.y>0 && a[EOB+leaf(b-uvec2(0,1))]==0);
    sym(Skip+ctx,uint(skip),2);
    if(aq() && (idx&63)==0 && !(n==8 && skip))deltaQuant(b,idx/64);
    uint rawIntra=a[INTRA+idx];
    uint intra=rawIntra&255u,uvMode=rawIntra>>8;
    uint leftMode=local.x!=0?(a[INTRA+anchor(west)]&255u):0;
    uint topMode=local.y!=0?(a[INTRA+anchor(top)]&255u):0;
    if(inter()){
        uint count=uint(leftMode!=0)+uint(topMode!=0);
        uint context=all(greaterThan(local,uvec2(0)))?(count==2?3:count):2*count;
        sym(IsInter+context,uint(intra==0),2);
    }
    if(intra==0){interSyntax(b,local,n,idx);filterSyntax(b,local,idx);}
    else{
        uint mode=intra-1;
        uint up=(topMode==2 || topMode==11)?1:(topMode==3 || topMode==12)?2:0;
        uint left=(leftMode==2 || leftMode==11)?1:(leftMode==3 || leftMode==12)?2:0;
        sym(inter()?YMode+7*(n-1):Intra_Frame_Y_Mode+7*(5*up+left),mode,13);
        if(mode==1 || mode==2)sym(Angle_Delta+4*(mode-1),3,7);
        sym(Uv_Mode_Cfl_Allowed+7*modeSlot(mode),uvMode,14);
    }
    if(phase11() && (a[EOB+idx]&1023)+((a[EOB+idx]>>10)&1023)+(a[EOB+idx]>>20)>=HEAVY_EOB){
        // heavyBlock() appends the coefficients and completes the count.
        a[HEAVY_JOBS+atomicAdd(a[HEAVY_INDIRECT],1)]=idx;
        if(coded32() && n==4)atomicAdd(a[CTRL+18],1);
        a[COUNTS+idx]=usedSymbols;
        atomicOr(a[SB_MASK+idx/32],1u<<(idx&31));
        return;
    }
    if(!skip)for(uint pl=0;pl<3;pl++)coefficients(b,local,idx,pl,n*8);
    else if(n>1)atomicAdd(a[CTRL+9+findMSB(n)],1);
    if(coded32() && !skip && n==4)atomicAdd(a[CTRL+18],1);
    a[COUNTS+idx]=usedSymbols;
    atomicOr(a[SB_MASK+idx/32],1u<<(idx&31));
}
void tile(uint index){
    base=index*STRIDE;low=0;rng=32768;cnt=-9;len=0;partial=0;
    uvec2 id=uvec2(index%tileCols(),index/tileCols());
    uvec2 start=tileOrigin(id)/8,end=tileOrigin(id+1)/8;
    for(uint y=start.y;y<end.y;y++)
    for(uint x=start.x;x<end.x;x++)
    for(uint halfSB=0;halfSB<2;halfSB++){
        uint sb=y*(p.w/64)+x;
        uint mask=a[SB_MASK+2*sb+halfSB];
        while(mask!=0){
            uint k=32*halfSB+findLSB(mask);
            mask&=mask-1;
            uint idx=sb*64+k,at=TAPE+idx*SLOT;
            uint n=a[COUNTS+idx];
            uint bx=(k&1)+((k>>1)&2)+((k>>2)&4),by=((k>>1)&1)+((k>>2)&2)+((k>>3)&4);
            uint fast=inlineAt(uvec2(8*x+bx,8*y+by));
            for(uint j=0;j<n;j+=4){
                // Both tape regions have eight-word aligned capacity. Issue
                // four independent reads before entering the serial coder.
                // (A one-group prefetch helps discrete GPUs, which use
                // tileCoop(), but costs ~3% on the 2-CU iGPU.)
                uint r=(j<8?fast:at)+j;
                uvec4 lo=uvec4(a[r],a[r+1],a[r+2],a[r+3]);
                for(uint t=0;t<min(4u,n-j);t++){
                    uint word=lo.x;
                    lo=lo.yzwx;
                    if((word&0xfff00000u)==0x40200000u)consumeBinary(word);
                    else if((word&0x40000000u)!=0)consumeAdaptive(word);
                    else if((word&0x80000000u)==0)consume(word);
                    else golomb(word);
                }
            }
        }
    }
    finish();
    if(adapt())atomicAdd(a[CTRL+13],1);
}
// Phase 8A pipelined range stage. The workgroup has 4 x the reported
// subgroup size S (spec constant rangeCoop); role = local index / S, so
// each role normally fills one hardware subgroup. No subgroup builtins:
// they would make AMD compile every v2 kernel at wave64 (~2% slower).
// Only barrier() and LDS atomics synchronise, so any wave mapping is exact.
//  3: all lanes fetch tape words into a ring. Every lane walks the same
//     block sequence and copies only ring slots = its lane mod width, so
//     the fetcher needs no intra-subgroup synchronisation;
//  1, 2: one lane each adapts the CDFs of half of the contexts and writes
//     a fixed (fl, fh, n-1-s) symbol. A context (base position) always
//     belongs to the same adapter, and contexts never share words;
//  0: lane 0 runs only the arithmetic coder.
// Each stage is serial in its own state, so the bytes match tile().
// Bit 30 replaces consume()'s fl==32768 test (adaptive: symbol 0).
// The host enables it only for 16..64-wide subgroups (else scalar tile()).
const uint RING=256;
// Phase 11 splits the coder. The range does not depend on the low end of the
// interval, so one lane follows the range and another one adds the low end up.
const bool SPLIT_CODER=(featureFlags2&1u)!=0;
const uint RINGS=SPLIT_CODER?4:3;
shared uint ring[stageID==3 && rangeCoop!=0?RINGS*RING:1],symbols[stageID==3 && rangeCoop!=0?RINGS*RING:1];
shared uint ringCount[stageID==3 && rangeCoop!=0?RINGS:1],steps[SPLIT_CODER && stageID==3 && rangeCoop!=0?2*RING:1];
// Words owned by the second adapter, one bit per ring entry.
shared uint ringOwner[stageID==3 && rangeCoop!=0?RINGS*RING/32:1];
shared uint ringOwnerHi[stageID==3 && rangeCoop!=0?RINGS*RING/32:1];
// Bit 45 gives the adapters four lanes: each owns a quarter of the contexts.
bool coop4(){return (featureFlags2&8192u)!=0;}
// Adapter owning a tape word: raw, binary-coded and escape words go to the
// first adapter (bucket 0 of the parallel-adapter layouts).
uint owner(uint word){
    if((word&0xc0000000u)!=0x40000000u)return coop4()?0u:1u;
    uint pos=word&65535u;
    return coop4()?((pos^(pos>>1))&3u):1+((pos^(pos>>1))&1);
}
uint fixedSymbol(uint fl6,uint fh6,uint tail,bool first){
    return fl6|(fh6<<10)|(tail<<20)|(uint(first)<<30);
}
uint adaptSymbol(uint word,uint bank){
    if((word&0x80000000u)!=0)return word;
    if((word&0x40000000u)==0)return word|(uint((word&1023u)==512u)<<30);
    uint pos=bank+(word&65535u),s=(word>>16)&15,n=(word>>20)&31;
    if((word&0xfff00000u)==0x40200000u){
        s&=1;
        uint first=loadCDF(pos),v=first&65535,count=first>>16;
        storeCDF(pos,adjust(v,0,s,4+(count>>4))|(min(32u,count+1)<<16));
        uint q=(32768-v)>>6;
        return s==0?fixedSymbol(512,q,1,true):q;
    }
    if(n==0){
        uint p0=threshold(pos,4)-threshold(pos,1)+threshold(pos,7)-threshold(pos,5)+32768-threshold(pos,8);
        return fixedSymbol(p0>>6,0,0,(p0>>6)==512);
    }
    if(n<=4){
        uint first=loadCDF(pos),second=loadCDF(pos+1),v=first&65535;
        uint mid=first>>16,last=n==3?32768:second&65535;
        uint count=n==3?second&65535:second>>16;
        uint rate=4+(count>>4)+uint(n==4);
        uint fl=s==0?32768:32768-(s==1?v:s==2?mid:last);
        uint fh=32768-(s==0?v:s==1?mid:s==2?last:32768);
        storeCDF(pos,adjust(v,0,s,rate)|(adjust(mid,1,s,rate)<<16));
        uint next=min(32u,count+1);
        storeCDF(pos+1,n==3?next:adjust(last,2,s,rate)|(next<<16));
        return fixedSymbol(fl>>6,fh>>6,n-1-s,s==0);
    }
    uint fl=s==0?32768:32768-threshold(pos,s-1),fh=s==n-1?0:32768-threshold(pos,s);
    uint count=threshold(pos,n-1),rate=4+(count>>4)+uint(n>3);
    uint pairs[8];
    [[unroll]] for(uint i=0;i<8;i++)if(2*i<n)pairs[i]=loadCDF(pos+i);
    [[unroll]] for(uint i=0;i<8;i++)if(2*i<n){
        uint lo=2*i==n-1?min(32u,count+1):adjust(pairs[i]&65535,2*i,s,rate);
        uint hi=2*i+1>=n-1?min(32u,count+1):adjust(pairs[i]>>16,2*i+1,s,rate);
        storeCDF(pos+i,lo|(hi<<16));
    }
    return fixedSymbol(fl>>6,fh>>6,n-1-s,(fl>>6)==512);
}
void codeSymbol(uint item){
    if((item&0x80000000u)!=0){golomb(item);return;}
    uint scale=(rng>>8)&255,tail=(item>>20)&1023;
    uint upper=(item&0x40000000u)!=0?rng:((scale*(item&1023))>>1)+4*(tail+1);
    uint lower=((scale*((item>>10)&1023))>>1)+4*tail;
    low+=rng-upper;
    rng=upper-lower;
    normalizeRange();
}
// Advance only the range. Returns the addend of the low end with the shift
// above it, or the range in front of an escape, which is coded in one go.
uint rangeStep(uint item){
    uint before=rng;
    if((item&0x80000000u)!=0){
        for(int bit=2*findMSB(item&0x7fffffffu);bit>=0;--bit){
            uint split=(((rng>>8)*256u)>>1)+4;
            rng=(((item&0x7fffffffu)>>bit)&1)!=0?split:rng-split;
            rng<<=15-findMSB(rng);
        }
        return 0x80000000u|before;
    }
    // rng stays below 65536 after normalization, so scale needs no mask.
    uint scale=rng>>8;
    uint fh=(item>>10)&1023u,tail4=(item>>18)&0xFFCu;
    uint lower=((scale*fh)>>1)+tail4;
    uint upper=(item&0x40000000u)!=0?rng:((scale*(item&1023u))>>1)+tail4+4u;
    rng=upper-lower;
    uint shift=15-findMSB(rng);
    rng<<=shift;
    return (before-upper)|(shift<<16);
}
// Common path without the golomb escape bit test or loop.
uint rangeStepPlain(uint item){
    uint before=rng;
    uint scale=rng>>8;
    uint fh=(item>>10)&1023u,tail4=(item>>18)&0xFFCu;
    uint lower=((scale*fh)>>1)+tail4;
    uint upper=(item&0x40000000u)!=0?rng:((scale*(item&1023u))>>1)+tail4+4u;
    rng=upper-lower;
    uint shift=15-findMSB(rng);
    rng<<=shift;
    return (before-upper)|(shift<<16);
}
void tileCoop(uint index,uint lane){
    base=index*STRIDE;
    uint role=lane/rangeCoop,f=lane%rangeCoop,S=rangeCoop;
    bool coder=role==0 && f==0;
    rng=32768;
    if(coder){low=0;cnt=-9;len=0;partial=0;}
    uvec2 id=uvec2(index%tileCols(),index/tileCols());
    uvec2 start=tileOrigin(id)/8,end=tileOrigin(id+1)/8;
    uint bank=cacheCDF!=0?0:base+CDF;
    // Fetcher cursor: superblock, remaining cell masks, current block.
    uvec2 at=start;
    uint m0=0,m1=0,j=0,n=0,fast=0,slow=0;
    bool done=false;
    if(role==(coop4()?6u:3u)){
        uint sb=at.y*(p.w/64)+at.x;
        m0=a[SB_MASK+2*sb];m1=a[SB_MASK+2*sb+1];
        for(uint w=f;w<RINGS*RING/32;w+=S){ringOwner[w]=0;if(coop4())ringOwnerHi[w]=0;}
    }
    barrier();
    for(uint k=0,b0=0,b1=RINGS-1,b2=RINGS-2,b3=1;;k++){
        // Buffers of this round: b0 fetch, b1 adapt, b2 code. The split coder
        // follows the range in b2 and adds up the low end of b3.
        if(role==(coop4()?6u:3u)){
            uint c=0;
            while(c<RING && !done){
                if(j>=n){
                    while(m0==0 && m1==0){
                        if(++at.x==end.x){at.x=start.x;if(++at.y==end.y){done=true;break;}}
                        uint sb=at.y*(p.w/64)+at.x;
                        m0=a[SB_MASK+2*sb];m1=a[SB_MASK+2*sb+1];
                    }
                    if(done)break;
                    uint e=m0!=0?findLSB(m0):32+findLSB(m1);
                    if(m0!=0)m0&=m0-1;else m1&=m1-1;
                    uint idx=(at.y*(p.w/64)+at.x)*64+e;
                    n=a[COUNTS+idx];slow=TAPE+idx*SLOT;j=0;
                    uint bx=(e&1)+((e>>1)&2)+((e>>2)&4),by=((e>>1)&1)+((e>>2)&2)+((e>>3)&4);
                    fast=inlineAt(8*at+uvec2(bx,by));
                    continue;
                }
                uint take=min(n-j,RING-c);
                for(uint s=c+(f+S-c%S)%S;s<c+take;s+=S){
                    uint w=j+s-c,word=a[(w<8?fast:slow)+w];
                    ring[b0*RING+s]=word;
                    uint o=owner(word);
                    if(coop4()){
                        if((o&1u)!=0)atomicOr(ringOwner[b0*(RING/32)+s/32],1u<<(s&31));
                        if((o&2u)!=0)atomicOr(ringOwnerHi[b0*(RING/32)+s/32],1u<<(s&31));
                    }else if(o==2)atomicOr(ringOwner[b0*(RING/32)+s/32],1u<<(s&31));
                }
                c+=take;j+=take;
            }
            if(f==0)ringCount[b0]=c;
            // Buffer b2 was last read by the adapters before this barrier.
            for(uint w=f;w<RING/32;w+=S){
                ringOwner[b2*(RING/32)+w]=0;
                if(coop4())ringOwnerHi[b2*(RING/32)+w]=0;
            }
        }
        if(role>=1 && role<=(coop4()?4u:2u) && f==0 && k>=1){
            uint o=b1*RING,m=ringCount[b1];
            for(uint w=0;w<m;w+=32){
                uint valid=m-w>=32?~0u:(1u<<(m-w))-1u;
                uint bits;
                if(coop4()){
                    uint me=role-1u;
                    uint lo=ringOwner[o/32+w/32],hi=ringOwnerHi[o/32+w/32];
                    bits=((me&1u)!=0?lo:~lo)&((me&2u)!=0?hi:~hi)&valid;
                }else{
                    bits=ringOwner[o/32+w/32];
                    if(role==1)bits=~bits&valid;
                }
                while(bits!=0){
                    uint i=o+w+findLSB(bits);
                    bits&=bits-1;
                    symbols[i]=adaptSymbol(ring[i],bank);
                }
            }
        }
        if(SPLIT_CODER){
            if(role==(coop4()?5u:4u) && f==0 && k>=2){
                uint o=b2*RING,m=ringCount[b2],to=(k&1)*RING,i=0;
                for(;i+4<=m;i+=4){
                    uint s0=symbols[o+i],s1=symbols[o+i+1],s2=symbols[o+i+2],s3=symbols[o+i+3];
                    if(((s0|s1|s2|s3)&0x80000000u)==0){
                        steps[to+i]=rangeStepPlain(s0);
                        steps[to+i+1]=rangeStepPlain(s1);
                        steps[to+i+2]=rangeStepPlain(s2);
                        steps[to+i+3]=rangeStepPlain(s3);
                    }else{
                        steps[to+i]=rangeStep(s0);
                        steps[to+i+1]=rangeStep(s1);
                        steps[to+i+2]=rangeStep(s2);
                        steps[to+i+3]=rangeStep(s3);
                    }
                }
                for(;i<m;i++)steps[to+i]=rangeStep(symbols[o+i]);
            }
            if(coder && k>=3){
                uint o=b3*RING,m=ringCount[b3],from=(~k&1)*RING,i=0;
                for(;i+4<=m;i+=4){
                    uint it0=steps[from+i],it1=steps[from+i+1],it2=steps[from+i+2],it3=steps[from+i+3];
                    if(((it0|it1|it2|it3)&0x80000000u)==0){
                        low+=it0&65535;shiftLow(int(it0>>16));
                        low+=it1&65535;shiftLow(int(it1>>16));
                        low+=it2&65535;shiftLow(int(it2>>16));
                        low+=it3&65535;shiftLow(int(it3>>16));
                    }else{
                        uint items[4]=uint[](it0,it1,it2,it3);
                        [[unroll]] for(uint q=0;q<4;q++){
                            uint item=items[q];
                            if((item&0x80000000u)!=0){rng=item&65535;golomb(symbols[o+i+q]);}
                            else{low+=item&65535;shiftLow(int(item>>16));}
                        }
                    }
                }
                for(;i<m;i++){
                    uint item=steps[from+i];
                    if((item&0x80000000u)!=0){rng=item&65535;golomb(symbols[o+i]);}
                    else{low+=item&65535;shiftLow(int(item>>16));}
                }
            }
        }else if(coder && k>=2){
            uint o=b2*RING,m=ringCount[b2];
            for(uint i=0;i<m;i++)codeSymbol(symbols[o+i]);
        }
        barrier();
        if(SPLIT_CODER?k>=2 && ringCount[b2]==0:k>=1 && ringCount[b1]==0)break;
        b3=b2;b2=b1;b1=b0;b0=b0==RINGS-1?0:b0+1;
    }
    if(coder){
        finish();
        if(adapt())atomicAdd(a[CTRL+13],1);
    }
}
