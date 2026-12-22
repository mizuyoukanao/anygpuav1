"""Prepare the exact same 600-frame cycle for timed input and CPU replay."""
import json,subprocess as sp,uuid
from pathlib import Path
from solo_common import sha,save

scale720='scale=1280:720:flags=lanczos:in_range=tv:out_range=tv'

def source(clip,height):
    if height not in (720,1080):raise ValueError('unsupported input size')
    src=Path('build/real')/(clip+'.yuv')
    meta=json.loads(src.with_suffix('.json').read_text())
    if (sha(src)!=meta['raw_sha256'] or src.stat().st_size!=1920*1080*3//2*600 or
            meta['frames']!=600 or meta['id']!=clip):
        raise RuntimeError('clip changed or not a 600-frame input')
    if height==1080:return src,meta,meta['raw_sha256']
    folder=Path('build/real/rtc720')
    folder.mkdir(exist_ok=True)
    cached=folder/(meta['raw_sha256']+'.yuv')
    info=cached.with_suffix('.json')
    if cached.exists() and info.exists():
        d=json.loads(info.read_text())
        if d['scale']==scale720 and d['parent']==meta['raw_sha256'] and sha(cached)==d['sha256']:
            return cached,meta,d['sha256']
    temp=folder/(uuid.uuid4().hex+'.yuv')
    try:
        sp.run(['ffmpeg','-v','error','-nostdin','-xerror','-f','rawvideo','-pix_fmt','yuv420p',
                '-s','1920x1080','-framerate','60','-i',src,'-vf',scale720,
                '-frames:v','600','-f','rawvideo','-n',temp],check=True)
        if temp.stat().st_size!=1280*720*3//2*600:raise ValueError('short scaled input')
        digest=sha(temp)
        temp.replace(cached)
        save(info,dict(parent=meta['raw_sha256'],scale=scale720,sha256=digest))
    finally:
        temp.unlink(missing_ok=True)
    return cached,meta,digest
