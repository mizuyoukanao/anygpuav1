"""Bundle and check just the Windows Vulkan CLI and its data. No footage or external codec."""
from pathlib import Path
import os,hashlib,zipfile,subprocess as sp,tempfile,json,sys
from solo_common import sha

def main():
    inputs=['build/solo.exe','build/solo.spv','build/av1_tables.bin',
            'build/solo_v2.spv','build/solo_v2_dp4a.spv','build/av1_tables_v2.bin','docs/solo.md','docs/solo-notices.md','models/solo-v2-jev.json','models/solo-v2-jev-v2.json','docs/solo-v2-jev.md','docs/solo-linux.md']
    digest={k:sha(Path(k)) for k in inputs}
    tag=hashlib.sha256(json.dumps(digest,sort_keys=True).encode()).hexdigest()[:12]
    folder=Path('reports')
    folder.mkdir(exist_ok=True)
    dest=folder/f'Solo-Windows-x64-{tag}.zip'
    if not dest.exists():
        with zipfile.ZipFile(dest,'x',compression=zipfile.ZIP_DEFLATED) as z:
            for path in inputs:z.write(path,path)
            z.writestr('manifest.json',json.dumps(digest,indent=2))
    with tempfile.TemporaryDirectory(dir='build') as tmp:
        root=Path(tmp)
        with zipfile.ZipFile(dest) as z:
            if sorted(z.namelist())!=sorted(inputs+['manifest.json']):raise ValueError('unexpected files')
            if json.loads(z.read('manifest.json'))!=digest:raise ValueError('manifest')
            for k in inputs:
                if hashlib.sha256(z.read(k)).hexdigest()!=digest[k]:raise ValueError(k)
                z.extract(k,root)
        if len(sys.argv)>1:
            ref=Path(sys.argv[1])/'solo.json'
            settings=json.loads(ref.read_text())['settings']
            if settings['height']!=1080 or settings['clip'] not in ('captureA','captureB'):raise ValueError('expected 1080p real input')
            env=dict(os.environ,SOLO_FLAGS=str(settings.get('flags',0)),SOLO_KBPS=str(settings.get('kbps',0)))
            env.pop("SOLO_DIR",None)
            work=root/'verify'
            work.mkdir()
            for device in settings['devices']:
                sp.run([str((root/'build/solo.exe').resolve()),str((Path('build/real')/(settings['clip']+'.yuv')).resolve()),
                        'example.ivf','1920','1080',str(settings['frames']),str(device),str(settings['q']),'stats',
                        str(settings['limit']),'0',str(settings['gop']),str(settings['zone'])],cwd=work,env=env,check=True)
                actual=sha(work/'example.ivf')
                if actual!=json.loads(ref.read_text())['ivf_sha256']:raise ValueError('packaged stream')
                print(settings['clip'],settings['frames'],settings['flags'],device,actual)
            print('packaged file CLI verified on devices',settings['devices'])
    print(dest,sha(dest),dest.stat().st_size)
if __name__=='__main__':main()
