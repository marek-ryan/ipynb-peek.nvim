// Eased line-level scroll sync on top of the page's jump to the line anchor:
// interpolates inside and between anchors, glides instead of jumping, keeps
// hands off for a moment after the reader scrolls and marks the cursor line.
// Without this file the page falls back to its built-in scroll.
(() => {
  const nb = document.getElementById("notebook");
  const bar = document.querySelector("header.bar");
  const still = matchMedia("(prefers-reduced-motion:reduce)");
  const TAU = 40; // glide time constant, ms
  const HOLD = 1000; // hands off this long after the reader scrolls, ms
  let cur, cell, pos = 0, last = 0, raf = 0, own = -1, held = 0, synced = false;

  // a code line's highlight spans the code box, an empty line included
  document.head.append(Object.assign(document.createElement("style"), {
    textContent: ".on{background:color-mix(in srgb,var(--accent) 13%,transparent);border-radius:2px}" +
      ".ln.on{display:inline-block;width:100%;min-height:1lh;vertical-align:top}",
  }));

  const span = a => [+a.dataset.l, +(a.dataset.e || a.dataset.l)];

  // Visible anchors around line n: p starts at or before it, q after it.
  // Anchors without a box (present mode, closed details) do not count.
  const around = n => {
    let p = null, q = null;
    for (const a of cell.querySelectorAll("[data-l]")) {
      if (!a.getClientRects().length) continue;
      if (+a.dataset.l > n) { q = a; break; }
      p = a;
    }
    return [p, q];
  };

  // Viewport y of the middle of the cursor line. Lines without an anchor (cell
  // marker, blank, trailing) are interpolated between the neighboring anchors
  // or the cell edges, so the outputs under a cell get their share of the travel.
  const lineY = () => {
    const n = cur.line, [p, q] = around(n), box = cell.getBoundingClientRect();
    let s0 = 0, y0 = box.top, s1 = Math.max(cur.lines, n) + 1, y1 = box.bottom;
    if (p) {
      const [a, b] = span(p), r = p.getBoundingClientRect();
      if (n <= b) return r.top + (n + .5 - a) / (b + 1 - a) * r.height;
      s0 = b + 1; y0 = r.bottom;
    }
    if (q) { s1 = +q.dataset.l; y1 = q.getBoundingClientRect().top; }
    return y0 + (n + .5 - s0) / (s1 - s0) * (y1 - y0);
  };

  const goal = () => {
    const top = bar ? bar.getBoundingClientRect().bottom : 0;
    const y = scrollY + lineY() - top - cur.ratio * (innerHeight - top);
    return Math.max(0, Math.min(y, document.documentElement.scrollHeight - innerHeight));
  };

  const put = y => { scrollTo({ top: y, behavior: "instant" }); own = scrollY; };

  const stop = () => { cancelAnimationFrame(raf); raf = 0; };

  const jump = () => { stop(); put(pos = goal()); synced = true; };

  const step = t => {
    raf = 0;
    if (!cell.isConnected) return;
    const to = goal(), far = innerHeight * .6;
    let d = to - pos;
    // long trips skip ahead so the glide never takes more than a few frames
    if (Math.abs(d) > far) { pos = to - Math.sign(d) * far; d = to - pos; }
    if (Math.abs(d) < .75) { put(to); synced = true; return; }
    pos += d * (1 - Math.exp(-Math.max(1, Math.min(t - last, 100)) / TAU));
    last = t;
    put(pos);
    raf = requestAnimationFrame(step);
  };

  const glide = () => {
    synced = false;
    if (raf) return;
    pos = scrollY;
    last = performance.now() - 16;
    step(performance.now());
  };

  const locate = () => {
    cell = cur && nb.querySelector(":scope>#cell-" + cur.index);
    if (!cell) return false;
    nb.querySelectorAll(".on").forEach(e => e.classList.remove("on"));
    const [p] = around(cur.line);
    if (p && cur.line <= span(p)[1]) p.classList.add("on");
    return true;
  };

  const hold = () => { held = performance.now() + HOLD; synced = false; stop(); };

  // Called by the page's cursor handler instead of its own scroll.
  self.Y = d => {
    if (!d) return;
    const first = !cur;
    cur = d;
    if (!locate() || performance.now() < held) return;
    first || document.hidden || still.matches ? jump() : glide();
  };

  // A re-render or a streamed output keeps a pinned line pinned, but never
  // grabs the page back from a reader who scrolled away.
  const repin = () => cur && locate() && synced && !raf && jump();
  new MutationObserver(repin).observe(nb, { childList: true });
  nb.addEventListener("load", repin, true);
  addEventListener("resize", repin);
  addEventListener("wheel", hold, { passive: true });
  addEventListener("touchmove", hold, { passive: true });
  addEventListener("keydown", e => /^(Arrow|Page|Home|End| $)/.test(e.key) && hold());
  addEventListener("scroll", () => {
    if (Math.abs(scrollY - own) < 2) return;
    // Wheel, touch and keys stop a glide before their scroll lands, so a shift
    // mid-glide (scroll anchoring under streamed output) is layout: glide on
    // from there. So is a shift that left a pinned line in place.
    if (raf) pos = own = scrollY;
    else if (synced && cell && cell.isConnected && Math.abs(goal() - scrollY) < 2) own = scrollY;
    else hold();
  }, { passive: true });
})();
