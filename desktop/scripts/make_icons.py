"""Draws Saysy's app and tray icons (graphite square, two white waves). Usage: python make_icons.py <out-dir>"""
import math,sys
from PIL import Image, ImageDraw
S=1024
def wave_poly(x0,x1,yc,amp,freq,phase,maxw,n=500):
    up=[];lo=[]
    for i in range(n+1):
        u=i/n;x=x0+(x1-x0)*u
        y=yc+math.sin(math.pi*u)*amp*math.sin(2*math.pi*freq*u+phase)
        w=maxw/2*(math.sin(math.pi*u)**0.8)
        up.append((x,y-w));lo.append((x,y+w))
    return up+lo[::-1]
def waves(size,col,second_alpha=0.75,margin=0.08,amp=0.26,w1=0.10,w2=0.07,bg=None):
    im=Image.new('RGBA',(S,S),(0,0,0,0))
    if bg:
        m=int(S*0.0); d=ImageDraw.Draw(im)
        # graphite rounded square, vertical gradient
        grad=Image.new('RGBA',(S,S))
        for y in range(S):
            t=y/S; c=tuple(int(a+(b-a)*t) for a,b in zip((0x2b,0x2b,0x2e),(0x0f,0x0f,0x10)))
            ImageDraw.Draw(grad).line([(0,y),(S,y)],fill=c+(255,))
        mask=Image.new('L',(S,S),0); ImageDraw.Draw(mask).rounded_rectangle((0,0,S-1,S-1),radius=int(S*0.225),fill=255)
        im.paste(grad,(0,0),mask)
    x0,x1=S*margin,S*(1-margin)
    for f,ph,mw,a in [(1.5,0.0,S*w1,1.0),(2.2,1.3,S*w2,second_alpha)]:
        lay=Image.new('RGBA',(S,S),(0,0,0,0))
        ImageDraw.Draw(lay).polygon(wave_poly(x0,x1,S/2,S*amp,f,ph,mw),fill=col+(int(255*a),))
        im=Image.alpha_composite(im,lay)
    return im.resize((size,size),Image.LANCZOS)
import os
out=sys.argv[1]
os.makedirs(out,exist_ok=True)
app=lambda n: waves(n,(255,255,255),0.6,margin=0.14,amp=0.2,w1=0.075,w2=0.05,bg=True)
for n,name in [(32,'32x32.png'),(128,'128x128.png'),(256,'128x128@2x.png'),(512,'icon.png')]:
    app(n).save(f'{out}/{name}')
app(256).save(f'{out}/icon.ico',sizes=[(16,16),(32,32),(48,48),(64,64),(128,128),(256,256)])
waves(64,(255,255,255),0.8,margin=0.04,amp=0.3,w1=0.13,w2=0.09).save(f'{out}/tray-on.png')
waves(64,(150,150,150),0.8,margin=0.04,amp=0.3,w1=0.13,w2=0.09).save(f'{out}/tray-off.png')
