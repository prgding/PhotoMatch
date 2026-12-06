#!/usr/bin/env python3
"""Generate synthetic scenes only; never accesses a user's photo library."""
from pathlib import Path
import math, sys
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

root = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).parent / "fixtures")
photos = root / "photos"
photos.mkdir(exist_ok=True, parents=True)
try:
    BICUBIC = Image.Resampling.BICUBIC
except AttributeError:
    BICUBIC = Image.BICUBIC

def sky(seed, w=1100, h=780):
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:h, 0:w].astype(np.float32)
    t = y/h
    # Blue gradient with subtle chroma variation.
    rgb=np.empty((h,w,3),dtype=np.float32)
    rgb[:,:,0]=39+69*t+rng.uniform(-10,10)
    rgb[:,:,1]=104+59*t+rng.uniform(-9,9)
    rgb[:,:,2]=173+49*t+rng.uniform(-7,7)
    cloud=np.zeros((h,w),dtype=np.float32)
    for _ in range(9):
        cx=rng.uniform(-.3,1.3)*w; cy=rng.uniform(0,.9)*h
        ang=rng.uniform(-.75,.35)
        c,s=math.cos(ang),math.sin(ang)
        dx=x-cx; dy=y-cy
        u=c*dx+s*dy; v=-s*dx+c*dy
        base=np.exp(-((u/(rng.uniform(.12,.55)*w))**2+(v/(rng.uniform(.012,.065)*h)+.2*np.sin(u*.035))**2))
        cloud += rng.uniform(.20,.66)*base
    cloud=np.clip(cloud,0,.95)
    texture=rng.normal(0,1.5, (h,w)).astype(np.float32)
    rgb=rgb*(1-cloud[:,:,None])+np.array([224,235,247])*cloud[:,:,None]+texture[:,:,None]
    image=Image.fromarray(np.uint8(np.clip(rgb,0,255)),"RGB")
    draw=ImageDraw.Draw(image)
    # Roadside lights and geometric buildings provide local detail.
    height=rng.integers(int(.42*h),int(.84*h))
    lx=int(rng.uniform(.08,.85)*w)
    top=h-height
    draw.line([(lx+int(.025*w),h),(lx,top)],fill=(52,58,62),width=max(2,int(w*.0035)))
    draw.line([(lx,top),(lx+int(.04*w),top+4)],fill=(42,48,52),width=4)
    draw.ellipse((lx+int(.035*w),top-2,lx+int(.051*w),top+9),fill=(44,48,50))
    bx=int(rng.uniform(.48,.85)*w); by=int(rng.uniform(.78,.95)*h)
    draw.rectangle((bx,by,w,h),fill=(187,178,170))
    for yy in range(by+10,h,19):
        for xx in range(bx+5,w,21):
            draw.rectangle((xx,yy,xx+12,yy+11),fill=(39,54,73))
    return image
def geometric(seed,w,h):
    rng=np.random.default_rng(seed)
    base=Image.new("RGB",(w,h),tuple(rng.integers(35,220,3)))
    draw=ImageDraw.Draw(base)
    for _ in range(37):
        x,y=int(rng.uniform(0,w)),int(rng.uniform(0,h))
        sx,sy=int(rng.uniform(12,w*.35)),int(rng.uniform(12,h*.35))
        color=tuple(rng.integers(0,255,3))
        if rng.random()>.5:
            draw.ellipse((x,y,x+sx,y+sy),fill=color)
        else:
            draw.rectangle((x,y,x+sx,y+sy),fill=color)
    return base

count=int(sys.argv[2]) if len(sys.argv)>2 else 80
for n in range(count):
    if n%4!=3:
        w,h=[(1000,750),(750,1000),(1200,800),(950,950)][n%4]
        im=sky(n,w,h)
    else:
        im=geometric(n,1000,750)
    im.save(photos/f"decoy_{n:03d}.jpg",quality=88)

source=sky(913,1280,920)
source.save(photos/"target_sky.jpg",quality=94)
# Off-centre avatar crop, with low resolution and JPEG compression.
box=(418,122,960,664)
query=source.crop(box).resize((148,148),BICUBIC)
query.save(root/"reference_crop.jpg",quality=42)
# Avatar rounded corners, white background.
mask=Image.new("L",query.size,0)
ImageDraw.Draw(mask).rounded_rectangle((0,0,147,147),radius=24,fill=255)
avatar=Image.new("RGB",query.size,"white")
avatar.paste(query, (0,0),mask)
avatar.save(root/"reference_rounded.jpg",quality=48)
# Smaller crop from a portrait, as a difficult case.
portrait=sky(1913,900,1300)
portrait.save(photos/"target_portrait.jpg",quality=94)
portrait.crop((490,410,708,628)).resize((126,126),BICUBIC).save(root/"reference_small.jpg",quality=55)
# Direct full-image scaled, compressed landscape.
full=geometric(1223,1400,900)
full.save(photos/"target_full.png")
full.resize((205,132),BICUBIC).save(root/"reference_full.jpg",quality=38)
# Asymmetric sharp image to check y coordinates.
asym=geometric(555,1150,1500)
draw=ImageDraw.Draw(asym)
draw.rectangle((0,0,1150,350),fill="red")
draw.rectangle((0,1150,1150,1500),fill="blue")
asym.save(photos/"target_asym.png")
asym.crop((220,110,780,670)).resize((170,170),BICUBIC).save(root/"reference_asym.jpg",quality=50)
print(root)
