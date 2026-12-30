import re
import json, os, subprocess, sys, threading, time, select, random
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs

PAGE = r"""<!doctype html><meta charset=utf-8><title>2048 bench</title>
<button id=kb>Start</button><div id=score>0</div><pre id=b tabindex=0></pre>
<script>
let seed=12345; function rnd(){seed=(seed*1103515245+12345)&0x7fffffff;return seed/0x7fffffff}
let g=Array.from({length:4},()=>Array(4).fill(0)), score=0;
function spawn(){let e=[];for(let r=0;r<4;r++)for(let c=0;c<4;c++)if(!g[r][c])e.push([r,c]);if(!e.length)return;let [r,c]=e[Math.floor(rnd()*e.length)];g[r][c]=rnd()<0.9?2:4}
function slide(row){let a=row.filter(x=>x),s=0,o=[];for(let i=0;i<a.length;i++){if(a[i]===a[i+1]){o.push(a[i]*2);s+=a[i]*2;i++}else o.push(a[i])}while(o.length<4)o.push(0);return[o,s]}
function move(dir){let old=JSON.stringify(g),gain=0;
 const T=m=>m[0].map((_,c)=>m.map(r=>r[c])), L=m=>m.map(r=>{let[x,sc]=slide(r);gain+=sc;return x}), R=m=>L(m.map(r=>[...r].reverse())).map(r=>r.reverse());
 if(dir=='left')g=L(g); if(dir=='right')g=R(g); if(dir=='up')g=T(L(T(g))); if(dir=='down')g=T(R(T(g)));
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
    def T(m): return [[m[r][c] for r in range(4)] for c in range(4)]
    def L(m):
        rows=[slide_row(r) for r in m]; return [r for r,_ in rows], sum(x for _,x in rows)
    if d=='left': return L(b)
    if d=='right':
        nb,g=L([r[::-1] for r in b]); return [r[::-1] for r in nb], g
    if d=='up':
        nb,g=L(T(b)); return T(nb), g
    nb,g=L([r[::-1] for r in T(b)]); return T([r[::-1] for r in nb]), g
def heur(entries):
    # Standard general 2048 evaluation on exponents: empty cells, monotonicity,
    # smoothness, merge potential, and the largest tile parked in a corner.
    # No weights were fitted to this board or seed.
    empty=0; mono=0; smooth=0; merges=0; maxv=0; maxpos=None
    for r in range(4):
        for c in range(4):
            v=entries[r][c]
            if v==0: empty+=1
            if v>maxv: maxv=v; maxpos=(r,c)
            if c<3 and v and v==entries[r][c+1]: merges+=1; smooth+=1
            if r<3 and v and v==entries[r+1][c]: merges+=1; smooth+=1
            if c<3 and v and entries[r][c+1] and abs(v-entries[r][c+1])<=1: smooth+=1
            if r<3 and v and entries[r+1][c] and abs(v-entries[r+1][c])<=1: smooth+=1
    # Monotonicity along the snake path out of the bottom-left corner, so the
    # gradient agrees with the corner bonus instead of fighting it.
    _path=[(3,0),(3,1),(3,2),(3,3),(2,3),(2,2),(2,1),(2,0),(1,0),(1,1),(1,2),(1,3),(0,3),(0,2),(0,1),(0,0)]
    for i in range(15):
        a2=entries[_path[i][0]][_path[i][1]]; b2=entries[_path[i+1][0]][_path[i+1][1]]
        if a2<b2: mono-=(b2-a2)
    corner_bonus = maxv*maxv*4 if maxpos==(3,0) else 0
    return empty*270 + mono*47 + smooth*11 + merges*700 + corner_bonus + maxv*10

def _exp(b): return [[(x.bit_length()-1 if x else 0) for x in row] for row in b]

def best(b):
    # Depth-2 expectimax: every spawn cell and tile value, best follow-up reply.
    bestd=None; bestv=-1e18
    for d in ('left','down','right','up'):
        nb,gain=move_board(b,d)
        if nb==b: continue
        v=gain*10+heur(_exp(nb))
        empt=[(r,c) for r in range(4) for c in range(4) if nb[r][c]==0]
        if empt:
            tot=0.0
            for (r,c) in empt:
                for val,w in ((2,0.9),(4,0.1)):
                    bb=[row[:] for row in nb]; bb[r][c]=val
                    bv=-1e18
                    for d2 in ('left','down','right','up'):
                        nb2,g2=move_board(bb,d2)
                        if nb2==bb: continue
                        vv=g2+heur(_exp(nb2))*0.01
                        if vv>bv: bv=vv
                    tot+=w*(bv if bv>-1e17 else heur(_exp(bb))*0.01)
            v=gain*10+tot/len(empt)
        if v>bestv: bestv=v; bestd=d
    return bestd

# --- MCP client over the installed proxy ---
p=subprocess.Popen(['/usr/bin/python3',os.path.expanduser('~/bin/cua-bg-proxy.py'),'/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse','mcp'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True,start_new_session=True)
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
print('open tab marker:', TAB, txt[:1600])
def on_tab(step): return dict(step, tab_id=TAB) if TAB else step
print('click:', json.dumps(browser([on_tab({"action":"click","label":"Start"})]))[:250])
for _ in range(50):
    if state['board'] is not None: break
    time.sleep(0.1)
print('initial board', state['board'])
KEY={'left':'ArrowLeft','up':'ArrowUp','right':'ArrowRight','down':'ArrowDown'}
# Closed loop: plan a short chunk from the board the page last reported, stream it,
# then replan from the fresh board. Timer runs from the first applied move.
import random as _random
_rng=_random.Random(999)

def _spawn_model(b):
    e=[(r,c) for r in range(4) for c in range(4) if b[r][c]==0]
    if not e: return False
    r,c=_rng.choice(e); b[r][c]=2; return True

def plan_chunk(board, n=5):
    sim=[row[:] for row in board]; seq=[]
    for _ in range(n):
        d=best(sim)
        if d is None: break
        nb,_g=move_board(sim,d)
        if nb==sim: break
        sim=nb; _spawn_model(sim); seq.append(d)
    return seq
t0=None; DUR=30.0; handed=0; sent=[]
_first_tick=time.time()
while True:
    if t0 is not None and time.time()-t0>=DUR: break
    if time.time()-_first_tick>60: break
    board=state['board']
    if board is None: time.sleep(0.02); continue
    seq=plan_chunk(board,5)
    if not seq: break
    chunk_start_events=len(state['events'])
    browser([on_tab({"action":"key","key":KEY[d]}) for d in seq])
    handed+=len(seq); sent.extend(seq)
    if t0 is None:
        # timer starts at first applied move of this chunk (page timestamps)
        applied=[e for e in state['events'][chunk_start_events:] if e.get('dir')!='init']
        if applied: t0=applied[0]['t']/1000.0
    time.sleep(0.05)
seq=sent
print('closed-loop handed', handed, 'applied events', len(state['events'])-1)
for _ in range(50):
    time.sleep(0.1)
    if t0 is not None and time.time()-t0>=DUR: break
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
try:
    import os as _os, signal as _signal; _os.killpg(p.pid, _signal.SIGTERM)
except Exception: p.terminate()
srv.shutdown()
