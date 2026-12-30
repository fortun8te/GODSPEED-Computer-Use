"""Typed, finite canvas strokes and media controls for one owned Ardia tab.

All geometry is validated before dispatch. The browser snippets are fixed first-party
code, run in the isolated world. Request and page values are JSON data only.
"""
import json
import math
import re
import secrets
import time

# A pen plotter needs continuous strokes. Paths share a square 0...1000 coordinate system.
SHAPES = {
    "rocket": (
        "M380 675 L380 360 Q380 220 500 70 Q620 220 620 360 L620 675 Z "
        "M403 240 Q500 258 597 240 "
        "M380 480 C312 552 270 644 264 770 L380 682 "
        "M620 480 C688 552 730 644 736 770 L620 682 "
        "M380 592 L620 592 M380 625 L620 625 "
        "M416 675 L396 728 Q500 740 604 728 L584 675 "
        "M434 745 Q416 809 500 944 Q584 809 566 745 "
        "M468 751 Q465 789 500 853 Q535 789 532 751 "
        "M500 306 C600 306 600 456 500 456 C400 456 400 306 500 306 Z "
        "M500 327 C572 327 572 435 500 435 C428 435 428 327 500 327 Z "
        "M469 376 Q473 355 492 350 M419 485 L419 554 M581 485 L581 554 "
        "M320 748 L306 835 M680 748 L694 835"
    ),
    "circle": "M500 55 C746 55 945 254 945 500 C945 746 746 945 500 945 C254 945 55 746 55 500 C55 254 254 55 500 55 Z",
    "arrow": "M55 805 L905 195 M570 192 L905 195 L801 525",
    "box": "M65 65 L935 65 L935 935 L65 935 Z",
    "check": "M75 496 L375 800 L940 164",
    "star": "M500 42 L613 365 L950 368 L687 581 L779 914 L500 721 L221 914 L313 581 L50 368 L387 365 Z",
}
TOKEN = re.compile(r"[MLQCZ]|[0-9]{1,4}(?:\.[0-9]{1,3})?")
MAX_POINTS = 3000
MAX_STROKES = 48
MAX_PATH = 8192
MAX_PER_STROKE = 480


def _coordinates(path):
    if not isinstance(path, str) or not 1 <= len(path) <= MAX_PATH:
        raise ValueError
    at = 0
    tokens = []
    for match in TOKEN.finditer(path):
        if path[at:match.start()].strip(" ,\t\r\n"):
            raise ValueError
        value = match[0]
        if value[0].isdigit():
            if match.start() == at and tokens and isinstance(tokens[-1], float):
                raise ValueError
            value = float(value)
            if not 0 <= value <= 1000:
                raise ValueError
        at = match.end()
        tokens.append(value)
    if path[at:].strip() or not tokens:
        raise ValueError
    return tokens


def _append(stroke, point):
    rounded = tuple(round(v, 3) for v in point)
    if not stroke or stroke[-1] != rounded:
        stroke.append(rounded)
    if len(stroke) > MAX_PER_STROKE:
        raise ValueError


def _segment(stroke, points):
    # Bound polyline spacing as well as curvature. Drawing apps receive moves, never per-segment clicks.
    length = sum(math.dist(a, b) for a, b in zip(points, points[1:]))
    steps = max(1, math.ceil(length / 14))
    for k in range(1, steps + 1):
        t = k / steps
        level = points
        while len(level) > 1:
            level = [((1 - t) * a[0] + t * b[0], (1 - t) * a[1] + t * b[1])
                     for a, b in zip(level, level[1:])]
        _append(stroke, level[0])


def strokes(path):
    tokens = _coordinates(path)
    result, line = [], []
    total = 0
    i = 0
    while i < len(tokens):
        op = tokens[i]
        if op not in ("M", "L", "Q", "C", "Z"):
            raise ValueError
        i += 1
        count = {"M": 2, "L": 2, "Q": 4, "C": 6, "Z": 0}[op]
        coords = tokens[i:i + count]
        if len(coords) != count or not all(isinstance(v, float) for v in coords):
            raise ValueError
        i += count
        pairs = list(zip(coords[::2], coords[1::2]))
        if op == "M":
            if (line and len(line) < 2) or len(result) >= MAX_STROKES:
                raise ValueError
            line = [pairs[0]]
            result.append(line)
            total += 1
        else:
            if not line:
                raise ValueError
            prior = len(line)
            _segment(line, [line[-1]] + ([line[0]] if op == "Z" else pairs))
            total += len(line) - prior
            if op == "Z":
                if len(line) < 3:
                    raise ValueError
                line = []
        if total > MAX_POINTS:
            raise ValueError
    if not result or any(len(stroke) < 2 for stroke in result):
        raise ValueError
    return result


def validate(args):
    action = args["action"].strip().lower()
    keys = {"action", "selector", "tab_id"}
    selector = args.get("selector")
    if selector is not None and (not isinstance(selector, str)
                                 or not re.fullmatch(r"(?:canvas|video|audio)?(?:[#.][a-zA-Z_][a-zA-Z0-9_-]{0,90})?|canvas|video|audio", selector)
                                 or not selector):
        raise ValueError
    if action == "media":
        if set(args) - keys - {"state"} or args.get("state") not in ("play", "pause", "status"):
            raise ValueError
        return {"action":action, "selector":selector or "video,audio", "state":args["state"]}
    if (action != "draw" or set(args) - keys - {"shape", "path", "region"}
            or ("shape" in args) == ("path" in args)):
        raise ValueError
    region = args.get("region", [0,0,1000,1000])
    if (not isinstance(region, list) or len(region) != 4 or not all(type(v) is int and 0 <= v <= 1000 for v in region)
            or min(region[2:]) < 10 or region[0]+region[2] > 1000 or region[1]+region[3] > 1000):
        raise ValueError
    path = args.get("path")
    if "shape" in args:
        if not isinstance(args["shape"], str) or args["shape"] not in SHAPES:
            raise ValueError
        path = SHAPES[args["shape"]]
    return {"action":action, "selector":selector or "canvas", "region":region, "strokes":strokes(path)}


# The isolated world stores one short-lived binding. A reload clears it. There is no free-form eval tool.
_PROBE = r"""
(p) => {
    const refuse = {state:"refused"};
    if (location.href !== p.url || window.top !== window) return refuse;
    const found = document.querySelectorAll(p.selector);
    const slot=Symbol.for("godspeed.surface.v1");
    const bind = entry => {
        const key=p.key;
        if (globalThis[slot]) clearTimeout(globalThis[slot].timer);
        const timer=setTimeout(()=>{if (globalThis[slot]?.key===key) delete globalThis[slot];},Math.min(p.ttl,20000)+100);
        globalThis[slot]={...entry,key,timer,expires:performance.now()+p.ttl};
    };
    if (found.length !== 1) return refuse;
    const el = found[0];
    if (el.closest('[inert],[aria-disabled="true"],[hidden]')) return refuse;
    if (p.action === "media") {
        if (!(el instanceof HTMLMediaElement) || el.error || el.readyState < 1 || el.srcObject?.getAudioTracks?.().length) return refuse;
        const source = el.currentSrc, stream = el.srcObject;
        if (!source && !stream) return refuse;
        bind({el,source,stream});
        return {state:"ready"};
    }
    if (!(el instanceof HTMLCanvasElement)) return refuse;
    const r=el.getBoundingClientRect(), parent=el.parentElement, width=el.width, height=el.height;
    const eligible=()=>{
        if (el.parentElement!==parent || el.width!==width || el.height!==height || !el.isConnected ||
            el.closest('a,button,[role="button"],[contenteditable],[inert],[aria-disabled="true"],[hidden]')) return false;
        const style=getComputedStyle(el);
        return style.visibility==="visible" && style.pointerEvents!=="none" && Number(style.opacity)>=.1;
    };
    if (!eligible() || Math.min(r.width,r.height)<32 || width<2 || height<2 ||
        width*height>16777216 || Math.max(width,height)>16384) return refuse;
    const [x,y,w,h] = p.region;
    const side = Math.min(r.width*w,r.height*h)/1000;
    if (side < 24) return refuse;
    const left = r.x + r.width*(x + w/2)/1000 - side/2;
    const top = r.y + r.height*(y + h/2)/1000 - side/2;
    const strokes = p.strokes.map(line=>line.map(([a,b])=>[left+side*a/1000,top+side*b/1000]));
    const visible = ([a,b]) => document.elementFromPoint(a,b) === el;
    if (!strokes.every(line=>line.every(visible))) return refuse;
    // Sample a local thumbnail. Neither pixels nor a fingerprint leave the page.
    const temp = new OffscreenCanvas(192,192);
    const ctx = temp.getContext("2d",{willReadFrequently:true});
    const read = () => { ctx.clearRect(0,0,192,192); ctx.drawImage(el,0,0,192,192); return ctx.getImageData(0,0,192,192).data; };
    let before;
    try { before = read(); } catch { return refuse; }
    const check = () => {
        const b = el.getBoundingClientRect();
        return b.x===r.x && b.y===r.y && b.width===r.width && b.height===r.height &&
               eligible() && document.querySelectorAll(p.selector).length===1 && document.querySelector(p.selector)===el;
    };
    bind({el,strokes,visible,check,read,before,next:0});
    return {state:"ready"};
}
"""
_STROKE = r"""
(p) => {
    const s=globalThis[Symbol.for("godspeed.surface.v1")], refused={state:"refused"};
    if (s?.key!==p.key) return refused;
    if (!s || p.index!==s.next || !s.check() || performance.now()>=s.expires ||
        location.href!==p.url || !s.strokes[p.index]?.every(s.visible)) return refused;
    const line=s.strokes[p.index], el=s.el;
    let last=line[0], down=false, completed=false;
    const post=(type,point,pressed) => {
        const opts={clientX:point[0],clientY:point[1],buttons:pressed?1:0,button:type==="pointermove"?-1:0,
                    pointerId:41,pointerType:"pen",isPrimary:true,pressure:pressed ? .5 : 0,
                    bubbles:true,cancelable:true,composed:true,view:window};
        el.dispatchEvent(new PointerEvent(type,opts));
    };
    try {
        down=true;
        post("pointerdown",last,true);
        for (const point of line.slice(1)) {
            if (!s.check() || performance.now()>=s.expires || location.href!==p.url || !s.visible(point))
                return {state:"interrupted"};
            last=point;
            post("pointermove",last,true);
        }
        if (!s.check() || !s.visible(last) || performance.now()>=s.expires || location.href!==p.url)
            return {state:"interrupted"};
        completed=true;
        s.next++;
    } finally {
        if (down) post(completed?"pointerup":"pointercancel",last,false);
    }
    return {state:"posted",index:p.index};
}
"""
_FINISH = r"""
(p) => {
    const slot=Symbol.for("godspeed.surface.v1"), s=globalThis[slot];
    if (s?.key!==p.key) return {state:"refused"};
    clearTimeout(s.timer); delete globalThis[slot];
    if (!s || !s.check() || performance.now()>=s.expires || location.href!==p.url || s.next!==s.strokes.length) return {state:"interrupted"};
    const after=s.read();
    let changed=0;
    for (let i=0;i<after.length;i+=4)
        if (after[i]!==s.before[i] || after[i+1]!==s.before[i+1] || after[i+2]!==s.before[i+2] ||
            after[i+3]!==s.before[i+3]) changed++;
    return {state:changed?"changed":"unchanged",count:s.next};
}
"""
_MEDIA = r"""
async (p) => {
    const slot=Symbol.for("godspeed.surface.v1"), s=globalThis[slot];
    if (s?.key!==p.key) return {state:"refused"};
    clearTimeout(s.timer); delete globalThis[slot];
    if (!s || performance.now()>=s.expires || location.href!==p.url) return {state:"refused"};
    const el=s.el;
    const bound=()=>el.isConnected && document.querySelectorAll(p.selector).length===1 &&
        document.querySelector(p.selector)===el && el.currentSrc===s.source && el.srcObject===s.stream &&
        !el.closest('[inert],[aria-disabled="true"],[hidden]') && !el.error && performance.now()<s.expires;
    if (!bound()) return {state:"refused"};
    const playing=()=>!el.paused && !el.ended;
    const already=p.state==="status" || playing()===(p.state==="play");
    if (!already) {
        try {
            if (p.state==="play") {
                const started=await Promise.race([el.play().then(()=>true),
                    new Promise(resolve=>setTimeout(()=>resolve(false),Math.min(1200,Math.max(0,s.expires-performance.now()))))]);
                if (!started) return {state:"interrupted"};
            } else el.pause();
        } catch { return {state:"interrupted"}; }
    }
    if (!bound() || location.href!==p.url || (playing() && el.readyState<2) ||
        (p.state!=="status" && playing()!==(p.state==="play")))
        return {state:"interrupted"};
    return {state:playing()?"playing":el.ended?"ended":"paused",already};
}
"""


def execute(plan, scope, run, current, stopped, receipt, reject, deadline=None):
    """No replay after possible delivery. One browser command posts at most one continuous stroke."""
    key = "__godspeed_" + secrets.token_hex(16)
    token = {"key": key, "url":scope[3]}
    end = min(time.monotonic() + 20, deadline if deadline is not None else math.inf)
    sent = False
    count = 0

    def invoke(program, payload):
        remaining = end - time.monotonic()
        if stopped() or remaining <= .05:
            raise ValueError
        raw = json.dumps(payload, allow_nan=False, ensure_ascii=True, separators=(",", ":"))
        reply = run("(" + program + ")(" + raw + ")", remaining)
        if not isinstance(reply, dict) or type(reply.get("state")) is not str or stopped() or time.monotonic() >= end:
            raise ValueError
        return reply

    def incomplete():
        if not sent:
            return reject("No unique ready target in this owned tab, or the target changed.")
        return receipt({"isError": True, "content": [{"type":"text", "text":
            "Outcome uncertain. Inspect the target before retrying."}],
            "structuredContent":{"status":"outcome_unknown","posted_strokes":count}}, "outcome_unknown")

    try:
        if len(token["url"]) > 256_000:
            return incomplete()
        probe = invoke(_PROBE, {**token, **plan, "ttl": max(0, int((end-time.monotonic())*1000))})
        if probe != {"state":"ready"} or not current() or stopped():
            return incomplete()
        if plan["action"] == "media":
            sent = plan["state"] != "status"
            value = invoke(_MEDIA, {**token, **plan})
            state = value["state"]
            if state == "refused":
                return reject("The media target changed.")
            if (state not in ("playing", "paused", "ended") or type(value.get("already")) is not bool
                    or (sent and (state == "playing") != (plan["state"] == "play"))
                    or (not sent and not value["already"]) or not current() or stopped()):
                return incomplete()
            delivery = "not_sent" if value["already"] else "verified"
            return receipt({"isError":False, "content":[{"type":"text","text":"Media state: " + state + "."}]},
                           delivery, {"state":state,"changed":not value["already"]})
        for index in range(len(plan["strokes"])):
            if stopped():
                return incomplete()
            sent = True
            step = invoke(_STROKE, {**token, "index":index})
            if step["state"] == "refused" and count == 0:
                return reject("Canvas changed before the first stroke.")
            if step != {"state":"posted","index":index} or type(step["index"]) is not int:
                return incomplete()
            count += 1
        finish = invoke(_FINISH, token)
        if (finish.get("state") != "changed" or type(finish.get("count")) is not int
                or finish["count"] != count or not current() or stopped()):
            return incomplete()
        return receipt({"isError":False, "content":[{"type":"text","text":
            f"Posted {count} strokes. Canvas pixels changed. Inspect the drawing for accuracy."}]},
            "acknowledged", {"posted_strokes":count, "pixels_changed":True, "appearance_verified":False})
    except (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError):
        return incomplete()
