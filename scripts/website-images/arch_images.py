"""Render PhotonHTTP architecture figures. Use --check without -I for Pillow."""
import argparse
import math
import os
from pathlib import Path
import random
import subprocess
import tempfile
from html import escape

BG, WHITE, GREY = '#0f1729', '#ffffff', '#b4bfd4'
GREEN, RED, CYAN, PURPLE = '#52e3a4', '#ff7a59', '#55d6ff', '#b39bff'
LINE, STRIP, BLUE = '#6684aa', '#21314d', '#94b9ee'
OUT = Path(__file__).resolve().parents[2] / 'Website/images'
parts = []
labels = []
cards = []

def rect(x,y,w,h,color,r=12,stroke='none',sw=2,opacity=1):
    parts.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{color}" fill-opacity="{opacity}" stroke="{stroke}" stroke-width="{sw}"/>')
    return x,y,w,h

def path(d,arrow=True,color=LINE,width=2):
    marker = ' marker-end="url(#tip)"' if arrow else ''
    parts.append(f'<path d="{d}" stroke="{color}" stroke-width="{width}" fill="none"{marker}/>')

def text(x,y,s,size=24,color=GREY,bold=False,box=None,center=False):
    anchor = 'middle' if center else 'start'
    parts.append(f'<text x="{x}" y="{y}" font-family="Helvetica Neue, Helvetica, Arial, sans-serif" font-size="{size}" font-weight="{700 if bold else 400}" fill="{color}" text-anchor="{anchor}">{escape(s)}</text>')
    labels.append((x,y,s,size,bold,box,center))

def mid(box,y,s,size=24,color=WHITE,bold=False):
    text(box[0]+box[2]/2,y,s,size,color,bold,box,True)

def start(height,title,sub,f1,f2=None,*heads):
    global canvas
    canvas = (0,0,2200,height)
    parts.clear()
    labels.clear()
    cards.clear()
    parts.append(f'<svg xmlns="http://www.w3.org/2000/svg" width="2200" height="{height}"><defs><marker id="tip" markerWidth="7" markerHeight="7" refX="7" refY="3.5" orient="auto"><path d="M0 0L7 3.5L0 7Z" fill="{GREY}"/></marker></defs>')
    rect(*canvas,BG,0)
    text(58,96,title,58,WHITE,True)
    text(58,148,sub,31)
    for i,x in enumerate([58,1122] if heads else [58]):
        cards.append(rect(x,196,1020 if heads else 2084,height-(350 if f2 is not None else 310),'#18233b',28))
        if heads:
            text(x+40,262,heads[i*2],40,WHITE,True)
            text(x+40,304,heads[i*2+1],25)
    if f2 is None:
        text(58,height-55,f1)
    else:
        text(58,height-95,f1)
        text(58,height-55,f2)

def svg():
    return '\n'.join(parts+['</svg>'])

def node(x,y,w,h,s,small=False,stroke=LINE):
    box=rect(x,y,w,h,'#203554' if small else '#263b5b',12,stroke,2 if stroke==LINE else 3)
    lines=s.split('|')
    for i,line in enumerate(lines):
        mid(box,y+h/2+(8 if small else 10)+(i-(len(lines)-1)/2)*40,line,24 if small else 28,WHITE,not small)
    return box

def call(x,y,w,s):
    box=rect(x,y,w,70,'#183d33',14)
    text(x+30,y+46,s,30,GREEN,True,box)

def strip(x,y,w,a,b,stack=False):
    box=rect(x,y,w,96 if stack else 70,STRIP)
    text(x+24,y+(33 if stack else 42),a,20,BLUE,True,box)
    text(x+(24 if stack else w/2),y+(74 if stack else 43),b,24,WHITE,False,box)

def threads_per_core():
    start(1150,'Many threads on many cores, or one thread per core','Every switch and every lock is time a core does not spend answering requests',"Schematic, not a measurement. Swift Concurrency runs tasks on about one thread per core; Photon makes each core's event loop the executor for its connections.",'Calls that can block run on a small separate pool, so a loop never waits (docs/BLOCKING-WORK.md).','A thread per connection, or a big thread pool','more threads than cores: the kernel keeps switching between them','One thread per core','each core runs its own event loop and its own connections')
    rng=random.Random(23)
    for i in range(4):
        y=345+i*96
        for x in (98,1162):
            text(x,y+43,f'core {i+1}')
            rect(x+110,y,830,70,STRIP,8)
        widths=[42,55,63,73,82,92,98,105,40]
        rng.shuffle(widths)
        widths.append(740-sum(widths))
        waits=rng.sample([j for j,w in enumerate(widths) if w>=90],2)
        x=208
        for j,w in enumerate(widths):
            if j:
                rect(x-10,y,10,70,RED,0)
            if j in waits:
                mid(rect(x,y,w,70,'#35263a',6,RED),y+42,'wait',20,RED,True)
            else:
                rect(x,y,w,70,[CYAN,PURPLE,LINE,BLUE,'#3a4866'][(j+i)%5],6,opacity=.85)
            x+=w+10
        bar=rect(1272,y,830,70,GREEN,6)
        for offset in (75,185,295,540,600,686,768):
            path(f'M{1272+offset+rng.randint(-18,18)} {y}v70',False,BG,3)
        mid(bar,y+43,f'event loop {i+1}',24,BG,True)
    for x,s,c,w in [(98,'a thread running',CYAN,28),(380,'context switch',RED,10),(620,'waiting on a shared lock','#35263a',28),(1162,'one thread, never switched out for another',GREEN,28),(1720,'next request, same thread',GREEN,28)]:
        rect(x,744,w,28,c,4,RED if x==620 else 'none')
        if x==1720:
            path('M1734 744v28',False,BG,3)
        text(x+w+16,767,s)
    for x,c,rows in [(98,RED,['Threads move between cores and lose their caches','Shared state needs locks, and threads queue on them','More connections means more threads to schedule']),(1162,GREEN,['A connection stays on the core that owns its socket','State belongs to one connection or one loop: nothing to lock','More connections means more work per loop, not more threads'])]:
        for i,s in enumerate(rows):
            text(x,837+i*54,s,28,c,True)
    return svg()

def grid(x,y,end,width,ticks,skip=False):
    for i,s in enumerate(ticks):
        pos=x+width*(i+int(skip))/(len(ticks)-1+int(skip))
        path(f'M{pos} {y}V{end}',False,'#2b3754')
        text(pos,end+41,s,center=True)

def bar(x,y,width,color,value,qualifier='',gap=0,h=48):
    rect(x,y,width,h,color,6)
    baseline=y+h/2+10
    text(x+width+16,baseline,value,30,color,True)
    if qualifier:
        text(x+width+16+gap,baseline,qualifier,30)

def cost_per_request():
    start(1080,'Cost per request is the only cost that matters','Whatever a server spends once per request is multiplied by the request rate','Left: arithmetic, 1 second ÷ CPU per request. Right: server CPU time (user + system) divided by requests served, December 2026.','Sources: docs/PERFORMANCE.md; docs/benchmarks/M20-no-locks.md. Load client on the same Mac; treat the numbers as relative.','What one core can do','CPU per request → most requests per second on that core','Measured: server CPU per request','Mac mini M4 Pro, loopback; shorter is better')
    grid(98,340,750,740,['10k','100k','1M','10M'],True)
    for i,(s,v) in enumerate([('100 µs per request','10,000'),('10 µs per request','100,000'),('1 µs per request','1,000,000'),('100 ns per request','10,000,000')]):
        y=380+i*105
        text(98,y-16,s,28,WHITE,True)
        rate=int(v.replace(',',''))
        bar(98,y,740*math.log10(rate/1000)/4,CYAN,v)
    call(98,821,940,'Make each request cheaper, or run more at once')
    grid(1162,340,822,435,['0 µs','50 µs','100 µs','150 µs','200 µs','250 µs'])
    text(1162,370,'HTTP/3, 64 open connections',28,WHITE,True)
    text(1162,635,'HTTP/1.1 keep-alive, 16 connections',28,WHITE,True)
    for y,c,v,q in [(395,RED,'227 µs','Photon on Network.framework'),(460,PURPLE,'26.5 µs','nginx'),(525,GREEN,'20.4 µs','Photon on its ngtcp2 engines'),(665,PURPLE,'44.4 µs','nginx'),(730,GREEN,'11.1 µs','Photon')]:
        bar(1162,y,435*float(v.split()[0])/250,c,v,q,122 if '.' in v else 110,38)
    return svg()

def shard_dont_share():
    start(1150,"Shard, don't share",'No request, stream or connection waits on state that another connection can hold','Rules from docs/PRIORITY.md. Counters and registries are per shard and merged when read.','Removing the sharing is the fix; an adaptive mutex, a striped lock or an atomic only makes it cheaper.','Shared: every request passes one point','an actor, a lock, a serial queue, a shared thread','Sharded: one owner per core','state belongs to one connection, or to one event loop')
    for i in range(4):
        x=98+i*240
        node(x,354,220,74,f'core {i+1}',True)
        path(f'M{x+110} 429L{493+i*50} 538')
        x+=1064
        node(x,354,220,74,f'event loop {i+1}',stroke=GREEN)
        for j,s in enumerate(['connections','timer','file cache','counters']):
            node(x,446+j*78,220,60,s,True)
    problem=rect(98,540,940,130,'#35263a',20,RED,3)
    mid(problem,595,'one shared lock',36,WHITE,True)
    mid(problem,641,'every request takes it; the others wait',25,GREY)
    path('M568 672V739')
    node(388,740,360,74,'shared state')
    text(98,867,'Many cores in, one at a time out',28,RED,True)
    detail='Lock spinning: 61–63% of on-CPU time under connection churn (Linux, #0173)'
    for i,s in enumerate(detail.replace(' (Linux','|(Linux').split('|')):
        text(98,911+i*42,s,28,RED,True)
    strip(1162,770,940,'IMMUTABLE, SHARED FREELY','configuration')
    call(1162,886,940,'Synchronize per shard, never per request')
    return svg()

def request_path():
    start(1150,'The request path: two suspensions, no shared state','HTTP/1.1: one task per connection owns the buffer, the parser and the state machine','Loop from docs/ROADMAP.md §5.3. Micro-benchmarks: sws-bench, docs/benchmarks/M-final-micro.md and M3-micro.md, Apple M4 Pro.','No actors, no per-request tasks and no Foundation on this path.')
    strip(98,236,2004,'ONE CONNECTION TASK, ONE THREAD','socket → response without a hand-off')
    for i,(a,b) in enumerate([('receive','await: suspension 1'),('parse head','synchronous, no allocation'),('handler chain','static dispatch'),('serialize','synchronous'),('send','await: suspension 2')]):
        x=98+i*416
        box=rect(x,358,340,150,'#263b5b',12,CYAN if i in (0,4) else LINE,3 if i in (0,4) else 2)
        mid(box,420,a,28,WHITE,True)
        mid(box,468,b,24,GREY)
        if i:
            path(f'M{x-74} 433H{x-2}')
    path('M1516 510V560H684V510')
    text(1100,601,'next pipelined request: no await',center=True)
    for i,(a,b) in enumerate([('about 133 ns','parse a head with 10 headers'),('about 75–110 ns','serialize a response, 5–10 headers'),('0 allocations',"in Photon's code, per request"),('about 75–80 ns','static-file cache hit')]):
        box=rect(98+i*506,645,486,144,STRIP)
        mid(box,704,a,28,GREEN,True)
        mid(box,751,b)
    x=98
    for w,s in zip([260,370,390,378,526],['bytes, not strings','one receive buffer, reused','header names as integer IDs','scan and hash in one pass','Date header rendered once a second']):
        node(x,845,w,100,s,True)
        x+=w+20
    return svg()
def layers():
    start(1150,'How PhotonHTTP is layered','A small core; every feature is an optional component that costs nothing when absent','Bodies are demand-driven: nothing reads ahead of the handler, and no buffer is unbounded.','Sources: docs/ROADMAP.md §5; docs/guide/overview.md.')
    rows=[
        ('HANDLER CHAIN: A NESTED GENERIC TYPE, STATIC DISPATCH',['AccessLog','Compression','VirtualHosts','Auth','Router','StaticFiles','Proxy'],"a component you don't use isn't compiled in"),
        ('PROTOCOLS: VALUE-TYPE STATE MACHINES, NO I/O',['HTTP/1.1','HTTP/2','HTTP/3','WebSockets'],'chosen once per connection, by ALPN or the cleartext preface'),
        ('SERVER: A STRUCTURED TASK TREE',['server','listener','connection','stream'],'no unstructured tasks, no actors'),
        ('TRANSPORTS: ONE EVENT LOOP PER CORE',['BSD sockets + kqueue (macOS)','BSD sockets + epoll (Linux)','TLS: Network.framework or OpenSSL'.replace(' or','|or'),'QUIC: Network.framework or ngtcp2 engines'.replace(' or','|or')],None)]
    for i,(caption,items,note) in enumerate(rows):
        y=224+i*196
        box=rect(98,y,2004,162,STRIP)
        text(120,y+32,caption,20,BLUE,True,box)
        if i:
            path(f'M1100 {y-2}v-30')
        gap=70 if i==2 else 20
        w=(1960-gap*(len(items)-1))/len(items)
        for j,s in enumerate(items):
            x=120+j*(w+gap)
            node(x,y+49,w,57 if note else 98,s,i==0)
            if i==2 and j:
                path(f'M{x-gap+1} {y+78}h{gap-2}')
        if note:
            text(120,y+141,note,box=box)
    return svg()

def quic_engines():
    start(1220,'HTTP/3 on macOS: from one thread to one engine per core','Same machine, same HTTP/3 layer: what changed is who owns each connection','Mac mini M4 Pro, 12 cores, HTTP/3, 64 open connections, 2026-12-16; nginx on the same Mac: 37.4k requests a second, 26.5 µs.','macOS does not spread UDP datagrams across SO_REUSEPORT sockets, so the engines share the port through connected sockets.','Network.framework QUIC','every connection and stream of the process on one serial thread',"Photon's ngtcp2 engines",'one engine per core; no lock, atomic or queue shared between connections')
    node(388,340,360,62,'one UDP socket')
    for i in range(6):
        x=98+160*i
        path(f'M568 403V433H{x+70}V463')
        node(x,464,140,58,'stream',True)
    strip(98,546,940,'EACH STREAM IS A FULL NWCONNECTION','create → start → path eval → ready → cancel → log',True)
    path('M568 642V685')
    problem=rect(98,687,940,185,'#35263a',20,RED,3)
    mid(problem,740,'com.apple.network.connections',34,WHITE,True)
    mid(problem,784,'one serial thread',25,GREY)
    mid(rect(124,807,888,42,RED,6),836,'100% CPU',24,BG,True)
    for i in range(11):
        rect(98+i*42,901,28,28,'#3a4866',6)
    text(580,924,'11 other cores: idle')
    text(98,1007,'8.0k requests a second · 227 µs of CPU each',30,RED,True)
    node(1162,340,260,62,'engine 0')
    node(1162,420,260,58,'listening socket',True)
    text(1490,367,'first packet, over a lock-free ring',22)
    path('M1423 391H1952V495')
    for i,s in enumerate(['engine 1','engine 2','engine 3 … 11']):
        x=1162+320*i
        if i<2:
            path(f'M{x+150 if i else 1480} 391V{487 if not i else 495}'+('H1312V495' if not i else ''))
        node(x,497,300,64,s,stroke=GREEN)
        node(x,577,300,56,'its own kqueue',True)
        node(x,649,300,56,'its own TLS context',True)
        node(x,721,300,98,'connected UDP socket per client'.replace(' per','|per'),True)
    strip(1162,842,940,'FROM THE SECOND PACKET ON',"the kernel delivers each client's datagrams straight to its engine",True)
    call(1162,961,940,'147.5k requests a second · 20.4 µs of CPU each')
    return svg()

def engine_scaling():
    start(1080,'What an engine per core buys','Mac HTTP/3, 64 open connections, one request at a time each: requests per second, then server CPU per request','oha 1.17 over HTTP/3, loopback, Mac mini M4 Pro, 2026-12-16, load average 3.4–10.2. Past 4 engines the load client, at about 5 cores, is the limit.','Later work (engine packing, socket reuse, fewer engine jobs per request) brought the 12-engine default to 20–23 µs per request.')
    grid(98,224,742,1444,['0','40k','80k','120k','160k'])
    rows=[('Photon on Network.framework',RED,'9.1k','200 µs per request'),('nginx 1.31.11, 1 worker',PURPLE,'45.9k','22 µs'),('Photon, 1 ngtcp2 engine',CYAN,'62.5k','16 µs'),('Photon, 4 ngtcp2 engines',GREEN,'150k','24 µs'),('Photon, 12 ngtcp2 engines',CYAN,'131k','40 µs')]
    for i,(s,c,v,q) in enumerate(rows):
        y=270+105*i
        text(98,y-16,s,28,WHITE,True)
        bar(98,y,1444*float(v[:-1])/160,c,v,q,[78,96,96,86,86][i])
    call(98,820,2004,"One engine alone is ahead of nginx's single worker")
    return svg()

def optimize_order():
    start(1000,'Optimize in order, and measure every step',
          'The big multiples come from structure; micro-tuning comes last and only with measurements',
          'Order from docs/PERFORMANCE.md §10. 9k → 130k: one QUIC engine per core on the Mac (#0214), 2026-12-16.')
    columns=[
        (GREEN,'Structure',('remove shared state','no per-item async or objects','spread work across cores'),
         '9k → 130k HTTP/3 requests a second'),
        (CYAN,'Allocations and conversions',('bytes instead of strings','integers instead of floating point','indices instead of copies'),
         '0 allocations per request'),
        (GREY,'Micro-tuning',('SWAR or SIMD scanning','custom hashing','specialized tables'),
         'only after 1 and 2')]
    for i,(color,heading,lines,result) in enumerate(columns):
        x=98+i*702
        if i:
            path(f'M{x-100} 491H{x-2}')
        box=rect(x,236,600,510,'#263b5b',12,LINE)
        mid(box,333,str(i+1),72,color,True)
        mid(box,406,heading,36,WHITE,True)
        for j,line in enumerate(lines):
            mid(box,482+j*50,line,25)
        mid(box,691,result,26,color,True)
    call(98,776,2004,'Measure before and after each change; record the machine and the load average')
    return svg()

def blocking_pool():
    start(1000,'Blocking work never stalls an event loop',
          'Only calls that can actually block leave the loop, and the task comes back to the loop that owns it',
          "Never per request: each call costs a thread hand-off and the pool's queue is shared. Source: docs/BLOCKING-WORK.md (#0205, #0207).")
    loop=rect(98,236,400,460,'#263b5b',12,GREEN,3)
    mid(loop,293,'event loop thread',28,WHITE,True)
    for y in (330,520):
        node(138,y,320,100,'connection task',True)
    path('M460 380H580')
    call(580,345,600,'cache hit: answered inline, no hop')
    pool=rect(1240,442,862,254,STRIP)
    text(1280,496,'BLOCKING POOL: PLAIN THREADS THAT MAY BLOCK',20,BLUE,True,pool)
    for i in range(4):
        node(1280+i*200,536,182,110,'thread',True)
    gap=(498,442,742,254)
    mid(gap,521,'runBlocking { open, stat, read }',24,GREY)
    path('M460 548H1240')
    path('M1240 592H460')
    mid(gap,638,'result; resumes on its own loop',24,GREY)
    text(98,768,'Leaves the loop: a file-cache miss, a revalidation, a read that is not in the page cache',28,CYAN,True)
    text(98,828,'Stays inline: cache hits, remembered 404s, sendfile from the page cache',28,GREEN,True)
    return svg()

def check(png):
    from PIL import Image, ImageFont
    errors=[]
    seen=[]
    for x,y,s,size,bold,box,center in labels:
        font=ImageFont.truetype('/System/Library/Fonts/HelveticaNeue.ttc',size,index=int(bold))
        width=font.getlength(s)
        l,t,r,b=font.getbbox(s,anchor='ls')
        left=x-width/2 if center else x
        l,t,r,b=left+min(l,0),y+t,left+max(r,width),y+b
        for bounds in [canvas,box,*cards]:
            if bounds is None:
                continue
            a,c,w,h=bounds
            if bounds in cards and not (a<=x<=a+w and c<=y<=c+h):
                continue
            margin=min(l-a,t-c,a+w-r,c+h-b)
            if margin<12:
                errors.append((s,margin))
        for x1,y1,x2,y2,other in seen:
            if max(l-x2,x1-r,t-y2,y1-b)<12:
                errors.append((s,other))
        seen.append((l,t,r,b,s))
    with Image.open(png) as im:
        im.load()
        if im.size!=canvas[2:] or png.stat().st_size>=400000:
            errors.append('size')
        print(png.name,im.size,png.stat().st_size,errors)
    return bool(errors)

def main():
    figures={'arch-'+f.__name__.replace('_','-'):f for f in (threads_per_core,cost_per_request,shard_dont_share,request_path,layers,quic_engines,engine_scaling,optimize_order,blocking_pool)}
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check',action='store_true')
    parser.add_argument('names',nargs='*')
    args=parser.parse_args()
    folder=Path(os.getenv('TMPDIR') or tempfile.gettempdir())/'arch-images'
    failed=False
    for name in args.names or figures:
        if name not in figures:
            parser.error(f'Unknown figure {name}')
        data=figures[name]()
        png=OUT/(name+'.png')
        if args.check:
            failed |= check(png)
        else:
            folder.mkdir(exist_ok=True)
            source=folder/(name+'.svg')
            source.write_text(data,encoding='utf-8')
            subprocess.run(['/opt/homebrew/bin/rsvg-convert',source,'-o',png],check=True,timeout=60)
    raise SystemExit(int(failed))

if __name__=='__main__':
    main()
