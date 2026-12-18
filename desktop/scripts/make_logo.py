"""Draws the README logo: the Saysy app icon alone, as SVG, with a soft shadow on a clear background.
Usage: python make_logo.py <out.svg>"""
import math,sys
def f(v): return f"{v:.1f}".rstrip('0').rstrip('.')
def wave(x0,x1,yc,amp,freq,phase,maxw,n=200):
    up=[];lo=[]
    for i in range(n+1):
        u=i/n;x=x0+(x1-x0)*u
        y=yc+math.sin(math.pi*u)*amp*math.sin(2*math.pi*freq*u+phase)
        w=maxw/2*(math.sin(math.pi*u)**0.8)
        up.append((x,y-w));lo.append((x,y+w))
    return "M"+" L".join(f"{f(a)} {f(b)}" for a,b in up+lo[::-1])+"Z"
V=400; S=280; o=(V-S)/2; r=S*0.225; m=0.14
out=[f'<svg xmlns="http://www.w3.org/2000/svg" width="{V}" height="{V}" viewBox="0 0 {V} {V}">',
'<defs>',
'<linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2b2b2e"/><stop offset="1" stop-color="#0f0f10"/></linearGradient>',
'<linearGradient id="rim" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="0.16"/><stop offset="0.5" stop-color="#fff" stop-opacity="0.03"/><stop offset="1" stop-color="#fff" stop-opacity="0.06"/></linearGradient>',
'<filter id="s" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="16"/></filter>',
'</defs>',
f'<rect x="{f(o+8)}" y="{f(o+22)}" width="{f(S-16)}" height="{f(S-16)}" rx="{f(r)}" fill="#000" fill-opacity="0.28" filter="url(#s)"/>',
f'<rect x="{f(o)}" y="{f(o)}" width="{S}" height="{S}" rx="{f(r)}" fill="url(#g)"/>',
f'<rect x="{f(o+0.75)}" y="{f(o+0.75)}" width="{f(S-1.5)}" height="{f(S-1.5)}" rx="{f(r-0.75)}" fill="none" stroke="url(#rim)" stroke-width="1.5"/>']
for fr,ph,mw,a in [(1.5,0.0,0.075,1.0),(2.2,1.3,0.05,0.6)]:
    out.append(f'<path d="{wave(o+S*m,o+S*(1-m),V/2,S*0.2,fr,ph,S*mw)}" fill="#fff" fill-opacity="{a}"/>')
out.append('</svg>')
open(sys.argv[1],'w').write('\n'.join(out)+'\n')
