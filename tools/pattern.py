"""固定乱数の Y4M。8/10 bit, limited-range BT.709 用の合成画素。"""
from pathlib import Path
import numpy as np

def generate(path, width=1920, height=1080, frames=120, depth=8, seed=719, raw_yuv=False):
    if width % 2 or height % 2 or min(width,height)<64 or frames<1 or depth not in (8,10):
        raise ValueError("4:2:0 用の偶数寸法と 8/10 bit を指定してください")
    rng=np.random.default_rng(seed)
    y,x=np.ogrid[:height,:width]
    texture=((x*3+y*2+(x//31^y//19)*29)%174+35).astype('uint8')
    noise=rng.integers(-14,15,(height,width),dtype=np.int16)
    def plane(a):
        if depth==10:
            a=a.astype('<u2')*4
        f.write(a.tobytes())
    with Path(path).open('wb') as f:
        chroma='420jpeg' if depth==8 else '420p10'
        if not raw_yuv:f.write(f'YUV4MPEG2 W{width} H{height} F60:1 Ip A1:1 C{chroma} XCOLORRANGE=LIMITED\n'.encode())
        for i in range(frames):
            t=max(0,i-frames//5)
            a=np.roll(texture,(t,3*t),axis=(0,1))
            if i>=frames*2//3:
                a=(235-a.astype(np.int16)+np.roll(noise,i,axis=0)).clip(16,235).astype('uint8')
            left=13*t%(width-51)
            a[height//3:height//2,left:left+50]=220
            a[::97,:]=16
            for k in range(5):
                j=width//4+k*width//12
                a[-41:-15,j:j+2]=235
                a[-41:-15:12,j:j+17]=235
                a[-41:-15,j+15:j+17]=235
            if not raw_yuv:f.write(b'FRAME\n')
            plane(a)
            plane((96+((x[:,::2]+t)//32%64)+y[::2,:]*0).astype('uint8'))
            plane((96+((y[::2,:]+t)//16%64)+x[:,::2]*0).astype('uint8'))

def motion(path,width,height,frames,depth,seed=9007):
    """Independent stress clip with low contrast fast motion, fine lines and grain."""
    if width%2 or height%2 or min(width,height)<128 or frames<1 or depth not in (8,10):
        raise ValueError('invalid 4:2:0 input')
    rng=np.random.default_rng(seed)
    scale=1<<(depth-8)
    dtype='<u2' if depth==10 else 'u1'
    y,x=np.ogrid[:height,:width]
    texture=rng.normal(0,1,(height,width))
    background=96+4*np.sin(x/9+y/11)+3*np.cos(x/13-y/7)+texture*2
    detail=np.clip(background+45*np.sin(x/5)+texture*14,16,235)
    with Path(path).open('wb') as f:
        chroma='420p10' if depth==10 else '420jpeg'
        f.write(f'YUV4MPEG2 W{width} H{height} F60:1 Ip A1:1 C{chroma} XCOLORRANGE=LIMITED\n'.encode())
        for t in range(frames):
            cut=t>=frames*2//3
            a=np.roll(detail if cut else background,(t*3,t*17),(0,1))
            left=(19*t)%(width-78)
            a[height//3:height//2,left:left+77]=185
            a[-47:-18,31:width-23:11]=230
            a[-47:-18:14,31:width-23]=230
            a[::63,::2]=34
            f.write(b'FRAME\n')
            f.write(np.rint((a+rng.normal(0,1.5 if cut else .45,a.shape))*scale).clip(16*scale,235*scale).astype(dtype).tobytes())
            u=108+12*np.sin((x[:,::2]-17*t)/14)+0*y[::2,:]
            v=139+15*np.cos((y[::2,:]-3*t)/7)+0*x[:,::2]
            for plane in (u,v):f.write(np.rint(plane*scale).astype(dtype).tobytes())

if __name__=='__main__':
    import argparse
    parser=argparse.ArgumentParser()
    parser.add_argument('--raw-yuv',metavar='OUTPUT',help='write headerless I420')
    parser.add_argument('--width',type=int,default=1920)
    parser.add_argument('--height',type=int,default=1080)
    parser.add_argument('--frames',type=int,default=120)
    args=parser.parse_args()
    if not args.raw_yuv:Path('build').mkdir(exist_ok=True)
    generate(args.raw_yuv or 'build/test.y4m',args.width,args.height,args.frames,raw_yuv=bool(args.raw_yuv))
