"""Scroll-sync check: headless nvim (pynvim) drives the plugin, headless chromium (CDP) reads the preview.

    uv run --no-project --with pynvim --with websockets python dev/sync-check/drive.py [phase ...]

IPYNB_PEEK_PYTHON: kernel/server python (needs jupyter_client, ipykernel; matplotlib not required).
SYNC_CHECK_DIR: work dir (default: a fresh temp dir). CHROMIUM: browser binary (default: chromium).
IPYNB_PEEK_ROOT: plugin checkout to test (default: this one). SYNC_CHECK_LINE_SYNC=0: cell-level sync
(run the reader phase only). Exits 1 when a check fails.
Phases: positions typings kernel motions reload present reader follow steady modes click bands refused focus.
The last seven drive the page as a reader (wheel, clicks) and check that nvim follows.
"""
import base64
import json
import os
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import traceback
import urllib.request
import zlib

import pynvim
from websockets.sync.client import connect

ROOT = os.environ.get("IPYNB_PEEK_ROOT") or os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PY = os.environ.get("IPYNB_PEEK_PYTHON", "python3")
D = os.environ.get("SYNC_CHECK_DIR") or tempfile.mkdtemp(prefix="ipynb-sync-")
os.makedirs(D, exist_ok=True)
os.chdir(D)
ONLY = set(sys.argv[1:])
LINE_SYNC = os.environ.get("SYNC_CHECK_LINE_SYNC", "1") != "0"
MAX_ERR_PX = 2.0
failures = []
# a timeout still runs the cleanup below
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))


def out(label, val):
    print(f"## {label}: {json.dumps(val, default=str)}", flush=True)


def check(ok, what):
    if not ok:
        failures.append(what)
        print(f"!! FAIL {what}", flush=True)


def png(w, h):
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows += bytes((40 + x * 180 // w, 90 + y * 120 // h, 200 - x * 100 // w))

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    head = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", head) + chunk(b"IDAT", zlib.compress(bytes(rows))) + chunk(b"IEND", b"")


def md(lines):
    # "@" becomes a unique token so a markdown line can be found on the page
    return [ln.replace("@", f"tok{k + 1:02d}") for k, ln in enumerate(lines)]


long_code = ["import math", "", 'DOC = """multi', "line string", 'end"""', ""]
for k in range(19):
    long_code += [f"def step_{k:02d}(x):", f"    y = x * {k} + math.sqrt({k + 1})", f"    if y > {k * 3}:",
                  f"        y -= {k}", f"    return y  # r{k:02d}", ""]
long_code += ['print("done")']

long_md = md([
    "## Section alpha @", "", "First paragraph line one @", "continues on line two @", "and ends on line three @", "",
    "- bullet one @", "- bullet two @", "- bullet three @", "- bullet four @", "- bullet five @", "",
    "### Subsection beta @", "", "1. first step @", "2. second step @", "3. third step @", "",
    "> quoted line one @", "> quoted line two @", "",
    "| name @ | value |", "|------|-------|", "| row @ | 1 |", "| row @ | 2 |", "| row @ | 3 |", "",
    "```python", "x = 1  # @", "y = 2  # @", "z = x + y  # @", "```", "", "---", "",
    "Second paragraph @ " + "that is long enough to wrap in the browser several times " * 7, "",
    "#### Deep heading @", "",
    "Closing paragraph line one @", "closing line two @", "closing line three @", "closing line four @",
])

html_md = md([
    "## HTML blocks @", "",
    '<table><tr><th>html @</th><th>b</th></tr>', "<tr><td>1</td><td>2</td></tr>", "</table>", "",
    '<div align="center">', "", "Centered markdown @", "", "</div>", "",
    '<p align="right">right aligned @</p>', "", "After html @",
])

table_html = "<table><thead><tr><th>i</th><th>name</th><th>value</th></tr></thead><tbody>" + "".join(
    f"<tr><td>{i}</td><td>item{i}</td><td>{i * 1.5}</td></tr>" for i in range(15)) + "</tbody></table>"


def cell(kind, src, outputs=None, n=[0]):
    n[0] += 1
    c = {"cell_type": kind, "id": f"c{n[0]:02d}", "metadata": {}, "source": "\n".join(src)}
    if kind == "code":
        c["execution_count"] = n[0] if outputs else None
        c["outputs"] = outputs or []
    return c


plot_png = base64.b64encode(png(640, 400)).decode()
cells = [
    cell("markdown", md(["# Line sync demo @", "", "Intro paragraph @"])),
    cell("code", long_code, [{"output_type": "stream", "name": "stdout", "text": "done\n"}]),
    cell("code", ["import base64, IPython.display as d", f'PLOT = base64.b64decode("{plot_png}")',
                  "d.display(d.Image(data=PLOT))", "print('plotted')"],
         [{"output_type": "display_data", "metadata": {}, "data": {"image/png": plot_png, "text/plain": "<Image>"}}]),
    cell("markdown", long_md),
    cell("code", ["import time", "for i in range(12):", "    print('tick', i, flush=True)", "    time.sleep(0.12)"],
         [{"output_type": "stream", "name": "stdout", "text": "tick 0\n"}]),
    cell("code", ["rows = 15", "html = '<table>' + ''.join(f'<tr><td>{i}</td></tr>' for i in range(rows)) + '</table>'",
                  "from IPython.display import HTML", "HTML(html)"],
         [{"output_type": "execute_result", "execution_count": 5, "metadata": {},
           "data": {"text/html": table_html, "text/plain": "table"}}]),
    cell("markdown", html_md),
    cell("code", ["value = 1", "other = 2", "raise ValueError('boom')", "after = 3", "more = 4", "last = 5"],
         [{"output_type": "error", "ename": "ValueError", "evalue": "boom",
           "traceback": ["Traceback (most recent call last):", "Cell In[8], line 3", "ValueError: boom"]}]),
    cell("markdown", md(["## Next part @", "", "Short paragraph @"])),
    cell("code", [f"value_{k:02d} = {k} ** 2" for k in range(40)],
         [{"output_type": "stream", "name": "stdout", "text": "".join(f"out {k}\n" for k in range(10))}]),
    cell("markdown", md(["## End @", "", "Last paragraph @"])),
]
json.dump({"cells": cells, "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}},
           "nbformat": 4, "nbformat_minor": 5}, open("sync.ipynb", "w"), indent=1)

os.makedirs("cfg/nvim", exist_ok=True)
open("cfg/nvim/init.lua", "w").write(
    f'vim.opt.rtp:prepend("{ROOT}")\nvim.opt.swapfile = false\nvim.o.lines = 45\nvim.o.columns = 110\n'
    f'require("ipynb-peek").setup({{ python = "{PY}", browser = false, line_sync = {str(LINE_SYNC).lower()} }})\n')
env = dict(os.environ, XDG_CONFIG_HOME=f"{D}/cfg", XDG_DATA_HOME=f"{D}/xdg/data",
           XDG_STATE_HOME=f"{D}/xdg/state", XDG_CACHE_HOME=f"{D}/xdg/cache")
if os.path.exists("nvim.sock"):
    os.remove("nvim.sock")
nvp = subprocess.Popen(["nvim", "--headless", "--listen", "./nvim.sock", "sync.ipynb"], env=env,
                       stdout=open("nvim.log", "w"), stderr=subprocess.STDOUT)
chrome = None
ws = None
_id = 0
console = []


def cdp(method, **params):
    global _id
    _id += 1
    ws.send(json.dumps({"id": _id, "method": method, "params": params}))
    while True:
        m = json.loads(ws.recv(timeout=20))
        if m.get("id") == _id:
            return m.get("result", m)
        if m.get("method") == "Runtime.exceptionThrown":
            console.append(m["params"]["exceptionDetails"].get("exception", {}).get("description", "exception"))
        elif m.get("method") == "Log.entryAdded" and m["params"]["entry"]["level"] == "error" \
                and not m["params"]["entry"].get("url", "").split("?")[0].endswith("/favicon.ico"):
            console.append(m["params"]["entry"]["text"])
        elif m.get("method") == "Runtime.consoleAPICalled" and m["params"]["type"] == "error":
            console.append(str(m["params"]["args"]))


def cdp_send(method, **params):
    # fire and forget, like a real wheel: cdp() skips the late reply
    global _id
    _id += 1
    ws.send(json.dumps({"id": _id, "method": method, "params": params}))


def js(expr):
    r = cdp("Runtime.evaluate", expression=expr, returnByValue=True)
    return r.get("result", {}).get("value", r)


# Records page scroll changes, reader actions the page posts and cursor events it receives.
REC = """(()=>{const R=window.__rec={s:[],last:scrollY,posts:[],cur:[]};
(function loop(){const y=scrollY;if(y!==R.last){R.s.push([Date.now(),y]);R.last=y;}requestAnimationFrame(loop);})();
const f=window.fetch;window.fetch=(u,o)=>{try{const b=JSON.parse(o.body);if(['scroll','click','focus'].includes(b.action))R.posts.push([Date.now(),b])}catch(e){}return f(u,o)};
const y=self.Y;if(y)self.Y=d=>{d&&R.cur.push([Date.now(),d.from||'',d.index,d.line]);return y(d)};
return typeof self.Y})()"""

# Viewport [top, bottom] of source line n of cell i, by the same interpolation as sync.js.
SLICE = """(function(i,n,lines){const c=document.querySelector('#notebook>#cell-'+i),box=c.getBoundingClientRect();
let s0=0,y0=box.top,s1=Math.max(lines,n)+1,y1=box.bottom;
for(const a of c.querySelectorAll('[data-l]')){if(!a.getClientRects().length)continue;
 const l=+a.dataset.l,e=+(a.dataset.e||l),r=a.getBoundingClientRect();
 if(l>n){s1=l;y1=r.top;break}
 if(n<=e){const h=r.height/(e+1-l);return [r.top+(n-l)*h,r.top+(n-l+1)*h]}
 s0=e+1;y0=r.bottom}
const h=(y1-y0)/(s1-s0);return [y0+(n-s0)*h,y0+(n-s0+1)*h]})(%d,%d,%d)"""

# Where the cursor line sits on the page. With sync.js (self.Y) lines are interpolated inside
# and between anchors; the core aims the middle of the first line of the last anchor at or
# before the cursor line. `want` is the cursor row's place in the nvim window.
MEAS = """(function(i,n,ratio){
const c=document.querySelector('#notebook>#cell-'+i);if(!c)return {err:'no cell'};
const bar=document.querySelector('header.bar').getBoundingClientRect().bottom,vh=innerHeight,want=bar+ratio*(vh-bar);
const vis=[...c.querySelectorAll('[data-l]')].filter(a=>a.getClientRects().length);
let p=null,q=null;for(const a of vis){if(+a.dataset.l>n){q=a;break}p=a}
const base={scrollY:Math.round(scrollY*10)/10,max:document.documentElement.scrollHeight-vh,vh,bar:Math.round(bar),want,
 smooth:typeof self.Y=='function',active:[...document.querySelectorAll('#notebook>.active')].map(x=>x.id).join(','),
 on:(document.querySelector('#notebook .on')||{}).textContent||null};
const span=a=>[+a.dataset.l,+(a.dataset.e||a.dataset.l)];
if(!base.smooth){const a=p||c,r=a.getBoundingClientRect(),y=r.top+Math.min(a.offsetHeight,24)/2;
 return Object.assign(base,{y,exact:!!p&&span(p)[0]==n,inside:!!p&&n<=span(p)[1],tag:a.tagName,text:p?p.textContent.replace(/\\n$/,''):''});}
const R=c.getBoundingClientRect();let s0=0,y0=R.top,s1=Math.max(n,0)+1,y1=R.bottom,y;
if(p){const [a,b]=span(p),r=p.getBoundingClientRect();if(n<=b){y=r.top+(n+.5-a)/(b+1-a)*r.height;
 return Object.assign(base,{y,exact:a==n,inside:true,tag:p.tagName,text:p.textContent.replace(/\\n$/,''),hl:p.classList.contains('on')});}
 s0=b+1;y0=r.bottom}
if(q){s1=+q.dataset.l;y1=q.getBoundingClientRect().top}
return Object.assign(base,{y:null,exact:false,inside:false,lo:y0,hi:y1,inGap:want>=Math.min(y0,y1)-1&&want<=Math.max(y0,y1)+1,tag:'gap',text:''});
})(%d,%d,%f)"""

nv = None
rows = []
stray_posts = []
try:
    for _ in range(100):
        try:
            nv = pynvim.attach("socket", path="./nvim.sock")
            break
        except Exception:
            time.sleep(0.1)
    nv.command("IpynbPeekOpen")
    url = None
    for _ in range(150):
        url = nv.exec_lua('local s = require("ipynb-peek.session").get(vim.api.nvim_get_current_buf())'
                          ' return s and s.server and s.server.url')
        if url:
            break
        time.sleep(0.1)
    out("nvim window", nv.eval("[winheight(0), winwidth(0), line('$')]"))

    def scan():
        global buf, starts, kinds
        buf = nv.current.buffer[:]
        starts = [i + 1 for i, l in enumerate(buf) if re.match(r"^# ?%%(\s|$)", l)]
        kinds = ["markdown" if "[markdown]" in buf[s - 1] else "code" for s in starts]

    def ln(pat):
        scan()
        return next(i + 1 for i, l in enumerate(buf) if pat in l)

    def locate(line):
        idx = max(i for i, s in enumerate(starts) if s <= line)
        return idx, line - starts[idx], kinds[idx]

    scan()
    shutil.rmtree("chrome", ignore_errors=True)
    chrome = subprocess.Popen(
        [os.environ.get("CHROMIUM", "chromium"), "--headless=new", "--remote-debugging-port=0",
         f"--user-data-dir={D}/chrome", "--window-size=1200,1000", "--no-first-run", "--no-default-browser-check",
         "--disable-gpu", "about:blank"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    port_file = os.path.join(D, "chrome", "DevToolsActivePort")
    for _ in range(100):
        if os.path.exists(port_file) and open(port_file).read().strip():
            break
        time.sleep(0.1)
    dport = open(port_file).read().split()[0]
    for _ in range(50):
        pages = [t for t in json.load(urllib.request.urlopen(f"http://127.0.0.1:{dport}/json")) if t["type"] == "page"]
        if pages:
            break
        time.sleep(0.1)
    ws = connect(pages[0]["webSocketDebuggerUrl"], max_size=None, legacy=True)
    for domain in ("Page", "Runtime", "Log"):
        cdp(f"{domain}.enable")
    cdp("Page.navigate", url=url)
    for _ in range(80):
        if js("document.querySelectorAll('#notebook>.cell').length") == len(cells):
            break
        time.sleep(0.1)
    time.sleep(0.5)
    out("page", js("({cells:document.querySelectorAll('#notebook>.cell').length,anchors:document.querySelectorAll('[data-l]').length,"
                   "vh:innerHeight,doc:document.documentElement.scrollHeight,smooth:typeof self.Y=='function',"
                   "scripts:document.scripts.length})"))
    code_text = js("document.querySelector('#notebook>#cell-1 pre').innerText")
    check(code_text == "\n".join(long_code), "code innerText differs from the cell source")
    js(REC)

    def measure():
        scan()
        line, wl, wh, text = nv.eval("[line('.'), winline(), winheight(0), getline('.')]")
        ratio = (wl - 0.5) / wh
        idx, n, kind = locate(line)
        return js(MEAS % (idx, n, ratio)), idx, n, kind, ratio, text

    def move(label, keys, settle=0.9, record=True):
        js("__rec.s.length=0")
        t0 = time.time() * 1000
        if keys:
            nv.input(keys)
        time.sleep(settle)
        m, idx, n, kind, ratio, text = measure()
        sc = [s[0] - t0 for s in json.loads(js("JSON.stringify(__rec.s)"))]
        clamp = "top" if m["scrollY"] <= 0 else ("end" if m["scrollY"] >= m["max"] - 1 else "")
        row = {"pos": label, "cell": f"{idx}:{kind[:2]}", "line": n, "ratio": round(ratio, 3),
               "want_px": round(m["want"], 1), "got_px": None if m["y"] is None else round(m["y"], 1),
               "err_px": None if m["y"] is None else round(m["y"] - m["want"], 1), "el": m["tag"].lower(),
               "clamp": clamp, "first_ms": round(sc[0]) if sc else None, "settle_ms": round(sc[-1]) if sc else None}
        if m["exact"]:
            tok = re.search(r"tok\d+", text)
            row["text_ok"] = (tok.group(0) in m["text"]) if (kind == "markdown" and tok) else (m["text"] == text)
        if m["tag"] == "gap":
            row["in_gap"] = m["inGap"]
        if "hl" in m:
            row["hl"] = m["hl"]
        if record:
            rows.append(row)
            print("ROW " + json.dumps(row), flush=True)
            if row["err_px"] is not None and not clamp:
                check(abs(row["err_px"]) <= MAX_ERR_PX, f"{label}: off by {row['err_px']} px")
            check(row.get("text_ok", True), f"{label}: page line does not match the nvim line")
            check(row.get("in_gap", True), f"{label}: unanchored line outside its gap")
            check(m["active"] == f"cell-{idx}", f"{label}: active cell {m['active']}")
        return row, m

    def positions():
        move("warmup", "gg", record=False)
        move("code top, zt", f"{ln('def step_00(x)')}Gzt")
        move("code mid, zz", f"{ln('def step_09(x)')}Gzz")
        move("code low, zb", f"{ln('return y  # r17')}Gzb")
        move("same line, 5x <C-e>", "5<C-e>")
        move("same line, 3x <C-y>", "3<C-y>")
        move("code string line", f"{ln('line string')}Gzz")
        move("code blank line", f"{ln('def step_05(x)') - 1}Gzz")
        move("plot cell marker", f"{starts[2]}Gzz")
        plotted = ln("print('plotted')")
        move("plot cell last line", f"{plotted}Gzz")
        move("md heading after plot", f"{ln('Section alpha')}Gzz")
        move("md paragraph 2/3", f"{ln('tok04')}Gzz")
        move("md bullet 3", f"{ln('tok09')}Gzt")
        move("md ordered 2", f"{ln('tok16')}Gzz")
        move("md quote 2", f"{ln('tok20')}Gzz")
        move("md table row 2", f"{ln('tok25')}Gzb")
        move("md fence line 2", f"{ln('tok30')}Gzz")
        move("md long paragraph", f"{ln('tok36')}Gzz")
        move("md closing 3/4", f"{ln('tok42')}Gzz")
        move("code after md", f"{ln('for i in range(12)')}Gzz")
        move("code after table output", f"{ln('from IPython.display import HTML')}Gzz")
        hm = starts[6]
        move("html heading", f"{hm + 1}Gzz")
        move("html table block", f"{hm + 3}Gzz")
        move("html table block, last line", f"{hm + 5}Gzz")
        move("html centered markdown", f"{hm + 9}Gzz")
        move("html p block", f"{hm + 13}Gzz")
        move("after html", f"{hm + 15}Gzz")
        tb = starts[7]
        for k in (1, 3, 4, 6):
            move(f"error cell line {k} (traceback line 3)", f"{tb + k}Gzz")
        move("code after error", f"{ln('value_20 = ')}Gzz")
        move("last line, G", "G")

    def motion(label, setup, key, count, gap):
        move("setup", setup, record=False)
        js("__rec.s.length=0")
        t0 = time.time() * 1000
        for _ in range(count):
            nv.input(key)
            time.sleep(gap)
        t1 = time.time() * 1000
        rec = json.loads(js("JSON.stringify(__rec.s)"))
        time.sleep(0.9)
        ys = [s[1] for s in rec]
        ds = [b - a for a, b in zip(ys, ys[1:])]
        row, m = move(label + " (end)", "", settle=0.05)
        res = {"keys": count, "key_window_ms": round(t1 - t0), "frames_during_keys": len(ys),
               "travel_px": round(ys[-1] - ys[0]) if ys else 0, "max_step_px": round(max(map(abs, ds)), 1) if ds else 0,
               "reversals": sum(1 for a, b in zip(ds, ds[1:]) if a * b < 0), "end_err_px": row["err_px"]}
        out(label, res)
        check(len(ys) >= count // 4, f"{label}: page did not follow while the key was held")

    def motions():
        motion("held j, 40x @25ms", f"{ln('def step_03(x)')}Gzz", "j", 40, 0.025)
        motion("held <C-e>, 30x @25ms", f"{ln('def step_09(x)')}Gzb", "<C-e>", 30, 0.025)

    def typing(label, target, insert="A"):
        row0, m0 = move("setup", f"{target}Gzz", record=False)
        js("__rec.s.length=0")
        nv.input(insert)
        for _ in range(20):
            nv.input("q")
            time.sleep(0.03)
        time.sleep(0.9)
        ys = [s[1] for s in json.loads(js("JSON.stringify(__rec.s)"))]
        nv.input("<Esc>")
        time.sleep(0.3)
        row1, m1 = move(label + " (after)", "", settle=0.05)
        res = {"scroll_changes": len(ys), "page_moved_px": round(max(ys + [m0["scrollY"]]) - min(ys + [m0["scrollY"]]), 1),
               "typed_on_page": "q" * 20 in js("document.getElementById('notebook').innerText"),
               "err_px_before": row0["err_px"], "err_px_after": row1["err_px"]}
        out(label, res)
        check(res["typed_on_page"], f"{label}: typed text never reached the page")
        if insert == "A":
            check(res["scroll_changes"] == 0, f"{label}: page scrolled while typing")
        nv.command("silent! undo")
        time.sleep(0.4)

    def typings():
        typing("typing in code", ln("return y  # r05"))
        typing("typing in markdown paragraph", ln("tok04"))
        typing("typing in md bullet after outputs", ln("tok10"))
        typing("typing in code after error", ln("value_30 = "))
        typing("typing on a new code line (o)", ln("return y  # r07"), insert="o")

    def kernel():
        # cursor below the streaming cell, the plot and the table: their outputs re-render above it
        row0, m0 = move("kernel setup", f"{ln('value_20 = ')}Gzz", record=False)
        samples = []
        nv.command("IpynbPeekRunAll")
        t0 = time.time()
        while time.time() - t0 < 12:
            m, *_ = measure()
            if m["y"] is not None:
                samples.append(round(m["y"] - m["want"], 1))
            time.sleep(0.05)
            if time.time() - t0 > 4 and js("!document.querySelector('.badge-busy')") and len(samples) > 60:
                break
        time.sleep(0.6)
        row1, m1 = move("kernel run-all (end)", "", settle=0.05)
        ticks = js("(document.getElementById('notebook').innerText.match(/tick \\d+/g)||[]).length")
        res = {"samples": len(samples), "max_abs_err_px": max(map(abs, samples)) if samples else None,
               "ticks_on_page": ticks, "end_err_px": row1["err_px"]}
        out("kernel run-all, cursor below streaming output", res)
        check(ticks >= 12, "kernel: streaming output never reached the page")
        check(samples and max(map(abs, samples)) <= 30, "kernel: cursor line drifted while outputs streamed")

    def drain_posts():
        posts = json.loads(js("JSON.stringify(__rec.posts.splice(0))"))
        stray_posts.extend(posts)
        return posts

    def reload():
        move("reload setup", f"{ln('tok25')}Gzz", record=False)
        drain_posts()
        cdp("Page.reload")
        time.sleep(1.5)
        js(REC)
        move("reload lands on cursor", "", settle=0.05)

    def present():
        js("document.body.classList.add('present')")
        row, m = move("present setup", f"{ln('from IPython.display import HTML')}Gzz", record=False)
        box = js("(()=>{const r=document.querySelector('#notebook>#cell-5').getBoundingClientRect();return [r.top,r.bottom]})()")
        js("document.body.classList.remove('present')")
        clamped = m["scrollY"] <= 0 or m["scrollY"] >= m["max"] - 1
        out("present mode (code hidden)", {"cell_box": [round(b) for b in box], "want_px": round(m["want"]),
                                           "clamped": clamped, "active": m["active"]})
        check(clamped or box[0] - 1 <= m["want"] <= box[1] + 1, "present: cursor is not inside its cell")

    def reader():
        # a reader who scrolled away keeps the page while edits re-render it
        nv.command("IpynbPeekSync forward")
        move("reader setup", f"{ln('value_20 = ')}Gzz", record=False)
        y0 = js("scrollY")
        cdp("Input.dispatchMouseEvent", type="mouseWheel", x=600, y=500, deltaX=0, deltaY=-2500)
        time.sleep(1.5)
        y1 = js("scrollY")
        js("__rec.s.length=0")
        nv.input("A")
        for _ in range(12):
            nv.input("q")
            time.sleep(0.05)
        time.sleep(1.0)
        typed = "q" * 12 in js("document.getElementById('notebook').innerText")
        nv.input("<Esc>")
        nv.command("silent! undo")
        time.sleep(0.8)
        ys = [s[1] for s in json.loads(js("JSON.stringify(__rec.s)"))]
        y2 = js("scrollY")
        res = {"cursor_y": round(y0), "reader_y": round(y1), "after_edits_y": round(y2), "scroll_changes": len(ys),
               "typed_on_page": typed}
        out("reader scrolled away, then edits", res)
        check(abs(y1 - y0) > 300, "reader: the wheel did not move the page")
        check(typed, "reader: typed text never reached the page")
        check(abs(y2 - y1) <= 2 and not ys, "reader: an edit pulled the page back to the cursor")
        if LINE_SYNC:
            move("reader, next j picks the line up", "j", settle=1.2)
        nv.command("IpynbPeekSync both")

    # Reader-driven phases run with his scrolloff and a virtual line above each marker.
    def decorate():
        if nv.eval("&scrolloff") == 8:
            return
        nv.command("set scrolloff=8")
        nv.exec_lua("""local ns = vim.api.nvim_create_namespace("sync_check")
            for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
              if l:match("^# %%%%") then
                vim.api.nvim_buf_set_extmark(0, ns, i - 1, 0, { virt_lines = { { { "", "Normal" } } }, virt_lines_above = true })
              end
            end
            local Client = require("ipynb-peek.client").Client
            local request = Client.request
            Client.request = function(self, cmd, f, cb)
              if cmd == "cursor" then
                table.insert(_G.sent_cursor, { f.from or "", f.index, f.line })
              end
              return request(self, cmd, f, cb)
            end""")
        nv.exec_lua("_G.sent_cursor = {}")

    def nvs():
        return nv.eval("[line('.'), line('w0'), winline(), winheight(0)]")

    def cell_len(idx):
        return (starts[idx + 1] - 1 if idx + 1 < len(starts) else len(buf)) - starts[idx]

    def follows(st, rho):
        # nvim's cursor line covers the page's probe height at the editor cursor ratio
        scan()
        idx, n, _ = locate(st[0])
        top, bot = js(SLICE % (idx, n, cell_len(idx)))
        if n == 0:
            top -= 16  # the margin above a cell maps to its marker
        bar = js("document.querySelector('header.bar').getBoundingClientRect().bottom")
        probe = bar + rho * (js("innerHeight") - bar)
        return {"line": st[0], "cell": f"{idx}:{n}", "probe_px": round(probe, 1), "slice": [round(top, 1), round(bot, 1)],
                "winline": st[2], "want_winline": int(rho * st[3]) + 1, "ok": top - 1.5 <= probe <= bot + 1.5}

    def counts():
        cur = json.loads(js("JSON.stringify(__rec.cur)"))
        sent = nv.exec_lua("return _G.sent_cursor")
        return {"posts": len(json.loads(js("JSON.stringify(__rec.posts)"))),
                "page_cursor_flagged": sum(1 for c in cur if c[1]), "page_cursor_unflagged": sum(1 for c in cur if not c[1]),
                "nvim_sent_flagged": sum(1 for c in sent if c[0]), "nvim_sent_unflagged": sum(1 for c in sent if not c[0])}

    def reset_counts():
        js("__rec.s.length=0;__rec.posts.length=0;__rec.cur.length=0")
        nv.exec_lua("_G.sent_cursor = {}")

    def still(seconds):
        # nothing moves on either side once the reader stops
        y0, n0 = js("scrollY"), nvs()
        js("__rec.s.length=0")
        time.sleep(seconds)
        return {"page_changes": len(json.loads(js("JSON.stringify(__rec.s)"))), "page_moved_px": round(js("scrollY") - y0, 1),
                "nvim_moved": nvs()[:2] != n0[:2]}

    def follow():
        decorate()
        move("follow setup", f"{ln('def step_04(x)')}Gzz", record=False)
        time.sleep(0.3)
        st = nvs()
        rho = (st[2] - 0.5) / st[3]
        for dy in (240, 480, -360, 900, -120):
            before = nvs()
            reset_counts()
            t0 = time.time()
            cdp("Input.dispatchMouseEvent", type="mouseWheel", x=600, y=500, deltaX=0, deltaY=dy)
            first = last = None
            seen = before
            while time.time() - t0 < 1.2:
                cur = nvs()
                if cur[:2] != seen[:2]:
                    last = (time.time() - t0) * 1000
                    first = first or last
                    seen = cur
                time.sleep(0.004)
            page_done = json.loads(js("JSON.stringify(__rec.s)"))
            page_ms = page_done[-1][0] - t0 * 1000 if page_done else None
            res = follows(nvs(), rho)
            res.update({"wheel_px": dy, "nvim_first_ms": first and round(first), "nvim_last_ms": last and round(last),
                        "page_last_scroll_ms": page_ms and round(page_ms), "lag_after_page_ms": last and page_ms and round(last - page_ms)})
            res.update(still(1.5))
            res.update(counts())
            out(f"follow wheel {dy:+d}px", res)
            check(first is not None, f"follow {dy}: nvim did not move")
            check(res["ok"], f"follow {dy}: nvim line is not the line at the cursor height")
            check(res["lag_after_page_ms"] is not None and res["lag_after_page_ms"] <= 120,
                  f"follow {dy}: nvim settled {res['lag_after_page_ms']} ms after the page")
            check(not res["page_changes"] and not res["nvim_moved"], f"follow {dy}: something moved after the reader stopped")
            check(res["page_cursor_unflagged"] == 0 and res["nvim_sent_unflagged"] == 0, f"follow {dy}: unflagged echo")

    def click_at(x, y, release_at=None):
        cdp("Input.dispatchMouseEvent", type="mousePressed", x=x, y=y, button="left", buttons=1, clickCount=1)
        if release_at:
            # a drag in steps leaves a selection behind, one jump does not
            for k in range(1, 6):
                cdp("Input.dispatchMouseEvent", type="mouseMoved", x=x + (release_at[0] - x) * k / 5,
                    y=y + (release_at[1] - y) * k / 5, button="left", buttons=1)
            x, y = release_at
        cdp("Input.dispatchMouseEvent", type="mouseReleased", x=x, y=y, button="left", buttons=0, clickCount=1)

    def click():
        decorate()
        time.sleep(1.1)  # past the page's hands-off from an earlier wheel
        move("click setup", f"{ln('def step_06(x)')}Gzz", record=False)
        time.sleep(0.4)
        find = """(function(sel,txt){const e=[...document.querySelectorAll(sel)].find(e=>e.textContent.includes(txt));
            if(!e)return null;const r=e.getBoundingClientRect();return [r.left,r.right,r.top,r.bottom]})(%s,%s)"""
        cases = [("code line, beside its text", "#cell-1 .ln", "return y  # r07", "return y  # r07", 80, None),
                 ("code line, on its text", "#cell-1 .ln", "y = x * 5 +", "y = x * 5 +", -40, None),
                 ("markdown bullet", "#cell-3 li", "tok10", "tok10", -20, "tok07"),
                 ("markdown paragraph line 2", "#cell-3 p", "tok04", "tok04", -20, "tok08")]
        for label, sel, txt, pat, dx, near in cases:
            if near:
                move("click setup", f"{ln(near)}Gzz", record=False)
                time.sleep(1.1)
            r = js(find % (json.dumps(sel), json.dumps(txt)))
            reset_counts()
            y0 = js("scrollY")
            x = r[1] + dx if dx > 0 else r[0] + 10
            y = (r[2] + r[3]) / 2 if "paragraph" not in label else r[2] + (r[3] - r[2]) * 0.5
            click_at(x, y)
            time.sleep(0.5)
            st = nvs()
            want = ln(pat)
            bar = js("document.querySelector('header.bar').getBoundingClientRect().bottom")
            res = {"clicked_line": want, "nvim_line": st[0], "winline": st[2],
                   "click_winline": int((y - bar) / (js("innerHeight") - bar) * st[3]) + 1, "page_moved_px": round(js("scrollY") - y0, 1)}
            res.update(counts())
            out(f"click {label}", res)
            # the middle of a 3-line paragraph maps to its 2nd source line
            check(st[0] == want, f"click {label}: nvim at {st[0]}, wanted {want}")
            check(abs(res["page_moved_px"]) <= 1, f"click {label}: the page scrolled after the click")
            check(res["page_cursor_unflagged"] == 0, f"click {label}: unflagged echo")
        # after a click high in the page, a small scroll keeps the clicked line under the cursor
        move("click setup", f"{ln('def step_06(x)')}Gzz", record=False)
        time.sleep(1.1)
        r = js("""(()=>{const bar=document.querySelector('header.bar').getBoundingClientRect().bottom,y=bar+.25*(innerHeight-bar);
            const e=[...document.querySelectorAll('#notebook>#cell-1 .ln')].find(e=>e.getBoundingClientRect().top>y&&e.textContent.trim());
            const r=e.getBoundingClientRect();return [r.left,r.top,r.bottom,e.textContent,bar,innerHeight]})()""")
        reset_counts()
        x, y = r[0] + 10, (r[1] + r[2]) / 2
        click_at(x, y)
        time.sleep(0.5)
        clicked = nvs()
        rho = (y - r[4]) / (r[5] - r[4])
        res = {"line": clicked[0], "text_ok": nv.eval("getline('.')") == r[3], "winline": clicked[2],
               "click_ratio": round(rho, 3)}
        check(res["text_ok"], "click then scroll: nvim is not on the clicked line")
        for how, dy in (("wheel", 20), ("script", 12)):
            time.sleep(0.4)
            y0, prev = js("scrollY"), nvs()[0]
            if how == "wheel":
                cdp("Input.dispatchMouseEvent", type="mouseWheel", x=600, y=500, deltaX=0, deltaY=dy)
            else:
                js(f"scrollBy(0, {dy})")
            time.sleep(0.6)
            st = nvs()
            how = f"{how} {dy}px"
            step = follows(st, rho)
            step.update({"page_moved_px": round(js("scrollY") - y0, 1), "lines_moved": st[0] - prev})
            res[how] = step
            check(step["page_moved_px"] > 5, f"click then {how}: the page did not scroll")
            check(abs(step["lines_moved"]) <= 2, f"click then {how}: nvim moved {step['lines_moved']} lines")
            check(step["ok"], f"click then {how}: nvim line is not the line at the click height")
        res.update(counts())
        out("click then scroll", res)
        time.sleep(1.1)  # past the page's hands-off from those scrolls
        # the plot is a link to the image: opening it would send this tab to the background
        js("addEventListener('click',e=>e.target.closest('a[href]')&&e.preventDefault(),true)")
        for label, sel, txt, drag, setup in [
                ("plot output", "#cell-2 .cell-outputs img", "", None, f"{ln('print(\'plotted\')')}Gzt"),
                ("text selection drag", "#cell-3 p", "tok36", 200, f"{ln('tok36')}Gzz"),
                ("cell header", "#cell-1 .cell-header", "#2", None, f"{starts[1] + 2}Gzz")]:
            move("click setup", setup, record=False)
            time.sleep(0.4)
            r = js(find % (json.dumps(sel), json.dumps(txt)))
            if r is None:
                check(False, f"click {label}: element not found")
                continue
            before = nvs()
            reset_counts()
            # a drag from the first text line, a click on the visible top of tall boxes
            x, y = (r[0] + 5, r[2] + 8) if drag else (r[0] + 20, min((r[2] + r[3]) / 2, r[2] + 30))
            under = js(f"(document.elementFromPoint({x},{y})||{{}}).tagName||''")
            check(under, f"click {label}: pressed outside the page")
            click_at(x, y, (x + drag, y) if drag else None)
            time.sleep(0.5)
            after = nvs()
            posts = counts()["posts"]
            selected = js("getSelection().toString()")
            out(f"click {label}", {"before": before[0], "after": after[0], "posts": posts, "selected": selected, "under": under,
                                    "box": [round(v) for v in r], "vh": js("innerHeight")})
            if label == "cell header":
                check(after[0] == starts[1], f"click {label}: nvim at {after[0]}, wanted the marker {starts[1]}")
            else:
                check(after[0] == before[0] and not posts, f"click {label}: the page asked nvim to move")
            if drag:
                check(len(selected) > 3, f"click {label}: the drag left no selection")
        js("getSelection().removeAllRanges()")
        time.sleep(1.1)
        before, y0 = nvs(), js("scrollY")
        reset_counts()
        cdp_send("Input.dispatchMouseEvent", type="mouseWheel", x=600, y=500, deltaX=0, deltaY=300)
        time.sleep(0.8)
        res = {"page_moved_px": round(js("scrollY") - y0), "posts": counts()["posts"], "nvim_moved": nvs()[:2] != before[:2]}
        out("wheel after clicks", res)
        check(res["page_moved_px"] > 100 and res["posts"] and res["nvim_moved"], "wheel after clicks: nvim did not follow")

    # Code line below `frac` of the page height under the bar: [left, top, bottom, text, bar, innerHeight].
    LINE_BELOW = """(()=>{const bar=document.querySelector('header.bar').getBoundingClientRect().bottom,y=bar+%f*(innerHeight-bar);
        const e=[...document.querySelectorAll('#notebook .ln')].find(e=>e.getBoundingClientRect().top>y&&e.textContent.trim());
        const r=e.getBoundingClientRect();return [r.left,r.top,r.bottom,e.textContent,bar,innerHeight]})()"""

    def nudge(label, rho):
        # a small wheel after a click moves nvim a line or two down, from the clicked height
        time.sleep(0.4)
        prev, y0 = nvs(), js("scrollY")
        cdp("Input.dispatchMouseEvent", type="mouseWheel", x=600, y=500, deltaX=0, deltaY=20)
        time.sleep(0.6)
        st = nvs()
        step = follows(st, rho)
        step.update({"page_moved_px": round(js("scrollY") - y0, 1), "lines_moved": st[0] - prev[0],
                     "winline_change": st[2] - prev[2]})
        check(step["page_moved_px"] > 5, f"{label}: the page did not scroll")
        check(0 <= step["lines_moved"] <= 2, f"{label}: nvim moved {step['lines_moved']} lines on a 20 px wheel")
        check(step["ok"], f"{label}: nvim line is not the line at the click height")
        return step

    def bands():
        # clicks where scrolloff keeps nvim's cursor off the clicked height, then a re-render
        decorate()
        for frac, rerender in ((0.06, False), (0.06, True), (0.28, True), (0.9, False), (0.9, True)):
            label = f"band click {frac}{', re-render' if rerender else ''}"
            time.sleep(1.2)
            move("bands setup", f"{ln('def step_06(x)')}Gzz", record=False)
            time.sleep(1.1)
            r = js(LINE_BELOW % frac)
            reset_counts()
            x, y = r[0] + 10, (r[1] + r[2]) / 2
            click_at(x, y)
            time.sleep(0.5)
            c = nvs()
            rho = (y - r[4]) / (r[5] - r[4])
            res = {"click_ratio": round(rho, 3), "line": c[0], "winline": c[2], "click_winline": int(rho * c[3]) + 1}
            check(nv.eval("getline('.')") == r[3], f"{label}: nvim is not on the clicked line")
            if rerender:
                # the same repin a streamed output, a cell re-render or an image load runs
                y0 = js("scrollY")
                js("(()=>{const i=document.createElement('i'),nb=document.getElementById('notebook');"
                   "nb.append(i);i.remove();dispatchEvent(new Event('resize'))})()")
                time.sleep(0.5)
                res["rerender_page_moved_px"] = round(js("scrollY") - y0, 1)
                check(abs(res["rerender_page_moved_px"]) <= 1, f"{label}: the re-render moved the page off the click")
            res["wheel"] = nudge(label, rho)
            res.update(counts())
            out(label, res)
            check(res["page_cursor_unflagged"] == 0 and res["nvim_sent_unflagged"] == 0, f"{label}: unflagged echo")

    def refused():
        # a click nvim refuses (insert mode) leaves the probe at the cursor's height, through Esc
        decorate()
        for frac in (0.25, 0.75):
            label = f"refused click {frac}"
            time.sleep(1.2)
            move("refused setup", f"{ln('def step_06(x)')}Gzz", record=False)
            time.sleep(1.1)
            before = nvs()
            rho = (before[2] - 0.5) / before[3]
            r = js(LINE_BELOW % frac)
            nv.input("i")
            time.sleep(0.2)
            mode = nv.api.get_mode()["mode"]
            reset_counts()
            click_at(r[0] + 10, (r[1] + r[2]) / 2)
            time.sleep(0.5)
            clicked = nvs()
            nv.input("<Esc>")
            time.sleep(1.3)
            res = {"mode_at_click": mode, "before": before[:3], "after_click": clicked[:3], "posts": counts()["posts"]}
            check(mode == "i", f"{label}: nvim was not in insert mode")
            check(clicked[:2] == before[:2], f"{label}: nvim moved in insert mode")
            res["wheel"] = nudge(label, rho)
            check(abs(res["wheel"]["winline_change"]) <= 1, f"{label}: nvim's cursor jumped to the click height")
            out(label, res)

    def steady():
        decorate()
        move("steady setup", "gg", record=False)
        time.sleep(0.5)
        st = nvs()
        rho = (st[2] - 0.5) / st[3]
        room = js("document.documentElement.scrollHeight-innerHeight-scrollY")
        period, dur = 0.04, 5.0
        dy = max(20, int((room - 400) / (dur / period)))
        reset_counts()
        samples = []
        t0 = time.time()
        k = 0
        while time.time() - t0 < dur:
            cdp_send("Input.dispatchMouseEvent", type="mouseWheel", x=600, y=500, deltaX=0, deltaY=dy)
            k += 1
            samples.append((time.time() - t0, *nvs()[:2]))
            time.sleep(max(0, t0 + k * period - time.time()))
        t_stop = time.time()
        time.sleep(0.6)
        res = counts()
        ys = [s[1] for s in json.loads(js("JSON.stringify(__rec.s)"))]
        lines_seen = [s[1] for s in samples]
        tops = [s[2] for s in samples]
        changes = [s[0] for a, s in zip(samples, samples[1:]) if s[1:] != a[1:]]
        mid = [t for t in changes if 0.5 < t < dur - 0.2]
        gaps = [b - a for a, b in zip(mid, mid[1:])]
        dys = [b - a for a, b in zip(ys, ys[1:])]
        res.update({"wheel_events": k, "wheel_px": dy, "page_scroll_frames": len(ys), "page_travel_px": round(ys[-1] - ys[0]) if ys else 0,
                    "page_reversals": sum(1 for d in dys if d < 0), "nvim_line_travel": lines_seen[-1] - lines_seen[0],
                    "nvim_line_reversals": sum(1 for a, b in zip(lines_seen, lines_seen[1:]) if b < a),
                    "nvim_topline_reversals": sum(1 for a, b in zip(tops, tops[1:]) if b < a),
                    "nvim_changes": len(changes), "nvim_max_gap_ms": round(max(gaps) * 1000) if gaps else None,
                    "nvim_mean_gap_ms": round(sum(gaps) / len(gaps) * 1000) if gaps else None,
                    "stop_to_settle_ms": round((max(changes) - (t_stop - t0)) * 1000) if changes else None})
        # time from each posted line to nvim's cursor reaching it (positions inside outputs map
        # to the cell's trailing lines and are left out)
        t0_ms = t0 * 1000
        lags = []
        for tp, b in json.loads(js("JSON.stringify(__rec.posts)")):
            if "tail" in b:
                continue
            row = starts[b["index"]] + b["line"]
            hit = next((ts for ts, line, _ in samples if ts * 1000 + t0_ms >= tp and line >= row), None)
            if hit is not None:
                lags.append(hit * 1000 + t0_ms - tp)
        lags.sort()
        res.update({"line_posts": len(lags), "lag_ms_max": round(lags[-1]) if lags else None,
                    "lag_ms_p95": round(lags[int(len(lags) * 0.95)]) if lags else None,
                    "lag_ms_mean": round(sum(lags) / len(lags)) if lags else None})
        res["after"] = still(1.5)
        res["end"] = follows(nvs(), rho)
        out("steady 5 s wheel", res)
        check(res["page_reversals"] == 0 and res["nvim_line_reversals"] == 0 and res["nvim_topline_reversals"] == 0,
              "steady: something scrolled backwards")
        check(res["page_cursor_unflagged"] == 0 and res["nvim_sent_unflagged"] == 0, "steady: unflagged echoes")
        check(res["lag_ms_max"] is not None and res["lag_ms_max"] <= 150, "steady: nvim lagged behind the page")
        check(not res["after"]["page_changes"] and not res["after"]["nvim_moved"], "steady: something moved after the wheel stopped")
        check(res["end"]["ok"], "steady: nvim line is not the line at the cursor height")

    def modes():
        decorate()
        res = {}
        for mode in ("forward", "off", "both"):
            nv.command(f"IpynbPeekSync {mode}")
            move("modes setup", f"{ln('def step_10(x)')}Gzz", record=False)
            time.sleep(1.1)
            before = nvs()
            reset_counts()
            cdp("Input.dispatchMouseEvent", type="mouseWheel", x=600, y=500, deltaX=0, deltaY=400)
            time.sleep(0.8)
            res[mode] = {"nvim_moved": nvs()[:2] != before[:2], "posts": counts()["posts"],
                         "marked": js("!!document.querySelector('#notebook .on')")}
        out("sync modes, one wheel each", res)
        check(not res["forward"]["nvim_moved"] and not res["forward"]["posts"], "modes: forward followed the page")
        check(not res["off"]["nvim_moved"] and not res["off"]["posts"] and not res["off"]["marked"], "modes: off followed or marked")
        check(res["both"]["nvim_moved"], "modes: both did not follow")

    def clicks_at(x, y, times):
        for n in range(1, times + 1):
            cdp("Input.dispatchMouseEvent", type="mousePressed", x=x, y=y, button="left", buttons=1, clickCount=n)
            cdp("Input.dispatchMouseEvent", type="mouseReleased", x=x, y=y, button="left", buttons=0, clickCount=n)

    def focus():
        # a double click moves nvim like a click and makes the notebook window current under
        # every line_sync; an output stands for its cell's first code line, a link does nothing
        decorate()
        nv.exec_lua("""_G.focused = {}
            vim.api.nvim_create_autocmd("User", { pattern = "IpynbPeekFocus", callback = function(ev)
              table.insert(_G.focused, { ev.data.cell, ev.data.line, vim.api.nvim_get_current_buf() == ev.data.bufnr })
            end })""")
        js("addEventListener('click',e=>e.target.closest('a[href]')&&e.preventDefault(),true)")
        find = """(function(sel,txt){const e=[...document.querySelectorAll(sel)].find(e=>e.textContent.includes(txt));
            if(!e)return null;const r=e.getBoundingClientRect();return [r.left,r.right,r.top,r.bottom]})(%s,%s)"""
        # mode, target, selector, text in it, line nvim should land on (None: stays), line to start from
        first = starts[1] + 1
        cases = [("both", "code line", "#cell-1 .ln", "y = x * 5 +", ln("y = x * 5 +"), ln("def step_07(x)")),
                 ("forward", "code line", "#cell-1 .ln", "y = x * 6 +", ln("y = x * 6 +"), ln("def step_04(x)")),
                 ("off", "code line", "#cell-1 .ln", "y = x * 7 +", ln("y = x * 7 +"), ln("def step_05(x)")),
                 ("both", "markdown bullet", "#cell-3 li", "tok10", ln("tok10"), ln("tok07")),
                 ("both", "stream output", "#cell-1 .cell-outputs", "done", first, ln('print("done")')),
                 ("both", "plot link", "#cell-2 .cell-outputs img", "", None, ln("print('plotted')"))]
        nb_win = nv.eval("win_getid()")
        nv.command("belowright vsplit | enew")
        other = nv.eval("win_getid()")
        for mode, label, sel, txt, want, setup in cases:
            label = f"double click {label}, {mode}"
            nv.command(f"IpynbPeekSync {mode}")
            nv.command(f"call win_gotoid({nb_win})")
            move("focus setup", f"{setup}Gzz", record=False)
            nv.command(f"call win_gotoid({other})")
            time.sleep(1.1)
            r = js(find % (json.dumps(sel), json.dumps(txt)))
            if r is None:
                check(False, f"{label}: element not found")
                continue
            before, seen, y0 = nv.eval(f"line('.', {nb_win})"), len(nv.exec_lua("return _G.focused")), js("scrollY")
            reset_counts()
            x, y = r[0] + 8, (r[2] + min(r[3], r[2] + 40)) / 2
            clicks_at(x, y, 2)
            time.sleep(0.9)
            got = nv.exec_lua("return _G.focused")[seen:]
            posts = json.loads(js("JSON.stringify(__rec.posts)"))
            sent = nv.exec_lua("return _G.sent_cursor")
            res = {"before": before, "after": nv.eval(f"line('.', {nb_win})"), "current_is_notebook": nv.eval("win_getid()") == nb_win,
                   "events": got, "actions": [p[1]["action"] for p in posts], "sent": sent,
                   "page_moved_px": round(js("scrollY") - y0, 1), "selected": js("getSelection().toString()")}
            res.update(counts())
            out(label, res)
            if want is None:
                check(not posts and not got and res["after"] == before, f"{label}: the link asked nvim to move")
                check(not res["current_is_notebook"], f"{label}: the link focused the notebook")
                continue
            check(res["after"] == want, f"{label}: nvim at {res['after']}, wanted {want}")
            check(res["current_is_notebook"], f"{label}: the notebook window is not current")
            check(len(got) == 1 and got[0][1] == want and got[0][2], f"{label}: IpynbPeekFocus {got}")
            check(res["actions"] == (["click", "focus"] if mode == "both" and want != first else ["focus"]),
                  f"{label}: posted {res['actions']}")
            # the first click and the double click land on the same line: nvim moves once
            check(len({tuple(c[1:]) for c in sent}) == 1, f"{label}: nvim jumped twice {sent}")
            check(abs(res["page_moved_px"]) <= 1, f"{label}: the page scrolled")
            check(not res["selected"], f"{label}: the double click left a selection")
            # cell-level sync sends no line, so there is no echo to flag
            check(mode == "off" or res["page_cursor_unflagged"] == 0, f"{label}: unflagged echo")
        # a triple click selects its paragraph and asks for no focus; in both its first click moves nvim
        for mode in ("both", "forward"):
            label = f"triple click code line, {mode}"
            nv.command(f"IpynbPeekSync {mode}")
            nv.command(f"call win_gotoid({nb_win})")
            move("focus setup", f"{ln('def step_03(x)')}Gzz", record=False)
            nv.command(f"call win_gotoid({other})")
            time.sleep(1.1)
            r = js(find % (json.dumps("#cell-1 .ln"), json.dumps("y = x * 4 +")))
            if r is None:
                check(False, f"{label}: element not found")
                continue
            seen = len(nv.exec_lua("return _G.focused"))
            reset_counts()
            clicks_at(r[0] + 8, (r[2] + r[3]) / 2, 3)
            time.sleep(0.9)
            posts = json.loads(js("JSON.stringify(__rec.posts)"))
            res = {"after": nv.eval(f"line('.', {nb_win})"), "current_is_notebook": nv.eval("win_getid()") == nb_win,
                   "events": nv.exec_lua("return _G.focused")[seen:], "actions": [p[1]["action"] for p in posts],
                   "selected": js("getSelection().toString()")}
            out(label, res)
            check(res["actions"] == (["click"] if mode == "both" else []), f"{label}: posted {res['actions']}")
            check(not res["events"], f"{label}: IpynbPeekFocus {res['events']}")
            check(mode == "both" or not res["current_is_notebook"], f"{label}: the notebook window became current")
            check(res["selected"].strip(), f"{label}: nothing selected")
        nv.command("IpynbPeekSync both")
        nv.command(f"call win_gotoid({nb_win}) | only")

    if not LINE_SYNC:
        ONLY = {"reader"}
    for fn in (positions, typings, kernel, motions, reload, present, reader, drain_posts, follow, steady, modes, click, bands,
               refused, focus):
        if ONLY and fn.__name__ not in ONLY:
            continue
        if fn is drain_posts:
            drain_posts()
            out("reader actions posted by the nvim-driven phases", stray_posts)
            check(not stray_posts, "the page moved nvim during nvim-driven phases")
            continue
        try:
            fn()
        except Exception:
            check(False, f"{fn.__name__} crashed")
            print(traceback.format_exc(), flush=True)
    measured = [r for r in rows if r["err_px"] is not None and not r["clamp"]]
    if measured:
        errs = [abs(r["err_px"]) for r in measured]
        out("summary", {"positions": len(rows), "measured_unclamped": len(measured), "max_err_px": max(errs),
                        "mean_err_px": round(sum(errs) / len(errs), 2),
                        "text_ok": sum(1 for r in rows if r.get("text_ok")),
                        "text_checked": sum(1 for r in rows if "text_ok" in r)})
    js("0")
    out("console errors", console)
    check(not console, "console errors on the page")
finally:
    kids = []
    if nvp:
        try:
            kids = subprocess.run(["pgrep", "-P", str(nvp.pid)], capture_output=True, text=True).stdout.split()
            kids += [k2 for k in kids for k2 in
                     subprocess.run(["pgrep", "-P", k], capture_output=True, text=True).stdout.split()]
        except Exception:
            pass
    try:
        if nv:
            nv.command("IpynbPeekClose")
            time.sleep(0.5)
            nv.command("qa!")
    except Exception:
        pass
    try:
        if ws:
            ws.close()
    except Exception:
        pass
    for p in (chrome, nvp):
        if p:
            p.terminate()
            try:
                p.wait(timeout=5)
            except Exception:
                p.kill()
    for pid in kids:
        try:
            os.kill(int(pid), 15)
        except (ProcessLookupError, ValueError):
            pass
    print(f"## stopped (work dir {D})", flush=True)

print("FAILED: " + "; ".join(failures) if failures else "OK", flush=True)
sys.exit(1 if failures else 0)
