"""PID memory counters and optional device-wide DRM VRAM. Absent counters stay missing."""
import ctypes as c,os
from pathlib import Path


def linux_monitor(pid,stop,samples):
    status=Path('/proc')/str(pid)/'status'
    cards=list(Path('/sys/class/drm').glob('card[0-9]*/device/mem_info_vram_used'))
    while not stop.is_set():
        try:
            rows=status.read_text().splitlines()
        except OSError:
            return
        sample={}
        for row in rows:
            key,_,value=row.partition(':')
            if key in ('VmRSS','VmHWM'):
                sample[key]=int(value.split()[0])*1024
        for path in cards:
            try:
                sample[path.parents[1].name+'_device_vram_used']=int(path.read_text())
            except (OSError,ValueError):
                pass
        if sample:samples.append(sample)
        stop.wait(.5)


class Value(c.Structure):
    _fields_=[('status',c.c_uint32),('value',c.c_int64)]
class Item(c.Structure):
    _fields_=[('name',c.c_wchar_p),('data',Value)]
def monitor(pid,stop,samples):
    if os.name!='nt':return linux_monitor(pid,stop,samples)
    pdh=c.windll.pdh
    query=c.c_void_p()
    if pdh.PdhOpenQueryW(None,0,c.byref(query)):return
    counters={}
    try:
        for key in ('Dedicated Usage','Shared Usage','Total Committed'):
            ptr=c.c_void_p()
            if not pdh.PdhAddEnglishCounterW(query,r'\GPU Process Memory(*)'+'\\'+key,0,c.byref(ptr)):
                counters[key]=ptr
        while not stop.wait(.5):
            if pdh.PdhCollectQueryData(query):continue
            sample={}
            for key,ptr in counters.items():
                size,n=c.c_uint32(),c.c_uint32()
                pdh.PdhGetFormattedCounterArrayW(ptr,1024,c.byref(size),c.byref(n),None)
                if not size.value:continue
                buf=c.create_string_buffer(size.value)
                if pdh.PdhGetFormattedCounterArrayW(ptr,1024,c.byref(size),c.byref(n),buf):continue
                v=c.cast(buf,c.POINTER(Item))
                matches=[v[i].data.value for i in range(n.value) if v[i].data.status in (0,1) and v[i].name.startswith('pid_%d_'%pid)]
                if matches:sample[key]=sum(matches)
            if sample:samples.append(sample)
    finally:pdh.PdhCloseQuery(query)
