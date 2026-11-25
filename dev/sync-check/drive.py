"""Scroll-sync check: headless nvim (pynvim) drives the plugin, headless chromium (CDP) reads the preview.

    uv run --no-project --with pynvim --with websockets python dev/sync-check/drive.py [phase ...]

IPYNB_PEEK_PYTHON: kernel/server python (needs jupyter_client, ipykernel; matplotlib not required).
SYNC_CHECK_DIR: work dir (default: a fresh temp dir). CHROMIUM: browser binary (default: chromium).
IPYNB_PEEK_ROOT: plugin checkout to test (default: this one). SYNC_CHECK_LINE_SYNC=0: cell-level sync
(run the reader phase only). Exits 1 when a check fails.
Phases: positions typings kernel motions reload present reader.
"""
import base64
import json
import os
import re
import shutil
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
        m = json.loads(ws.recv())
        if m.get("id") == _id:
            return m.get("result", m)
        if m.get("method") == "Runtime.exceptionThrown":
            console.append(m["params"]["exceptionDetails"].get("exception", {}).get("description", "exception"))
        elif m.get("method") == "Log.entryAdded" and m["params"]["entry"]["level"] == "error" \
                and not m["params"]["entry"].get("url", "").split("?")[0].endswith("/favicon.ico"):
            console.append(m["params"]["entry"]["text"])
        elif m.get("method") == "Runtime.consoleAPICalled" and m["params"]["type"] == "error":
            console.append(str(m["params"]["args"]))


def js(expr):
    r = cdp("Runtime.evaluate", expression=expr, returnByValue=True)
    return r.get("result", {}).get("value", r)


REC = """(()=>{const R=window.__rec={s:[],last:scrollY};
(function loop(){const y=scrollY;if(y!==R.last){R.s.push([Date.now(),y]);R.last=y;}requestAnimationFrame(loop);})();
return typeof self.Y})()"""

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
        url = nv.exec_lua('return require("ipynb-peek.server").url')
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

    def reload():
        move("reload setup", f"{ln('tok25')}Gzz", record=False)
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

    if not LINE_SYNC:
        ONLY = {"reader"}
    for fn in (positions, typings, kernel, motions, reload, present, reader):
        if ONLY and fn.__name__ not in ONLY:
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
