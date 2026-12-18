"""Draws the README banner as SVG (text turned into outlines, so it looks the same everywhere).
Needs fonttools and the Inter font. Output: .github/assets/banner.svg Usage: python make_banner.py <out.svg>"""
import math,os,sys
from fontTools.ttLib import TTFont
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
FONTS=os.environ.get("INTER_DIR","/usr/share/fonts/opentype/inter")
W,H=1280,440
def f(v): return f"{v:.1f}".rstrip('0').rstrip('.')
def text_path(fontfile,text,size,x,y):
    font=TTFont(fontfile); gs=font.getGlyphSet(); cmap=font.getBestCmap(); upm=font['head'].unitsPerEm
    sc=size/upm; pen=SVGPathPen(gs,ntos=f); cx=0
    for ch in text:
        g=cmap[ord(ch)]
        gs[g].draw(TransformPen(pen,(sc,0,0,-sc,x+cx,y)))
        cx+=gs[g].width*sc
    return pen.getCommands()
def wave(x0,x1,yc,amp,freq,phase,maxw,shape,n=240):
    up=[];lo=[]
    for i in range(n+1):
        u=i/n;x=x0+(x1-x0)*u
        y=yc+shape(u)*amp*math.sin(2*math.pi*freq*u+phase)
        w=maxw/2*(0.35+0.65*math.sin(math.pi*u)**0.8) if shape is not None and shape(0.0)>0 else maxw/2*(math.sin(math.pi*u)**0.8)
        up.append((x,y-w));lo.append((x,y+w))
    pts=up+lo[::-1]
    return "M"+" L".join(f"{f(a)} {f(b)}" for a,b in pts)+"Z"
bg_shape=lambda u:0.55+0.45*math.sin(math.pi*u)
icon_shape=lambda u:math.sin(math.pi*u)
out=[f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">',
'<defs>',
'<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#242427"/><stop offset="1" stop-color="#0c0c0d"/></linearGradient>',
'<linearGradient id="ic" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2b2b2e"/><stop offset="1" stop-color="#0f0f10"/></linearGradient>',
'<filter id="sh" x="-40%" y="-40%" width="180%" height="180%"><feGaussianBlur stdDeviation="14"/></filter>',
'<clipPath id="card"><rect width="1280" height="440" rx="24"/></clipPath>',
'</defs>',
'<g clip-path="url(#card)">',
f'<rect width="{W}" height="{H}" fill="url(#bg)"/>']
for y0,amp,fr,ph,w,a in [(385,22,1.3,0.4,4,0.09),(395,17,1.9,2.0,3,0.06),(380,14,2.6,4.1,2,0.04)]:
    out.append(f'<path d="{wave(-20,W+20,y0,amp,fr,ph,w,bg_shape)}" fill="#fff" fill-opacity="{a}"/>')
ix,iy,S=150,105,180
out.append(f'<rect x="{ix}" y="{iy+9}" width="{S}" height="{S}" rx="{S*0.225:.1f}" fill="#000" fill-opacity="0.6" filter="url(#sh)"/>')
out.append(f'<rect x="{ix}" y="{iy}" width="{S}" height="{S}" rx="{S*0.225:.1f}" fill="url(#ic)"/>')
m=0.14
for fr,ph,mw,a in [(1.5,0.0,0.075,1.0),(2.2,1.3,0.05,0.6)]:
    out.append(f'<path d="{wave(ix+S*m,ix+S*(1-m),iy+S/2,S*0.2,fr,ph,S*mw,icon_shape)}" fill="#fff" fill-opacity="{a}"/>')
tx=ix+S+55
out.append(f'<path d="{text_path(os.path.join(FONTS,"InterDisplay-SemiBold.otf"),"Saysy",110,tx,iy+105)}" fill="#f5f5f7"/>')
out.append(f'<path d="{text_path(os.path.join(FONTS,"Inter-Regular.otf"),"Talk anywhere. Saysy types for you.",31,tx+5,iy+157)}" fill="#a0a0a6"/>')
out.append('</g></svg>')
open(sys.argv[1],'w').write('\n'.join(out)+'\n')
