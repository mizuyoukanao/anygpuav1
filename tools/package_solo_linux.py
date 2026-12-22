"""Build and verify a Linux Solo source kit with no external source checkouts."""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import zipfile

from solo_common import sha
from solo_table_inputs import load_tables
from solo_v2_tables import butterflies

TOOLS = """solo.cpp build_solo.sh solo_linux_test.sh solo_linux_test.py solo_common.py
check_solo_edges.py check_solo.py pace_solo.py solo_memory.py pattern.py solo_trace.py
solo_tables.py solo_table_inputs.py solo_v2_tables.py train_solo.py train_solo_v2.py train_jev7b.py live_input.py""".split()
ASSETS = ['build/'+name for name in ('solo.spv','solo_v2.spv','solo_v2_dp4a.spv','av1_tables.bin','av1_tables_v2.bin')]
DOCS = ['docs/'+name+'.md' for name in ('solo','solo-linux','solo-v2-jev','solo-notices')]


def bundle():
    files = [Path('tools')/name for name in TOOLS]
    files.extend(map(Path, ASSETS+DOCS))
    files.extend(Path('src').glob('solo*'))
    files.extend(Path('models').glob('solo*.json'))
    content = {path.as_posix():path.read_bytes() for path in files}
    # Freeze the same data consumed by both generators, including SVT schedules.
    code = io.StringIO()
    butterflies(code)
    content['tools/solo_butterflies.glsl'] = code.getvalue().encode()
    content['tools/solo_tables.json'] = json.dumps(load_tables(), separators=(',',':')).encode()
    digest = {k:hashlib.sha256(v).hexdigest() for k,v in content.items()}
    manifest = json.dumps(digest, sort_keys=True, indent=2).encode()
    content['manifest.json'] = manifest
    tag = hashlib.sha256(manifest).hexdigest()[:12]
    dest = Path('reports')/f'Solo-Linux-x64-{tag}.zip'
    dest.parent.mkdir(exist_ok=True)
    with zipfile.ZipFile(dest, 'w', compression=zipfile.ZIP_DEFLATED) as z:
        for name in sorted(content):
            entry = zipfile.ZipInfo(name)
            entry.create_system = 3
            entry.external_attr = (0o100755 if name.endswith('.sh') else 0o100644) << 16
            z.writestr(entry, content[name], compress_type=zipfile.ZIP_DEFLATED)
    return dest, digest


def verify(dest, digest, root):
    bash = os.environ.get('BASH_EXE','bash')
    if os.name == 'nt' and 'BASH_EXE' not in os.environ and Path('C:/msys64/usr/bin/bash.exe').exists():
        bash = 'C:/msys64/usr/bin/bash.exe'
    with zipfile.ZipFile(dest) as z:
        if sorted(z.namelist()) != sorted([*digest,'manifest.json']):
            raise ValueError('unexpected file list')
        z.extractall(root)
        if json.loads((root/'manifest.json').read_bytes()) != digest:
            raise ValueError('manifest mismatch')
        for name,expected in digest.items():
            path = root/name
            if sha(path) != expected:
                raise ValueError(name)
            if name.endswith('.sh'):
                if b'\r' in path.read_bytes() or (z.getinfo(name).external_attr >> 16) != 0o100755:
                    raise ValueError('expected LF and mode 0755 for '+name)
                sp.run([bash,'-n',name], cwd=root, check=True)
    isolated = [sys.executable,'-I','-B','-c']
    bootstrap = "import sys; sys.path.insert(0,'tools'); "
    sp.run(isolated+[bootstrap+"""
import solo_common, check_solo_edges, check_solo, pattern, solo_memory, pace_solo, solo_trace, solo_linux_test
from pathlib import Path
for module in (solo_common, check_solo_edges, check_solo, pattern, solo_memory, pace_solo, solo_trace, solo_linux_test):
    if Path(module.__file__).resolve().parent != Path('tools').resolve():
        raise RuntimeError(module.__file__)
if {'av1bench', 'integrate', 'solo_phase6'} & set(sys.modules):
    raise RuntimeError('repository-only imports')
"""], cwd=root, check=True)
    if '--verify-rebuild' in sys.argv:
        for name in ASSETS:
            (root/name).unlink()
        for script,args in [('solo_tables.py',['--v1-only']),('solo_v2_tables.py',[])]:
            sp.run(isolated+[bootstrap+"import runpy; runpy.run_path(sys.argv[1],run_name='__main__')",
                             'tools/'+script,*args], cwd=root, check=True)
        for name in ASSETS:
            if sha(root/name) != digest[name]:
                raise ValueError('rebuilt asset differs: '+name)
        print('Rebuilt and matched all four assets without deps/')
    print('Verified',len(digest),'files, SHA-256, shell syntax, LF, permissions and isolated imports')


if __name__ == '__main__':
    dest,digest = bundle()
    with tempfile.TemporaryDirectory() as tmp:
        verify(dest,digest,Path(tmp))
    print(dest,sha(dest),dest.stat().st_size)
