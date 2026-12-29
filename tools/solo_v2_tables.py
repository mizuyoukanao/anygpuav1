"""Generate Solo v2 packed CDF banks and the SVT integer butterfly schedules."""
import math
import re
import struct
from pathlib import Path
from subprocess import check_call


def butterflies(g):
    snapshot = Path(__file__).with_name('solo_butterflies.glsl')
    if snapshot.is_file():
        g.write(snapshot.read_text())
        return
    # See docs/solo-notices.md for SVT-AV1 notices. Translate only the
    # fixed-size butterfly assignments, with static indexing throughout.
    for direction, filename in [('f', 'transforms.c'), ('i', 'inv_transforms.c')]:
        source = (Path('deps/svt/Source/Lib/Codec') / filename).read_text()
        # SVT sinpi_arr(13/12), ADST4 for inter chroma of an 8x8 leaf.
        bits = 13 if direction == 'f' else 12
        a,b,c,d = (2642,4964,6689,7606) if bits==13 else (1321,2482,3344,3803)
        matrix = [(a,b,c,d),(c,c,0,-c),(d,-a,-c,b),(b,-d,c,-a)]
        print(f'void {direction}adst4_{bits}(inout int v[4]){{ int t[4];',file=g)
        for j,row in enumerate(matrix if direction=='f' else zip(*matrix)):
            expr = '+'.join(f'({x})*v[{i}]' for i,x in enumerate(row))
            print(f't[{j}]=({expr}+{1<<(bits-1)})>>{bits};',file=g)
        print('v=t;}',file=g)
        for kind,n in [('dct',4),('dct',8),('dct',16),('dct',32),('adst',8),('adst',16)]:
            name = f'{direction}{kind}{n}'
            code = source.split(f'void svt_av1_{name}_new(', 1)[1].split('\n}', 1)[0]
            ops = re.findall(r'^\s*bf1\[(\d+)\]\s*=\s*([^;]+);', code, re.M)
            assert len(ops) == (2 * int(math.log2(n)) + (1 if kind=="adst" else -1)) * n, name
            for bits in ([12] if direction == 'i' or n == 32 else [13, 12] if n == 16 else [13]):
                print(f'void {name}_{bits}(inout int v[{n}]){{\n    int t[{n}];', file=g)
                def cosine(m):
                    return str(round((1 << bits) * math.cos(math.pi * int(m[1]) / 128)))
                for k, (idx, expr) in enumerate(ops):
                    assert int(idx) == k % n
                    a, b = ('v', 't') if k // n % 2 == 0 else ('t', 'v')
                    expr = re.sub(r'cospi\[(\d+)\]', cosine, expr.replace('input', a).replace('bf0', a))
                    expr = re.sub(r'clamp_value\((.*), stage_range\[stage\]\)', r'clamp(\1,-32768,32767)', expr)
                    expr = re.sub(r'half_btf\((.*?), (.*?), (.*?), (.*?), cos_bit\)',
                                  rf'((\1*\2 + \3*\4 + {1 << (bits-1)}) >> {bits})', expr)
                    print(f'    {b}[{idx}] = {expr};', file=g)
                for i in range(n):
                    print(f'    v[{i}] = t[{i}];', file=g)
                print('}', file=g)


def axes(g, ext=False):
    # Literal strides avoid dynamically indexed private register arrays.
    for axis in ('forwardColumn','forwardRow','inverseRow','inverseColumn'):
        print(f'void {axis}(uint off,uint line,uint n,uint kind{",uint pitch,bool rect" if ext else ""}){{', file=g)
        for side in (32, 16, 8, 4):
            col = axis.endswith('Column')
            fwd = axis.startswith('forward')
            bits = 13 if side < 32 and fwd and (col or side != 16) else 12
            fn = ('f' if fwd else 'i') + f'dct{side}_{bits}'
            shift = (4 if fwd else 2) if side == 32 else int(math.log2(side)) - 2
            print(f'    if(n=={side} && (n!=32 || wideTx())){{', file=g)
            print(f'        int v[{side}];', file=g)
            addr = [f'off+line+{k*side}' if col else f'off+line*{side}+{k}' for k in range(side)]
            if ext:
                addr = [f'off+line+{k}*pitch' if col else f'off+line*pitch+{k}' for k in range(side)]
            for k, pos in enumerate(addr):
                print(f'        v[{k}]=tx[{pos}];', file=g)
            if side<32:
                if side in (8,16):
                    val='2*v[j]' if side==8 else '((11586*v[j]+2048)>>12)'
                    print(f'        if(multiTx!=0 && !wideTx() && kind==4){{for(int j=0;j<{side};j++)v[j]={val};}}else',file=g)
                adst=fn.replace('dct','adst')
                print(f'        if(((multiTx!=0 && !wideTx()) || (qualityPlus() && intraStage())) && (kind&{1 if col else 2})!=0){adst}(v); else', file=g)
            print(f'        {fn}(v);', file=g)
            for k, pos in enumerate(addr):
                val = f'v[{k}]'
                if axis == 'inverseColumn':
                    val = f'clamp(predicted({pos})+(({val}+8)>>4),0,255)'
                elif col == fwd and shift:
                    val = f'({val}+{1 << (shift-1)})>>{shift}'
                if ext:
                    if axis == 'inverseColumn':
                        val = val.replace('0,255','0,MAX_PX')
                    elif axis == 'inverseRow' and side == 16:
                        val = f'rect?(v[{k}]+1)>>1:({val})'
                    elif axis == 'forwardRow':
                        val = f'rect?(v[{k}]*5793+2048)>>12:({val})'
                print(f'        tx[{pos}]={val};', file=g)
            print('    }', file=g)
        print('}', file=g)


def jev_shader(target,version=1):
    import hashlib, json
    model=json.loads(Path('models/solo-v2-jev.json' if version==1 else 'models/solo-v2-jev-v2.json').read_text())
    digest=model.pop('sha256')
    if hashlib.sha256(json.dumps(model,sort_keys=True,separators=(',',':')).encode()).hexdigest()!=digest:
        raise ValueError('Jev model SHA-256 mismatch')
    heads=['refine_me','merge32','split8']+([] if version==1 else ['sb_aq','tx_type'])
    if model['version']!=version or model['heads']!=heads or len(model['networks'])!=(3 if version==1 else 9):
        raise ValueError('unsupported Jev model')
    with (target/'jev.glsl').open('w' if version==1 else 'a') as g:
        print('int jevScore'+('' if version==1 else '2')+'(uint head,ivec4 x,ivec4 y){',file=g)
        for k,m in enumerate(model['networks']):
            shift=m['shift']
            bias=m['bias']-m['threshold']
            bound=abs(bias)
            assert 0<=shift<31 and len(m['w'])==len(m['b'])==len(m['out'])==12
            print(f'if(head=={k}u){{int result={bias};',file=g)
            for row,b,v in zip(m['w'],m['b'],m['out']):
                assert len(row)==8 and all(type(i)==int for i in [*row,b,v])
                size=abs(b)+255*sum(map(abs,row))
                bound+=abs(v)*(size>>shift)
                if max(size,bound)>=2**31:raise ValueError('Jev int32 overflow')
                expr='+'.join(f'{var}[{i%4}]*({weight})' for i,(var,weight) in enumerate(zip('xxxxyyyy',row)))
                print(f'result+=({v})*max(0,({b}+{expr})>>{shift});',file=g)
            print('return result;}',file=g)
        print('return 0;}',file=g)

def build(tables, target, ext=False):
    suffix = '_ext' if ext else ''
    jev_shader(target)
    jev_shader(target,2)
    with (target / f'solo_axes{suffix}.glsl').open('w') as g:
        axes(g, ext)
    out = []
    with (target / f'av1_tables_v2{suffix}.glsl').open('w') as g:
        if ext:
            import io
            code = io.StringIO()
            butterflies(code)
            g.write(code.getvalue().replace('-32768,32767', '-TX_LIMIT,TX_LIMIT-1'))
        else:
            butterflies(g)
        def mark(name, value):
            print(f'const uint {name}={value}u;', file=g)
        for name in ('Dc_Qlookup', 'Ac_Qlookup', 'Scan_4x4', 'Scan_8x8', 'Scan_16x16', 'Scan_32x32') + (('Scan_4x8','Scan_8x16','Scan_16x32') if ext else ()):
            mark(name, len(out))
            data = tables[name]
            if name.endswith("_Qlookup"):
                # The frozen source already holds 8/10/12-bit banks in order.
                assert len(data) == 768 and data[256] == 4
            out.extend(data)
            if name.startswith('Scan'):
                mark('Inv_'+name,len(out))
                out.extend(data.index(i) for i in range(len(data)))
                ranks = ','.join(str(data.index(i)) for i in range(len(data)))
                print(f'const uint RANK_{name[5:]}[{len(data)}]=uint[]({ranks});', file=g)
        for n in (4,8,16,32):
            key=f'Sm_Weights_Tx_{n}x{n}'
            mark(key,len(out))
            out.extend(tables[key])
        taps = [
            0,0,128,0,0,0,   2,-10,122,18,-4,0, 2,-14,110,38,-10,2, 2,-16,94,58,-12,2,
            2,-14,76,76,-14,2, 2,-12,58,94,-16,2, 2,-10,38,110,-14,2, 0,-4,18,122,-10,2,
            0,0,128,0,0,0,   0,-8,122,18,-4,0, 0,-12,110,38,-8,0, 0,-14,94,58,-10,0,
            0,-12,76,76,-12,0, 0,-10,58,94,-14,0, 0,-8,38,110,-12,0, 0,-4,18,122,-8,0
        ]
        print('const int RegularTaps[96]=int[]('+','.join(map(str,taps))+');', file=g)
        # Compress the 16 phases into signed bytes (all taps are even).
        # Use scalar bitfields to avoid dynamic private array indexing.
        print('int tap(int phase,int k){', file=g)
        for k in range(6):
            print(f'if(k=={k}){{', file=g)
            words = [sum(((taps[6*(i+j)+k]//2)&255) << (8*j) for j in range(4)) for i in range(0,16,4)]
            a,b,c,d = [f'{word}u' for word in words]
            print(f'uint v=phase<8?(phase<4?{a}:{b}):(phase<12?{c}:{d});', file=g)
            print('return 2*bitfieldExtract(int(v),8*(phase&3),8);}', file=g)
        print('return 0;}', file=g)
        # Phase 11: EIGHTTAP_SHARP at the even phases, all eight taps, halved.
        sharp = [
            0,0,0,128,0,0,0,0,   -2,6,-12,124,16,-6,4,-2,   -4,10,-22,116,38,-14,6,-2,   -4,10,-24,100,60,-20,8,-2,
            -4,12,-24,80,80,-24,12,-4,   -2,8,-20,60,100,-24,10,-4,   -2,6,-14,38,116,-22,10,-4,   -2,4,-6,16,124,-12,6,-2]
        print('uvec2 sharpTaps(int phase){', file=g)
        for i in range(8):
            row = sharp[8*i:8*i+8]
            assert sum(row) == 128 and not any(v % 2 for v in row)
            lo, hi = [sum(((v//2) & 255) << (8*j) for j, v in enumerate(row[k:k+4])) for k in (0, 4)]
            print(f'if(phase=={i})return uvec2({lo}u,{hi}u);', file=g)
        print('return uvec2(0);}', file=g)
        # Phase 11: EIGHTTAP_SMOOTH at even phases (doubled 6-bit AV1 table);
        # phases 8..15 are the width <= 4 variants.
        smooth = [
            0,0,0,128,0,0,0,0,   0,0,26,62,36,4,0,0,   0,0,20,60,42,6,0,0,   0,0,16,56,46,10,0,0,
            0,-2,14,52,52,14,-2,0,  0,0,10,46,56,16,0,0,  0,0,6,42,60,20,0,0,  0,0,4,36,62,26,0,0,
            0,0,0,128,0,0,0,0,   0,0,26,62,36,4,0,0,   0,0,20,60,42,6,0,0,   0,0,16,56,46,10,0,0,
            0,0,12,52,52,12,0,0,  0,0,10,46,56,16,0,0,  0,0,6,42,60,20,0,0,  0,0,4,36,62,26,0,0]
        print('uvec2 smoothTaps(int phase){', file=g)
        for i in range(16):
            row = smooth[8*i:8*i+8]
            assert sum(row) == 128 and not any(v % 2 for v in row)
            lo, hi = [sum(((v//2) & 255) << (8*j) for j, v in enumerate(row[k:k+4])) for k in (0, 4)]
            print(f'if(phase=={i})return uvec2({lo}u,{hi}u);', file=g)
        print('return uvec2(0);}', file=g)
        mark('Init', len(out))
        for q in range(4):
            bank = []
            masks = []
            def add(name, n, count, stride=0, rows=None):
                if not q:
                    mark(name, len(bank))
                for j in (range(count) if rows is None else rows):
                    assert 0 <= j < count
                    start = stride*q + j*(n+1)
                    values = tables[name][start:start+n+1]
                    assert values[-2:] == [32768, 0], (name, values)
                    pack(values[:-2])
            def pack(values):
                v = values + [0, 0]
                # AV1 resets adaptation counts when loading a primary reference.
                masks.extend([0xffffffff]*(len(values)//2))
                masks.append(65535 if len(values)%2 else 0)
                bank.extend(v[i] | v[i+1] << 16 for i in range(0, len(values)+1, 2))
            add('Partition_W8', 4, 4)
            for w in (16, 32, 64):
                add(f'Partition_W{w}', 10, 4)
            add('Skip', 2, 3)
            # Emit DC, V, H, SMOOTH, SMOOTH_V, SMOOTH_H, PAETH. Luma has
            # sizes 8..32, chroma 4..16, hence groups 1..6.
            modes = [0,1,2,9,10,11,12]
            add('Uv_Mode_Cfl_Allowed', 14, 13, rows=modes)
            add('Angle_Delta', 7, 2)
            if not q:
                mark('YMode', len(bank))
            for row in [
                [18673,19845,22631,23318,23950,24649,25527,27364,28152,29701,29984,30852],
                [19770,20979,23396,23939,24241,24654,25136,27073,27830,29360,29730,30659]]:
                pack(row)
            add('Intra_Tx_Type_Set2', 5, 39, rows=[13*s+m for s in (1,2) for m in modes])
            add('Intra_Tx_Type_Set1', 7, 26, rows=[13+m for m in modes])
            # SVT default_inter_ext_tx_cdf and default_inter_compound_mode_cdf.
            if not q: mark('Inter8',len(bank))
            pack([1645,2573,4778,5711,7807,8622,10522,15357,17674,20408,22517,25010,27116,28856,30749])
            if not q: mark('Inter16',len(bank))
            pack([770,2421,5225,12907,15819,18927,21561,24089,26595,28526,30529])
            if not q: mark('CompoundMode',len(bank))
            for row in [
                    [7760,13823,15808,17641,19156,20666,26891],
                    [10730,19452,21145,22749,24039,25131,28724],
                    [10664,20221,21588,22906,24295,25387,28436],
                    [13298,16984,20471,24182,25067,25736,26422],
                    [18904,23325,25242,27432,27898,28258,30758],
                    [10725,17454,20124,22820,24195,25168,26046],
                    [17125,24273,25814,27492,28214,28704,30592],
                    [13046,23214,24505,25942,27435,28442,29330]]:
                pack(row)
            add('Txb_Skip', 2, 52, 195)
            for sz, n in [(16, 5), (64, 7), (256, 9)]:
                add(f'Eob_Pt_{sz}', n, 4, 4*(n+1))
            add('Eob_Pt_1024', 11, 2, 24, [0,1] if ext else [0])
            if ext:
                for sz, n in [(32,6), (128,8), (512,10)]:
                    count = 2 if sz == 512 else 4
                    add(f'Eob_Pt_{sz}', n, count, count*(n+1), [count//2])

            add('Dc_Sign', 2, 6, 18)
            add('Coeff_Base_Eob', 3, 32, 160, range(4,32 if ext else 28))
            add('Coeff_Br', 4, 168, 1050, range(21,168 if ext else 147))
            contexts = range(26) if ext else [*range(11), *range(21,26)]
            add('Coeff_Base', 4, 336, 2100, [42*i+c for i in range(1,8 if ext else 7) for c in contexts])
            add('Eob_Extra', 2, 72, 270, range(9,72 if ext else 63))
            # SVT cabac_context_model.c, forward single references, reduced tx set.
            for name, vals in [
                    ('CompMode',[26828,24035,12031,10640,2901]),
                    ('CompRefType',[1198,2070,9166,7499,22475]),
                    ('UniCompRef',[5284,3865,3128,23152,14173,15270,31774,25120,26710]),
                    ('InterTx', [16384,4167,1998,748]), ('IsInter', [806,16662,20186,26538]),
                    ('SingleRef', [16973,29744,19647,31194,24773,31895,4236,904,11014]),
                    ('NewMv', [24035,16630,15339,8386,12222,4676]), ('ZeroMv', [2175]),
                    ('RefMv', [23974,24188,17848,28622,24312,19923]),
                    ('Drl', [13104,24560,18945])]:
                if not q:
                    mark(name, len(bank))
                for x in vals:
                    pack([x])
            # Phase 11 switchable interp filter contexts: four single-reference
            # then four compound (SVT default_switchable_interp_cdf).
            if not q:
                mark('InterpFilter', len(bank))
            for row in [[31935,32720],[5568,32719],[422,2938],[28244,32608],
                        [31206,31953],[4862,32121],[770,1152],[20889,25637]]:
                pack(row)
            if not q:
                mark('MvJoint', len(bank))
            pack([4096,11264,19328])
            for axis in range(2):
                if not q:
                    mark('MvAxis'+str(axis), len(bank))
                pack([28672,30976,31858,32320,32551,32656,32740,32757,32762,32767])
                pack([16384,24576,26624])
                pack([12288,21248,24128])
                pack([8192,17408,21248])
                for v in [128,216,136,140,148,160,176,192,224,234,234,240]:
                    pack([128*v])
            if not q:
                mark('DeltaQ',len(bank))
            pack([28160,32120,32677])
            if not q:
                mark('InitSize', len(bank))
            # Only keyframes use this mode bank. P-frame intra transforms
            # still adapt Intra_Tx_Type_Set2, so keep that in the active bank.
            active = len(bank)
            add('Intra_Frame_Y_Mode', 13, 25)
            if not q:
                mark('InitStride', len(bank))
            assert len(bank) <= 2048
            out.extend(bank)
        assert len(masks)==len(bank)
        mark('CountMasks',len(out))
        out.extend(masks)
        out.append(active)  # host LDS specialization
    assert len(out) < 32768
    (target / f'av1_tables_v2{suffix}.bin').write_bytes(struct.pack(f'<{len(out)}I', *out))
    if ext:
        check_call(['glslc','--target-env=vulkan1.1','-Ibuild','-O','-DSOLO_EXT_FMT','src/solo_v2.comp','-o','build/solo_v2_ext.spv'])
        check_call(['spirv-val','--target-env','vulkan1.1','build/solo_v2_ext.spv'])
        return
    check_call(['glslc','--target-env=vulkan1.1','-Ibuild','-O','src/solo_v2.comp','-o','build/solo_v2.spv'])
    check_call(['spirv-val','--target-env','vulkan1.1','build/solo_v2.spv'])
    # Same shader with packed integer dot products for Vulkan 1.3 devices.
    check_call(['glslc','--target-env=vulkan1.3','-Ibuild','-O','-DSOLO_DP4A','src/solo_v2.comp','-o','build/solo_v2_dp4a.spv'])
    check_call(['spirv-val','--target-env','vulkan1.3','build/solo_v2_dp4a.spv'])

    build(tables, target, True)

if __name__ == '__main__':
    from solo_table_inputs import load_tables
    target = Path('build')
    target.mkdir(exist_ok=True)
    build(load_tables(), target)
