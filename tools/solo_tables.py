"""Extract normative AV1 tables from the pinned av1gpu source checkout."""
from pathlib import Path
import hashlib,sys,struct
from subprocess import check_call
from solo_table_inputs import load_tables
tables=load_tables()
target=Path('build')
target.mkdir(exist_ok=True)
out=[]
with (target/'av1_tables.glsl').open('w') as g:
    for key in ('Intra_Frame_Y_Mode','Uv_Mode_Cfl_Allowed','Partition_W8','Partition_W16',
                'Partition_W32','Partition_W64','Skip','Intra_Tx_Type_Set2','Txb_Skip',
                'Eob_Pt_16','Eob_Pt_64','Dc_Sign','Coeff_Base_Eob','Coeff_Br','Dc_Qlookup','Ac_Qlookup','Scan_8x8','Coeff_Base_Ctx_Offset','Coeff_Base','Eob_Extra'):
        print(f'const uint {key}={len(out)}u;',file=g)
        out.extend(tables[key])
    import json
    model=json.loads(Path('models/solo-route-v1.json').read_text())
    if model.pop('sha256')!=hashlib.sha256(json.dumps(model,sort_keys=True).encode()).hexdigest() or model['version']!=1:
        raise ValueError('bad search model')
    print('const int routeW[5]=int[5]('+','.join(map(str,model['weights']))+');',file=g)
    print("const int routeBias=%d,routeThreshold=%d;"%(model['bias'],model['threshold']),file=g)
    import math
    scan=tables['Scan_8x8']
    def constant(name,values,kind='uint'):
        print(f'const {kind} {name}[{len(values)}]={kind}[]('+','.join(map(str,values))+');',file=g)
    constant('SCAN',scan)
    constant('RANK',[scan.index(k) for k in range(64)])
    constant('CTX_OFFSET',tables['Coeff_Base_Ctx_Offset'][25:50])
    cosine=[round(256*(math.sqrt(2) if k else 1)*math.cos(math.pi*k*(2*i+1)/16))
            for k in range(8) for i in range(8)]
    for k in range(8):
        for i in range(4):
            assert cosine[k*8+i] == (-1 if k%2 else 1)*cosine[k*8+7-i]
    constant('COS',[v for i,v in enumerate(cosine) if i%8<4],'int')
    # All reachable inter contexts, compacted separately by quantizer band.
    inter=[4167,806,16973,29744,19647,31194,24773,31895,24035,15339,8386,4676,2175,23974,28622,19923,12222]
    im=len(out)
    print(f'const uint Inter={im}u;',file=g)
    for v in inter:out.extend([v,32768,0])
    print(f'const uint Init={len(out)}u;',file=g)
    for q in range(4):
        c=[]
        # Each distribution has n-1 thresholds and one counter. The
        # terminal 32768 is implicit. Align pairs within each distribution.
        for start,step,n,contexts in [(545,0,4,4),(565,0,10,12),(697,0,2,3),
                (940,195,2,26),(1720,24,5,4),(1816,32,7,4),(1944,18,2,6),
                (2016,160,3,12),(2656,1050,4,63),(8931,2100,4,126),
                (17331,270,2,27),(im,0,2,17)]:
            slot='Inter' if start==im else str(start)
            if q==0:print(f'const uint Slot{slot}={len(c)}u;',file=g)
            for j in range(contexts):
                i=start+step*q+j*(n+1)
                assert out[i+n-1:i+n+1]==[32768,0]
                values=out[i:i+n-1]+[0,0]
                c.extend(values[k]|(values[k+1]<<16) for k in range(0,n,2))
        assert len(c)<=640  # CDF to COUNTS in solo.comp
        if q==0:print(f'const uint InitSize={len(c)}u;',file=g)
        out.extend(c)
assert len(out)<32768
(target/'av1_tables.bin').write_bytes(struct.pack('<%dI'%len(out),*out))
check_call(['glslc','--target-env=vulkan1.1','-Ibuild','-O','src/solo.comp','-o','build/solo.spv'])
check_call(['spirv-val','--target-env','vulkan1.1','build/solo.spv'])
from solo_v2_tables import build as build_v2
if '--v1-only' not in sys.argv:
    build_v2(tables, target)
