import re
import json, subprocess, sys, threading, time, select, random
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs

PAGE = r"""<!doctype html><meta charset=utf-8><title>2048 bench</title>
<button id=kb>Start</button><div id=score>0</div><pre id=b tabindex=0></pre>
<script>
let seed=12345; function rnd(){seed=(seed*1103515245+12345)&0x7fffffff;return seed/0x7fffffff}
let g=Array.from({length:4},()=>Array(4).fill(0)), score=0;
function spawn(){let e=[];for(let r=0;r<4;r++)for(let c=0;c<4;c++)if(!g[r][c])e.push([r,c]);if(!e.length)return;let [r,c]=e[Math.floor(rnd()*e.length)];g[r][c]=rnd()<0.9?2:4}
function slide(row){let a=row.filter(x=>x),s=0,o=[];for(let i=0;i<a.length;i++){if(a[i]===a[i+1]){o.push(a[i]*2);s+=a[i]*2;i++}else o.push(a[i])}while(o.length<4)o.push(0);return[o,s]}
function move(dir){let old=JSON.stringify(g),gain=0;let t=g;
 if(dir=='left')g=g.map(r=>{let[x,s]=slide(r);gain+=s;return x});
 if(dir=='right')g=g.map(r=>{let[x,sc]=slide([...r].reverse());gain+=sc;return x.reverse()});
 if(dir=='up'){let nt=[];for(let c=0;c<4;c++){let[x,s]=slide([g[0][c],g[1][c],g[2][c],g[3][c]]);gain+=s;nt.push(x)}g=[0,1,2,3].map(r=>[nt[0][r],nt[1][r],nt[2][r],nt[3][r]])}
 if(dir=='down'){let nt=[];for(let c=0;c<4;c++){let[x,s]=slide([g[3][c],g[2][c],g[1][c],g[0][c]]);gain+=s;nt.push(x.slice().reverse())}g=[0,1,2,3].map(r=>[nt[0][r],nt[1][r],nt[2][r],nt[3][r]])}
 if(JSON.stringify(g)!==old){score+=gain;spawn();report(dir)}}
function report(dir){document.getElementById('score').textContent=score;document.getElementById('b').textContent=g.map(r=>r.join(' ')).join('\n');
 fetch('/state',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({t:Date.now(),dir,board:g,score})}).catch(()=>{})}
addEventListener('keydown',e=>{let m={ArrowLeft:'left',ArrowRight:'right',ArrowUp:'up',ArrowDown:'down',a:'left',d:'right',w:'up',s:'down'}[e.key];if(m){e.preventDefault();move(m)}});
spawn();spawn();report('init');document.getElementById('kb').focus();
</script>"""

state={'board':None,'score':0,'events':[]}
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header('Content-Type','text/html'); self.end_headers(); self.wfile.write(PAGE.encode())
    def do_POST(self):
        n=int(self.headers.get('Content-Length',0)); d=json.loads(self.rfile.read(n) or b'{}')
        state['board']=d['board']; state['score']=d['score']; state['events'].append(d)
        self.send_response(200); self.end_headers()
    def log_message(self,*a): pass

# --- 2048 logic for move choice (expectimax depth 2 + heuristic) ---
def slide_row(r):
    a=[x for x in r if x]; o=[]; s=0; i=0
    while i<len(a):
        if i+1<len(a) and a[i]==a[i+1]: o.append(a[i]*2); s+=a[i]*2; i+=2
        else: o.append(a[i]); i+=1
    return o+[0]*(4-len(o)), s
def move_board(b,d):
    g=[row[:] for row in b]
    def rev(x): return x[::-1]
    gain=0
    if d=='left': rows=[slide_row(r) for r in g]
    elif d=='right': rows=[(rev(slide_row(rev(r))[0]),slide_row(rev(r))[1]) for r in g]
    elif d in ('up','down'):
        cols=[]
        for c in range(4):
            col=[g[r][c] for r in range(4)] if d=='up' else [g[r][c] for r in (3,2,1,0)]
            s,gn=slide_row(col); gain+=gn; cols.append(s)
        return [[cols[c][r] for c in range(4)] for r in range(4)], gain
    return [r for r,_ in rows], sum(s for _,s in rows)
def heur(b):
    mono=0; empty=0; mx=0
    for r in range(4):
        for c in range(4):
            v=b[r][c]
            if v==0: empty+=1
            mx=max(mx,v)
            if c<3: mono+= (b[r][c+1]-v) if v and b[r][c+1] else 0
    smooth=0
    for r in range(4):
        for c in range(4):
            if b[r][c]:
                for dr,dc in ((0,1),(1,0)):
                    nr,nc=r+dr,c+dc
                    if nr<4 and nc<4 and b[nr][nc]==b[nr][nc]: smooth+=1
    corner=sum(b[r][c]*(16-abs(r-3)-abs(c-0)) for r in range(4) for c in range(4) if b[r][c])
    return empty*10+mx+smooth+corner/100.0
def best(b):
    bestd,bestv=None,-1e18
    for d in ('left','up','right','down'):
        nb,g=move_board(b,d)
        if nb==b: continue
        v=g*10+heur(nb)
        # one ply of random-tile expectation (sample empty cells)
        empt=[(r,c) for r in range(4) for c in range(4) if nb[r][c]==0]
        if empt:
            tot=0
            for (r,c) in empt[:8]:
                for val,w in ((2,0.9),(4,0.1)):
                    bb=[row[:] for row in nb]; bb[r][c]=val; tot+=w*heur(bb)
            v=g*10+tot/max(1,min(8,len(empt)))
        if v>bestv: bestv,bestd=v,d
    return bestd

# --- MCP client over the installed proxy ---
p=subprocess.Popen(['/usr/bin/python3','/Users/michael/bin/cua-bg-proxy.py','/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse','mcp'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
_id=0
def send(o): p.stdin.write(json.dumps(o)+'\n'); p.stdin.flush()
def call(method,params):
    global _id; _id+=1; my=_id
    send({"jsonrpc":"2.0","id":my,"method":method,"params":params})
    end=time.time()+60
    while time.time()<end:
        r,_,_=select.select([p.stdout],[],[],1)
        if r:
            d=json.loads(p.stdout.readline())
            if d.get('id')==my: return d
    raise TimeoutError(method)
call("initialize",{"protocolVersion":"2025-03-26","clientInfo":{"name":"bench2048","version":"1"},"capabilities":{}})
send({"jsonrpc":"2.0","method":"notifications/initialized"})

srv=ThreadingHTTPServer(('127.0.0.1',0),H); threading.Thread(target=srv.serve_forever,daemon=True).start()
url=f"http://127.0.0.1:{srv.server_port}/"
def browser(steps,extended=False):
    return call("tools/call",{"name":"browser_batch","arguments":{"steps":steps,"extended":extended,"compact":True}})
res_open=browser([{"action":"open","url":url,"state":"domcontentloaded"}])
txt=json.dumps(res_open)
mm=re.search(r'"tabId": ?"t?(\d+)"', txt.replace(chr(92),''))
TAB=int(mm.group(1)) if mm else None
print('open tab marker:', TAB, txt[:250])
def on_tab(step): return dict(step, tab_id=TAB) if TAB else step
print('click:', json.dumps(browser([on_tab({"action":"click","label":"Start"})]))[:250])
for _ in range(50):
    if state['board'] is not None: break
    time.sleep(0.1)
print('initial board', state['board'])
KEY={'left':'ArrowLeft','up':'ArrowUp','right':'ArrowRight','down':'ArrowDown'}
# Precompute the full key stream by mirroring the page exactly (same seed/spawn RNG),
# then stream it in ONE Godspeed browser_batch call.
class Rnd:
    def __init__(self): self.seed=12345
    def rnd(self): self.seed=(self.seed*1103515245+12345)&0x7fffffff; return self.seed/0x7fffffff
def spawn(b,rng):
    e=[(r,c) for r in range(4) for c in range(4) if b[r][c]==0]
    if not e: return
    r,c=e[int(rng.rnd()*len(e))%len(e)]; b[r][c]=2 if rng.rnd()<0.9 else 4
rng=Rnd(); sim=[row[:] for row in state['board']]
# initial two spawns already consumed by page; keep sim in sync from reported board
seq=[]; simscore=0
for _ in range(400):
    d=best(sim)
    if d is None: break
    nb,g=move_board(sim,d)
    if nb==sim: break
    sim=nb; simscore+=g; spawn(sim,rng); seq.append(d)
print('precomputed keys:', len(seq))
t0=time.time(); DUR=30.0; idx=0
while idx < len(seq) and time.time()-t0 < DUR:
    chunk=seq[idx:idx+120]; idx+=len(chunk)
    r=browser([on_tab({"action":"key","key":KEY[d]}) for d in chunk])
    if r.get('result',{}).get('isError'): print('chunk error:', json.dumps(r)[:300]); break
print('chunks done, keys handed to Godspeed:', idx, 'elapsed', round(time.time()-t0,2))
for _ in range(50):
    if len(state['events'])-1>=idx: break
    time.sleep(0.1)
ev=state['events']
times=[e['t'] for e in ev if e.get('dir')!='init']
gaps=[(times[i+1]-times[i])/1000 for i in range(len(times)-1)]
import statistics
res={'url':url,'duration_s':round(time.time()-t0,2),'keys_sent':len(seq),'moves_applied':len(times),
 'final_score':state['score'],'max_tile':max(max(r) for r in state['board']) if state['board'] else 0,
 'first_move_at_s': round((times[0]/1000)- (ev[0]['t']/1000),3) if times else None,
 'median_gap_s': round(statistics.median(gaps),3) if gaps else None,
 'gaps_ge_500ms_s': round(sum(g for g in gaps if g>=0.5),2),
 'time_to_key162_s': round(times[161]/1000-times[0]/1000,2) if len(times)>=162 else None,
 'final_score_30s': ([e['score'] for e in ev if e.get('dir')!='init' and (e['t']-ev[0]['t'])/1000<=30.0] or [0])[-1],
 'score_at_key162': ev[162]['score'] if len(ev)>162 else None,
 'board':state['board']}
print('RESULT', json.dumps(res,indent=1))
browser([on_tab({"action":"close_tab"})])
p.terminate(); srv.shutdown()
