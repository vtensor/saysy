"""Draws the README banner: Saysy's two-wave mark stretched across a wide graphite card, no text.
Usage: python make_banner.py <out.svg>"""
import math,sys
def f(v): return f"{v:.1f}".rstrip('0').rstrip('.')
def wave(x0,x1,yc,amp,freq,phase,maxw,n=320):
    up=[];lo=[]
    for i in range(n+1):
        u=i/n;x=x0+(x1-x0)*u
        y=yc+math.sin(math.pi*u)*amp*math.sin(2*math.pi*freq*u+phase)
        w=maxw/2*(math.sin(math.pi*u)**0.8)
        up.append((x,y-w));lo.append((x,y+w))
    return "M"+" L".join(f"{f(a)} {f(b)}" for a,b in up+lo[::-1])+"Z"
W,H=1280,400
x0,x1=W*0.12,W*0.88
out=[f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">',
'<defs>',
'<linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2a2a2d"/><stop offset="1" stop-color="#121213"/></linearGradient>',
'<radialGradient id="glow" cx="0.5" cy="0.5" r="0.5"><stop offset="0" stop-color="#8fa89a" stop-opacity="0.16"/><stop offset="1" stop-color="#8fa89a" stop-opacity="0"/></radialGradient>',
'<linearGradient id="rim" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="0.14"/><stop offset="1" stop-color="#fff" stop-opacity="0.03"/></linearGradient>',
'<linearGradient id="w2" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#8fa89a"/><stop offset="1" stop-color="#b8a98a"/></linearGradient>',
'</defs>',
f'<rect width="{W}" height="{H}" rx="28" fill="url(#g)"/>',
f'<ellipse cx="{W/2}" cy="{H/2}" rx="{W*0.42}" ry="{H*0.55}" fill="url(#glow)"/>',
f'<rect x="0.75" y="0.75" width="{W-1.5}" height="{H-1.5}" rx="27.25" fill="none" stroke="url(#rim)" stroke-width="1.5"/>',
f'<path d="{wave(x0,x1,H/2,H*0.2,2.2,1.3,H*0.04)}" fill="url(#w2)" fill-opacity="0.85"/>',
f'<path d="{wave(x0,x1,H/2,H*0.23,1.5,0.0,H*0.06)}" fill="#f5f5f7"/>',
'</svg>']
open(sys.argv[1],'w').write('\n'.join(out)+'\n')
