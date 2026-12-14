(() => {
  'use strict';

  /* Links. Paste the real URLs here; an empty one shows a short "not live yet" note instead.
     In `donate`, {amount} is replaced with the amount the visitor picked (e.g. https://example.com/donate?amount={amount}). */
  const LINKS = {
    download: '',
    github: 'https://github.com/satyam-mishra-pce/tonedown',
    donate: 'https://github.com/sponsors/satyam-mishra-pce/sponsorships?frequency=one-time&amount={amount}',
  };
  const NOT_READY = {
    download: "The download link isn't live yet.",
    github: "The GitHub link isn't live yet.",
    donate: "The donation link isn't live yet. Thank you for wanting to.",
  };

  // ---------------------------------------------------------------- helpers

  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => [...r.querySelectorAll(s)];
  const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
  const lerp = (a, b, t) => a + (b - a) * t;
  const smooth = (a, b, x) => { const t = clamp((x - a) / (b - a), 0, 1); return t * t * (3 - 2 * t); };
  const easeOut = (t) => 1 - Math.pow(1 - t, 3);
  const hash = (n) => { const s = Math.sin(n * 127.1 + 311.7) * 43758.5453; return s - Math.floor(s); };
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const reduceQuery = matchMedia('(prefers-reduced-motion: reduce)');
  let reduce = reduceQuery.matches;
  const BEEP = '#ff6b57'; // the app's bleep coral (Glyph.swift)
  const FONT = getComputedStyle(document.body).fontFamily;
  const NS = 'http://www.w3.org/2000/svg';

  function rr(ctx, x, y, w, h, r) {
    ctx.beginPath();
    if (w <= 0 || h <= 0) return;
    r = Math.max(0, Math.min(r, w / 2, h / 2));
    ctx.moveTo(x + r, y);
    ctx.arcTo(x + w, y, x + w, y + h, r);
    ctx.arcTo(x + w, y + h, x, y + h, r);
    ctx.arcTo(x, y + h, x, y, r);
    ctx.arcTo(x, y, x + w, y, r);
    ctx.closePath();
  }

  function fitCanvas(canvas) {
    const r = canvas.getBoundingClientRect();
    if (!r.width || !r.height) return null;
    const dpr = Math.min(2, window.devicePixelRatio || 1);
    const w = Math.round(r.width * dpr), h = Math.round(r.height * dpr);
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    const ctx = canvas.getContext('2d');
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    return { ctx, w: r.width, h: r.height };
  }

  /** rAF loop that runs only while wanted (in view) and while the tab is visible. */
  class Loop {
    constructor(fn) {
      this.fn = fn; this.want = false; this.running = false; this.raf = 0; this.last = 0;
      this.tick = this.tick.bind(this);
      Loop.all.push(this);
    }
    set(want) { this.want = want; this.sync(); }
    sync() {
      const go = this.want && !document.hidden;
      if (go && !this.running) { this.running = true; this.last = performance.now(); this.raf = requestAnimationFrame(this.tick); }
      else if (!go && this.running) { this.running = false; cancelAnimationFrame(this.raf); }
    }
    tick(t) {
      if (!this.running) return;
      const dt = Math.min(0.05, Math.max(0, (t - this.last) / 1000));
      this.last = t;
      this.fn(dt, t);
      this.raf = requestAnimationFrame(this.tick);
    }
  }
  Loop.all = [];
  document.addEventListener('visibilitychange', () => Loop.all.forEach((l) => l.sync()));

  function inView(el, cb, rootMargin = '0px') {
    const io = new IntersectionObserver((entries) => entries.forEach((e) => cb(e.isIntersecting)), { rootMargin });
    io.observe(el);
    return io;
  }

  // ---------------------------------------------------------------- shared state

  const state = { sound: false, mode: 'beep', bleeped: 0, amount: 5 };
  const bus = {};
  const on = (e, f) => (bus[e] || (bus[e] = [])).push(f);
  const emit = (e, d) => (bus[e] || []).forEach((f) => f(d));

  // ---------------------------------------------------------------- sound

  let actx = null;
  function audio() {
    if (!actx) {
      const AC = window.AudioContext || window.webkitAudioContext;
      if (!AC) return null;
      actx = new AC();
    }
    if (actx.state === 'suspended') actx.resume();
    return actx;
  }
  /** The 1 kHz beep, short fades so it doesn't click. */
  function beep(duration = 0.4) {
    const ctx = audio();
    if (!ctx) return;
    const t = ctx.currentTime + 0.01, d = Math.max(0.12, duration);
    const osc = ctx.createOscillator(), gain = ctx.createGain();
    osc.type = 'sine';
    osc.frequency.value = 1000;
    gain.gain.setValueAtTime(0, t);
    gain.gain.linearRampToValueAtTime(0.06, t + 0.008);
    gain.gain.setValueAtTime(0.06, t + d - 0.015);
    gain.gain.linearRampToValueAtTime(0, t + d);
    osc.connect(gain).connect(ctx.destination);
    osc.start(t);
    osc.stop(t + d + 0.03);
  }

  // ---------------------------------------------------------------- toast + links

  const toastEl = $('[data-toast]');
  let toastTimer = 0;
  function toast(message) {
    clearTimeout(toastTimer);
    toastEl.textContent = message;
    toastEl.classList.remove('leaving');
    toastEl.hidden = false;
    toastEl.style.animation = 'none';
    void toastEl.offsetHeight;
    toastEl.style.animation = '';
    toastTimer = setTimeout(() => {
      toastEl.classList.add('leaving');
      toastTimer = setTimeout(() => { toastEl.hidden = true; toastEl.classList.remove('leaving'); }, 260);
    }, 3200);
  }

  function linkFor(key) {
    const url = LINKS[key];
    if (!url) return '';
    return key === 'donate' ? url.replace('{amount}', String(state.amount)) : url;
  }
  function applyLinks() {
    $$('[data-link]').forEach((a) => {
      const url = linkFor(a.dataset.link);
      if (!url) return;
      a.href = url;
      if (/^https?:/i.test(url)) { a.target = '_blank'; a.rel = 'noopener'; }
    });
  }
  document.addEventListener('click', (e) => {
    const a = e.target.closest('[data-link]');
    if (!a) return;
    const key = a.dataset.link;
    if (!LINKS[key]) { e.preventDefault(); toast(NOT_READY[key] || 'Coming soon.'); }
    else if (key === 'donate') a.href = linkFor(key);
  });
  applyLinks();

  // ---------------------------------------------------------------- the delay line

  // ToneDown's defaults (ToneDownSettings / DetectorConfiguration).
  const DELAY = 2.0, HOP = 0.3, GUARD = 0.12, PAD_BEFORE = 0.06, PAD_AFTER = 0.08;

  /** Turns lines of dialogue into timed words. `{x***}` marks a word on the list (already masked). */
  function buildScript(lines, opts = {}) {
    const words = [], lineIdx = [];
    let t = opts.start ?? 0.3, n = 0;
    lines.forEach((line, li) => {
      const idx = [], tokens = line.split(' ');
      tokens.forEach((tok, ti) => {
        const m = tok.match(/^\{([^}]+)\}(.*)$/);
        const flagged = !!m;
        const core = flagged ? m[1] : tok.replace(/[^A-Za-z']+$/, '');
        const tail = flagged ? m[2] : tok.slice(core.length);
        const letters = core.replace(/[^A-Za-z*']/g, '').length;
        const dur = clamp(0.11 + letters * 0.058, 0.16, 0.58) * (flagged ? 1.12 : 1);
        const w = { i: n, core, tail, flagged, line: li, t0: t, t1: t + dur, syl: Math.max(1, Math.round(letters / 3)), loud: flagged ? 1 : 0.66 + 0.3 * hash(n * 7.1) };
        // The detector re-reads every HOP seconds and leaves words near the window's end to the next pass.
        w.seen = Math.ceil((w.t1 + GUARD) / HOP) * HOP + 0.035 + 0.03 * hash(n * 3.3);
        w.m0 = w.t0 - PAD_BEFORE;
        w.m1 = w.t1 + PAD_AFTER;
        words.push(w); idx.push(n); n++;
        t = w.t1 + 0.075;
        if (/[,;]$/.test(tail)) t += 0.2;
        else if (/[.?!]$/.test(tail) && ti < tokens.length - 1) t += 0.3;
      });
      lineIdx.push(idx);
      t += opts.lineGap ?? 0.95;
    });
    const length = t, R = 200, table = new Float32Array(Math.ceil(length * R) + 2);
    for (const w of words) {
      for (let k = Math.floor(w.t0 * R); k <= Math.ceil(w.t1 * R) && k < table.length; k++) {
        const u = clamp((k / R - w.t0) / (w.t1 - w.t0), 0, 1);
        const env = Math.pow(Math.sin(Math.PI * u), 0.65) * (0.62 + 0.38 * Math.abs(Math.sin(Math.PI * u * w.syl)));
        table[k] = Math.max(table[k], env * w.loud);
      }
    }
    return { words, lines: lineIdx, length, table, R };
  }

  function ampAt(S, t, loop) {
    if (t < 0) return 0;
    const tt = loop ? t % S.length : t;
    if (tt >= S.length) return 0;
    const k = tt * S.R, k0 = Math.floor(k);
    return lerp(S.table[k0] || 0, S.table[k0 + 1] || 0, k - k0);
  }

  const WAVE_I = '<svg class="i wave-i" aria-hidden="true"><use href="#i-wave"/></svg><svg class="i mute-i" aria-hidden="true"><use href="#i-mute"/></svg>';

  class DelayLine {
    constructor(root, script, opts = {}) {
      this.root = root;
      this.S = script;
      this.canvas = $('canvas', root);
      this.o = Object.assign({ loop: false, seconds: (w) => clamp(w / 200, 3.9, 6.2), inset: 30, labelPps: 150, leads: false, caption: null }, opts);
      this.now = 0;
      this.prevPlay = null;
      this.windowAlpha = 0;
      this.passGlow = 0;
      this.visible = false;
      this.capKey = '';
      this.capSpans = [];
      this.counted = new Set();
      new ResizeObserver(() => { this.layout(); this.draw(); }).observe(this.canvas);
    }

    layout() {
      const fit = fitCanvas(this.canvas);
      if (!fit) return;
      Object.assign(this, fit);
      this.listenX = this.w - this.o.inset;
      this.pps = this.listenX / this.o.seconds(this.w);
      this.playX = this.listenX - DELAY * this.pps;
      this.small = this.w < 520;
      this.top = 42;
      this.labelY = this.h - (this.o.leads ? 40 : 17);
      this.bottom = this.labelY - 24;
      this.cy = (this.top + this.bottom) / 2;
      this.amp = (this.bottom - this.top) / 2 - 3;
      this.barW = this.small ? 2 : 3;
      this.gap = this.small ? 2 : 2.4;
      const g = this.ctx.createLinearGradient(0, 0, this.playX, 0);
      g.addColorStop(0, 'rgba(245,245,247,0)');
      g.addColorStop(clamp(110 / Math.max(this.playX, 1), 0.05, 0.9), 'rgba(245,245,247,0.32)');
      g.addColorStop(1, 'rgba(245,245,247,0.5)');
      this.playedStyle = g;
      this.root.style.setProperty('--play-x', `${this.playX}px`);
      this.root.style.setProperty('--listen-x', `${this.listenX + 8}px`);
      this.root.style.setProperty('--band-x', `${(this.playX + this.listenX) / 2}px`);
      this.root.toggleAttribute('data-narrow', this.listenX - this.playX < 300);
    }

    occurrences(t0, t1) {
      const S = this.S, out = [];
      if (!this.o.loop) {
        for (const w of S.words) if (w.m1 + 0.6 >= t0 && w.m0 - 0.2 <= t1) out.push({ w, off: 0, id: w.i });
        return out;
      }
      const L = S.length;
      for (let j = Math.max(0, Math.floor(t0 / L) - 1); j <= Math.floor(t1 / L); j++) {
        const off = j * L;
        for (const w of S.words) if (w.m1 + off + 0.6 >= t0 && w.m0 + off - 0.2 <= t1) out.push({ w, off, id: j * 1000 + w.i });
      }
      return out;
    }

    /** Detects marked words crossing the play head: counts them for the jar, beeps if sound is on. */
    fire() {
      const play = this.now - DELAY;
      const prev = this.prevPlay;
      this.prevPlay = play;
      if (prev === null || play <= prev) return;
      for (const o of this.occurrences(prev - 1, play + 0.1)) {
        if (!o.w.flagged) continue;
        const start = o.w.m0 + o.off;
        if (prev < start && play >= start) {
          if (!this.counted.has(o.id)) { this.counted.add(o.id); state.bleeped++; emit('bleep'); }
          if (this.visible && state.sound && state.mode === 'beep' && play - start < 0.15) beep(o.w.m1 - o.w.m0);
        }
      }
    }

    draw() {
      const { ctx, w } = this;
      if (!ctx) return;
      ctx.clearRect(0, 0, w, this.h);
      const now = this.now, pps = this.pps, L = this.listenX, play = now - DELAY;
      const X = (t) => L - (now - t) * pps;
      const tLeft = now - L / pps - 0.3;
      const occ = this.occurrences(tLeft, now + 0.1);
      const marks = occ.filter((o) => o.w.flagged && now >= o.w.seen + o.off);
      const bandTop = this.top - 10, bandH = this.bottom - this.top + 20;
      const fadeX = (x) => clamp((x - 6) / 130, 0, 1);

      // the head start: everything heard but not yet played
      ctx.fillStyle = 'rgba(255,255,255,0.055)';
      rr(ctx, this.playX, bandTop, L - this.playX + 16, bandH, 14);
      ctx.fill();

      // the 2.5 s the speech model re-reads on every pass
      if (this.windowAlpha > 0.002) {
        const x0 = Math.max(2, X(now - 2.5));
        ctx.fillStyle = `rgba(255,255,255,${(0.045 + 0.1 * this.passGlow) * this.windowAlpha})`;
        rr(ctx, x0, bandTop - 6, L + 22 - x0, bandH + 12, 18);
        ctx.fill();
      }

      // marked stretches
      for (const o of marks) {
        const g = easeOut(clamp((now - (o.w.seen + o.off)) / 0.4, 0, 1));
        const xa = X(o.w.m0 + o.off), xb = X(o.w.m1 + o.off), cx = (xa + xb) / 2, half = ((xb - xa) / 2 + 5) * g;
        ctx.fillStyle = `rgba(255,107,87,${0.2 * g * fadeX(cx)})`;
        rr(ctx, cx - half, bandTop + 5, half * 2, bandH - 10, 10);
        ctx.fill();
      }

      // the waveform
      const dt = (this.barW + this.gap) / pps;
      const k0 = Math.floor(tLeft / dt), k1 = Math.floor(now / dt);
      const played = new Path2D(), pending = new Path2D(), marked = new Path2D();
      for (let k = k0; k <= k1; k++) {
        const tk = (k + 0.5) * dt;
        if (tk > now) break;
        const x = X(tk);
        if (x < -4) continue;
        let a = ampAt(this.S, tk, this.o.loop);
        a = a > 0.01 ? a * (0.55 + 0.45 * hash(k)) : 0;
        const grow = clamp((now - tk) / 0.07, 0, 1);
        const hh = Math.max(1.2, (a + 0.03 + 0.03 * hash(k * 1.7)) * this.amp * grow);
        let mk = false;
        for (const o of marks) if (tk >= o.w.m0 + o.off && tk <= o.w.m1 + o.off) { mk = true; break; }
        if (mk && tk <= play) continue; // already replaced by the beep
        const p = mk ? marked : tk <= play ? played : pending;
        p.moveTo(x, this.cy - hh);
        p.lineTo(x, this.cy + hh);
      }
      ctx.lineCap = 'round';
      ctx.lineWidth = this.barW;
      ctx.strokeStyle = this.playedStyle; ctx.stroke(played);
      ctx.strokeStyle = 'rgba(245,245,247,0.92)'; ctx.stroke(pending);
      ctx.strokeStyle = BEEP; ctx.stroke(marked);

      // what came out of the speakers instead: a tone, or nothing
      for (const o of marks) {
        const a = o.w.m0 + o.off, b = Math.min(o.w.m1 + o.off, play);
        if (b <= a) continue;
        const xa = X(a), xb = X(b), xEnd = X(o.w.m1 + o.off);
        ctx.globalAlpha = fadeX((xa + xb) / 2);
        ctx.beginPath();
        if (state.mode === 'beep') {
          const A = this.amp * 0.62, lam = this.small ? 7 : 9;
          for (let x = xa; x <= xb + 0.01; x += 1) {
            const taper = clamp(Math.min((x - xa) / 6, (xEnd - x) / 6), 0, 1);
            const y = this.cy + Math.sin(((x - xa) / lam) * Math.PI * 2) * A * taper;
            if (x === xa) ctx.moveTo(x, y); else ctx.lineTo(x, y);
          }
          ctx.strokeStyle = BEEP;
        } else {
          ctx.moveTo(xa + 2, this.cy);
          ctx.lineTo(Math.max(xa + 2, xb - 2), this.cy);
          ctx.strokeStyle = 'rgba(255,107,87,0.6)';
        }
        ctx.lineWidth = 2;
        ctx.lineJoin = 'round';
        ctx.stroke();
        ctx.globalAlpha = 1;
      }

      // heads
      ctx.fillStyle = '#f5f5f7';
      rr(ctx, this.playX - 1.25, bandTop - 2, 2.5, bandH + 4, 1.25);
      ctx.fill();
      ctx.fillStyle = 'rgba(245,245,247,0.3)';
      rr(ctx, L + 6, bandTop + 8, 2, bandH - 16, 1);
      ctx.fill();

      // words: a placeholder once heard, the word once read, masked and orange if it's on the list
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      const fs = this.small ? 11.5 : 12.5;
      const dense = pps < this.o.labelPps;
      for (const o of occ) {
        const wd = o.w, off = o.off;
        if (now < wd.t1 + off) continue;
        const xa = X(wd.t0 + off), xb = X(wd.t1 + off), cx = (xa + xb) / 2;
        if (cx < -60 || cx > w + 60) continue;
        const fade = cx < this.playX ? 0.35 + 0.45 * fadeX(cx) : 1;
        if (now < wd.seen + off) {
          if (dense && !wd.flagged) continue;
          const pw = Math.max(10, (xb - xa) * 0.7);
          ctx.fillStyle = `rgba(255,255,255,${0.16 * fade})`;
          rr(ctx, cx - pw / 2, this.labelY - 3, pw, 6, 3);
          ctx.fill();
          continue;
        }
        const k = clamp((now - (wd.seen + off)) / 0.3, 0, 1);
        if (wd.flagged) {
          ctx.font = `600 ${fs}px ${FONT}`;
          const tw = ctx.measureText(wd.core).width + 18;
          ctx.globalAlpha = k * fade;
          ctx.fillStyle = BEEP;
          rr(ctx, cx - tw / 2, this.labelY - 11, tw, 22, 11);
          ctx.fill();
          ctx.fillStyle = '#1d1d1f';
          ctx.fillText(wd.core, cx, this.labelY + 0.5);
          if (this.o.leads) {
            const lead = wd.m0 + off + DELAY - (wd.seen + off);
            const la = k * (1 - smooth(wd.m0 + off + DELAY - 0.1, wd.m0 + off + DELAY + 0.4, now));
            if (la > 0.01) {
              ctx.globalAlpha = la;
              ctx.font = `500 ${fs}px ${FONT}`;
              ctx.fillStyle = BEEP;
              ctx.fillText(`caught ${lead.toFixed(1)} s early`, cx, this.labelY + 24);
            }
          }
          ctx.globalAlpha = 1;
        } else if (!dense) {
          ctx.font = `500 ${fs}px ${FONT}`;
          ctx.globalAlpha = k * fade;
          ctx.fillStyle = '#a1a1a6';
          ctx.fillText(wd.core, cx, this.labelY + 1 + (1 - k) * 4);
          ctx.globalAlpha = 1;
        }
      }
    }

    /** "You hear": the line at the play head. Words ToneDown has read but not yet played sit dim. */
    caption() {
      const el = this.o.caption;
      if (!el) return;
      const S = this.S, now = this.now, play = now - DELAY;
      let j = 0, li = 0;
      if (this.o.loop) {
        j = Math.floor(Math.max(0, play) / S.length);
      }
      const local = play - j * S.length;
      for (let i = 0; i < S.lines.length; i++) if (S.words[S.lines[i][0]].t0 <= local) li = i;
      const off = j * S.length, key = `${j}:${li}`;
      if (key !== this.capKey) {
        this.capKey = key;
        el.innerHTML = S.lines[li].map((i) => {
          const wd = S.words[i];
          return wd.flagged
            ? `<span class="w"><span class="bleep">${WAVE_I}${esc(wd.core)}</span>${esc(wd.tail)}</span>`
            : `<span class="w">${esc(wd.core + wd.tail)}</span>`;
        }).join(' ');
        this.capSpans = $$('.w', el).map((span, n) => ({ span, w: S.words[S.lines[li][n]], cls: '' }));
      }
      for (const c of this.capSpans) {
        const cls = play >= c.w.t0 + off ? 'on' : now >= c.w.seen + off ? 'ahead' : '';
        if (cls !== c.cls) { c.cls = cls; c.span.className = `w ${cls}`; }
      }
    }
  }

  // ---------------------------------------------------------------- hero

  const heroStage = $('[data-hero]');
  const hero = new DelayLine($('[data-line]', heroStage), buildScript([
    'Holy {s***}, did you see that?',
    'No way. That was insane.',
    'What the {f***} just happened?',
    "Okay, okay. I'm going back in.",
    'Get your {a**} over here!',
    "That's {b*******} and you know it.",
  ]), { loop: true, caption: $('[data-caption]', heroStage) });

  hero.now = 1.1;
  if (reduce) {
    const first = hero.S.words.find((w) => w.flagged);
    hero.now = first.m0 + DELAY + 0.22;
  }
  const heroLoop = new Loop((dt) => {
    hero.now += dt;
    hero.fire();
    hero.draw();
    hero.caption();
  });
  // Off screen, the demo keeps its clock (so the jar's count stays honest) without drawing.
  setInterval(() => {
    if (heroLoop.running || document.hidden || reduce) return;
    hero.now += 0.25;
    hero.fire();
  }, 250);
  inView(heroStage, (v) => {
    hero.visible = v;
    heroStage.toggleAttribute('data-paused', !v);
    if (reduce) { hero.layout(); hero.draw(); hero.caption(); return; }
    heroLoop.set(v);
  });
  hero.layout(); hero.draw(); hero.caption();
  if (document.fonts) document.fonts.ready.then(() => { hero.draw(); });

  const soundBtn = $('[data-sound]');
  soundBtn.addEventListener('click', () => {
    state.sound = !state.sound;
    if (state.sound) { audio(); }
    soundBtn.setAttribute('aria-pressed', String(state.sound));
    $('use', soundBtn).setAttribute('href', state.sound ? '#i-sound-on' : '#i-sound-off');
    $('span', soundBtn).textContent = state.sound ? 'Sound on' : 'Sound off';
  });

  // ---------------------------------------------------------------- how it works: scroll scrubs time

  const howTrack = $('[data-how]');
  const howStage = $('.how-stage');
  const how = new DelayLine($('[data-line]', howStage), buildScript(['Wait, what the {f***} was that?'], { start: 0.2, lineGap: 1.2 }), {
    caption: $('[data-caption]', howStage),
    seconds: (w) => (w < 520 ? 3.9 : 5.0),
    labelPps: 100,
    leads: true,
  });
  // Scroll position → time in the sentence, one quarter of the scroll per step.
  const PHASES = [[-0.05, 1.3], [1.3, 2.12], [2.12, 3.45], [3.45, 5.0]];
  const steps = $$('[data-steps] .step');
  const bars = $$('.progress i', howStage);
  let howT = 0, activeStep = -1;

  function howProgress() {
    const r = howTrack.getBoundingClientRect();
    const total = r.height - window.innerHeight;
    return total > 0 ? clamp(-r.top / total, 0, 1) : 0;
  }
  function scrubTo(p) {
    const x = p * 4, i = Math.min(3, Math.floor(x)), f = i === 3 && p >= 1 ? 1 : x - i;
    return { T: lerp(PHASES[i][0], PHASES[i][1], f), i, f };
  }
  function renderHow(dt) {
    const { T, i, f } = scrubTo(howProgress());
    howT = reduce || dt === 0 ? T : howT + (T - howT) * (1 - Math.exp(-dt * 10));
    how.now = howT;
    how.windowAlpha = smooth(1.15, 1.45, howT) * (1 - smooth(2.6, 2.95, howT));
    let glow = 0;
    for (let p = Math.floor(howT / HOP) - 1; p <= Math.ceil(howT / HOP) + 1; p++) glow = Math.max(glow, Math.exp(-Math.pow((howT - p * HOP) / 0.045, 2)));
    how.passGlow = glow;
    how.fire();
    how.draw();
    how.caption();
    if (i !== activeStep) {
      activeStep = i;
      steps.forEach((s, n) => s.classList.toggle('is-active', n === i));
    }
    bars.forEach((b, n) => { b.style.transform = `scaleX(${n < i ? 1 : n === i ? f : 0})`; });
  }
  const howLoop = new Loop((dt) => renderHow(dt));
  inView(howTrack, (v) => { how.visible = v; howStage.toggleAttribute('data-paused', !v); howLoop.set(v); if (!v) renderHow(0); });
  how.layout(); renderHow(0);
  steps.forEach((s, n) => $('button', s).addEventListener('click', () => {
    const top = howTrack.getBoundingClientRect().top + window.scrollY;
    const total = howTrack.offsetHeight - window.innerHeight;
    window.scrollTo({ top: top + ((n + 0.62) / 4) * total, behavior: reduce ? 'auto' : 'smooth' });
  }));

  // ---------------------------------------------------------------- beep or silence (shared by every demo)

  function setMode(mode) {
    state.mode = mode;
    document.documentElement.classList.toggle('silence', mode === 'silence');
    $$('[data-set-mode]').forEach((b) => b.setAttribute('aria-checked', String(b.dataset.setMode === mode)));
    const tile = $('[data-mode-tile]');
    tile.dataset.mode = mode;
    if (!hero.visible) hero.draw();
    emit('mode');
  }
  $$('[data-set-mode]').forEach((b) => b.addEventListener('click', () => setMode(b.dataset.setMode)));
  const playBtn = $('[data-play-beep]');
  playBtn.addEventListener('click', () => {
    const tile = $('[data-mode-tile]');
    if (state.mode === 'beep') {
      beep(0.5);
      tile.classList.remove('ringing'); void tile.offsetWidth; tile.classList.add('ringing');
      setTimeout(() => tile.classList.remove('ringing'), 500);
    } else {
      playBtn.dataset.said = 'Shh. That was it.';
      setTimeout(() => delete playBtn.dataset.said, 1600);
    }
  });

  // ---------------------------------------------------------------- every app

  const cycler = $('[data-cycler]');
  const APPS = ['YouTube', 'Netflix', 'Twitch', 'Spotify', 'podcasts', 'Minecraft', 'Safari', 'Chrome', 'VLC', 'games'];
  let appIndex = 0, cycleTimer = 0;
  function nextApp() {
    appIndex = (appIndex + 1) % APPS.length;
    const old = $('.cycler-word:not(.leave)', cycler);
    if (old) { old.classList.remove('enter'); old.classList.add('leave'); setTimeout(() => old.remove(), 520); }
    const span = document.createElement('span');
    span.className = 'cycler-word enter';
    span.textContent = APPS[appIndex];
    cycler.appendChild(span);
  }
  inView(cycler, (v) => {
    clearInterval(cycleTimer);
    if (v && !reduce) cycleTimer = setInterval(() => { if (!document.hidden) nextApp(); }, 1900);
  });

  // ---------------------------------------------------------------- delay

  const delayInput = $('[data-delay]');
  const delayStrip = $('.dv-strip');
  $('[data-dv-bars]').innerHTML = Array.from({ length: 44 }, (_, i) => {
    const seg = Math.floor(i / 6), u = (i % 6) / 6;
    const h = hash(seg * 2.7) > 0.25 ? 18 + 74 * Math.sin(Math.PI * (u + 0.08)) * (0.55 + 0.45 * hash(i * 1.9)) : 8 + 6 * hash(i);
    return `<i style="--h:${h.toFixed(0)}%"></i>`;
  }).join('');
  const delayValue = $('[data-delay-value]');
  const delayHint = $('[data-delay-hint]');
  const dvBars = $$('[data-dv-bars] i');
  const dvTags = $('.dv-tags');
  function updateDelay() {
    const v = Number(delayInput.value);
    delayStrip.style.setProperty('--d', (v / 6).toFixed(3));
    dvTags.style.setProperty('--d', (v / 6).toFixed(3));
    dvTags.classList.toggle('tight', v < 1.45);
    dvBars.forEach((b, i) => b.classList.toggle('in', i / (dvBars.length - 1) >= 1 - v / 6 + 0.02));
    delayInput.style.setProperty('--fill', `${((v - 0.2) / 5.8) * 100}%`);
    delayValue.textContent = `${v.toFixed(1)} s`;
    delayInput.setAttribute('aria-valuetext', `${v.toFixed(1)} seconds`);
    delayHint.textContent = v < 0.25
      ? 'The automatic delay.'
      : v < 0.5 ? 'A little more of each word is covered.'
        : v < 1 ? 'Most of each word is covered.'
          : 'It waits for each word to end: a little more caught, more lag when you press play.';
  }
  delayInput.addEventListener('input', updateDelay);
  updateDelay();

  // ---------------------------------------------------------------- output follows

  const outputTile = $('[data-output]');
  const menuList = $('.menu-list', outputTile);
  const devices = $$('[data-device]', outputTile);
  const ORDER = [1, 2, 1, 0];
  let outStep = 0, outTimer = 0;
  function selectDevice(n) {
    menuList.style.setProperty('--sel', n);
    devices.forEach((d, i) => d.classList.toggle('is-on', i === n));
  }
  selectDevice(1);
  inView(outputTile, (v) => {
    clearInterval(outTimer);
    if (v && !reduce) outTimer = setInterval(() => { if (!document.hidden) selectDevice(ORDER[++outStep % ORDER.length]); }, 2400);
  });

  // ---------------------------------------------------------------- your words

  const LINES = [
    'Oh my God, shut up! That was the best jump ever.',
    "This level is so damn hard. It's stupid.",
    "Holy {strong:s***}, okay. I'm going back in.",
    'What the hell? Get your {moderate:a**} over here, you idiot!',
  ];
  const BUILTIN = { mild: [['damn'], ['hell']], religious: [['oh', 'my', 'god']] };
  const norm = (s) => s.toLowerCase().replace(/[^a-z0-9]/g, '');
  const masked = (s) => {
    let out = '', seen = false;
    for (const ch of s) {
      if (/[\p{L}\p{N}]/u.test(ch)) { out += seen ? '*' : ch; seen = true; }
      else { out += ch; if (/\s/.test(ch)) seen = false; }
    }
    return out;
  };
  const tokenized = LINES.map((line) => {
    const out = [];
    const re = /\{(\w+):([^}]+)\}|[A-Za-z']+|[^A-Za-z'{]+/g;
    let m;
    while ((m = re.exec(line))) {
      if (m[1]) out.push({ word: true, raw: m[2], norm: m[2], fixed: m[1] });
      else if (/^[A-Za-z']+$/.test(m[0])) out.push({ word: true, raw: m[0], norm: norm(m[0]) });
      else out.push({ word: false, raw: m[0] });
    }
    return out;
  });

  const cats = new Set($$('[data-cat]').filter((b) => b.getAttribute('aria-checked') === 'true').map((b) => b.dataset.cat));
  const custom = [];
  let prevKeys = null;
  const transcriptEl = $('[data-transcript]');
  const countEl = $('[data-bleep-count]');

  const ALL_CATS = new Set(['strong', 'moderate', 'sexual', 'slurs', 'mild', 'religious']);
  function groupsFor(tokens, enabled, customWords) {
    const words = tokens.map((t, i) => (t.word ? i : -1)).filter((i) => i >= 0);
    const phrases = [];
    for (const [cat, list] of Object.entries(BUILTIN)) if (enabled.has(cat)) list.forEach((p) => phrases.push([p, cat]));
    customWords.forEach((c) => phrases.push([c.split(' ').map(norm).filter(Boolean), 'custom']));
    const taken = new Array(words.length).fill(false), groups = [];
    words.forEach((ti, wi) => {
      const t = tokens[ti];
      if (t.fixed && enabled.has(t.fixed)) { groups.push({ a: wi, b: wi }); taken[wi] = true; }
    });
    for (let wi = 0; wi < words.length; wi++) {
      for (const [p] of phrases) {
        if (!p.length || wi + p.length > words.length) continue;
        let ok = true;
        for (let k = 0; k < p.length; k++) if (taken[wi + k] || tokens[words[wi + k]].norm !== p[k]) { ok = false; break; }
        if (!ok) continue;
        groups.push({ a: wi, b: wi + p.length - 1 });
        for (let k = 0; k < p.length; k++) taken[wi + k] = true;
        break;
      }
    }
    return { words, groups };
  }

  function renderTranscript(fromUser) {
    const keys = new Set(), wasBleeped = prevKeys;
    let html = '', count = 0;
    tokenized.forEach((tokens, li) => {
      const { words, groups } = groupsFor(tokens, cats, custom);
      // Words on ToneDown's lists stay masked here even when their group is switched off.
      const listed = new Set();
      groupsFor(tokens, ALL_CATS, []).groups.forEach((g) => { for (let k = g.a; k <= g.b; k++) listed.add(k); });
      const start = new Map(groups.map((g) => [words[g.a], g]));
      let line = '';
      for (let ti = 0; ti < tokens.length; ti++) {
        const t = tokens[ti];
        const g = start.get(ti);
        if (g) {
          let text = '';
          for (let k = ti; k <= words[g.b]; k++) text += tokens[k].raw;
          const key = `${li}:${g.a}:${g.b}`;
          keys.add(key);
          count++;
          const fresh = wasBleeped && !wasBleeped.has(key);
          line += `<span class="bleep${fresh ? ' pop' : ''}">${WAVE_I}${esc(masked(text))}</span>`;
          ti = words[g.b];
          continue;
        }
        if (!t.word) { line += esc(t.raw); continue; }
        const wi = words.indexOf(ti);
        const was = wasBleeped && [...wasBleeped].some((k) => { const [l, a, b] = k.split(':').map(Number); return l === li && wi >= a && wi <= b; });
        const hidden = t.fixed || listed.has(wi);
        line += `<span class="${hidden ? 'masked' : 'plain'}${was ? ' unpop' : ''}">${esc(hidden ? masked(t.raw) : t.raw)}</span>`;
      }
      html += `<p>${line}</p>`;
    });
    transcriptEl.innerHTML = html;
    countEl.textContent = String(count);
    if (fromUser && state.sound && state.mode === 'beep' && wasBleeped && [...keys].some((k) => !wasBleeped.has(k))) beep(0.3);
    prevKeys = keys;
  }

  $$('[data-cat]').forEach((btn) => btn.addEventListener('click', () => {
    const now = btn.getAttribute('aria-checked') !== 'true';
    btn.setAttribute('aria-checked', String(now));
    if (now) cats.add(btn.dataset.cat); else cats.delete(btn.dataset.cat);
    renderTranscript(true);
  }));

  const chipsEl = $('[data-chips]');
  const suggestions = $$('[data-suggestion]');
  function renderChips() {
    chipsEl.innerHTML = custom.map((c, i) => `<li class="chip"><span>${esc(c)}</span><button type="button" data-remove="${i}" aria-label="Remove ${esc(c)}"><svg class="i" aria-hidden="true"><use href="#i-x"/></svg></button></li>`).join('');
    suggestions.forEach((s) => { s.hidden = custom.includes(s.dataset.suggestion); });
  }
  function addWord(raw) {
    const clean = raw.trim().replace(/\s+/g, ' ').toLowerCase().slice(0, 40);
    if (!/[a-z0-9]/i.test(clean)) return false;
    if (custom.includes(clean)) { toast(`"${clean}" is already on your list.`); return false; }
    if (custom.length >= 12) { toast('That\u2019s plenty for a demo. The app has no such limit.'); return false; }
    custom.push(clean);
    renderChips();
    renderTranscript(true);
    return true;
  }
  $('[data-add]').addEventListener('submit', (e) => {
    e.preventDefault();
    const input = $('#custom-input');
    if (addWord(input.value)) input.value = '';
  });
  suggestions.forEach((s) => s.addEventListener('click', (e) => {
    addWord(s.dataset.suggestion);
    if (e.detail === 0) (suggestions.find((x) => !x.hidden) || $('#custom-input')).focus(); // keyboard: keep focus nearby
  }));
  chipsEl.addEventListener('click', (e) => {
    const b = e.target.closest('[data-remove]');
    if (!b) return;
    custom.splice(Number(b.dataset.remove), 1);
    renderChips();
    renderTranscript(true);
    if (e.detail === 0) $('#custom-input').focus();
  });
  renderTranscript(false);

  // ---------------------------------------------------------------- Scunthorpe: words clear as you read

  const trapsEl = $('[data-traps]');
  const trapResult = $('[data-trap-result]');
  const TRAPS = new Set(['dickens', 'cockpit', 'cocktails', 'peacock', 'scunthorpe', 'class', 'assumed', 'bass', 'summa', 'cum', 'laude', 'hello', 'massachusetts', 'pass', 'shiitake']);
  trapsEl.setAttribute('aria-label', trapsEl.textContent);
  trapsEl.innerHTML = trapsEl.textContent.trim().split(/\s+/).map((tok) => {
    const core = tok.replace(/[^A-Za-z]/g, '').toLowerCase();
    return `<span class="tw${TRAPS.has(core) ? ' trap' : ''}" aria-hidden="true">${esc(tok)}</span>`;
  }).join(' ');
  const trapWords = $$('.tw', trapsEl);
  let trapLit = -1, trapTicking = false;
  function updateTraps() {
    trapTicking = false;
    const r = trapsEl.getBoundingClientRect(), vh = window.innerHeight;
    const p = reduce ? 1 : clamp((vh * 0.85 - r.top) / (vh * 0.35 + r.height / 2), 0, 1);
    const lit = Math.round(p * trapWords.length);
    if (lit !== trapLit) {
      trapLit = lit;
      trapWords.forEach((w, i) => w.classList.toggle('lit', i < lit));
      trapResult.classList.toggle('in', lit >= trapWords.length);
    }
  }
  let trapsNear = false;
  inView(trapsEl, (v) => { trapsNear = v; if (v) updateTraps(); }, '20% 0px 20% 0px');
  window.addEventListener('scroll', () => {
    if (trapsNear && !trapTicking) { trapTicking = true; requestAnimationFrame(updateTraps); }
  }, { passive: true });

  // ---------------------------------------------------------------- the 20-second ring

  const ringEl = $('[data-ring]');
  const ringCanvas = $('canvas', ringEl);
  let ringTime = 34;
  function drawRing() {
    const fit = fitCanvas(ringCanvas);
    if (!fit) return;
    const { ctx, w, h } = fit;
    ctx.clearRect(0, 0, w, h);
    const cx = w / 2, cy = h / 2, R = Math.min(w, h) * 0.38, maxLen = Math.min(w, h) * 0.062;
    const N = 180, period = 20;
    const head = (ringTime / period) % 1, rev = Math.floor(ringTime / period);
    ctx.lineCap = 'round';
    ctx.lineWidth = Math.max(1.6, w / 250);
    for (let i = 0; i < N; i++) {
      const frac = i / N;
      const r = frac <= head ? rev : rev - 1;
      if (r < 0) continue;
      const age = (head - frac + 1) % 1;
      const seg = Math.floor((i + r * N) / 10);
      const speaking = hash(seg * 1.3) > 0.28;
      const u = ((i + r * N) % 10) / 10;
      const amp = speaking ? (0.35 + 0.65 * Math.sin(Math.PI * u)) * (0.5 + 0.5 * hash(i * 3.1 + r * 17)) : 0.06 + 0.05 * hash(i + r);
      const len = 2 + amp * maxLen;
      const a = (frac - 0.25) * Math.PI * 2;
      const cos = Math.cos(a), sin = Math.sin(a);
      ctx.strokeStyle = `rgba(29,29,31,${0.07 + 0.88 * Math.pow(1 - age, 1.6)})`;
      ctx.beginPath();
      ctx.moveTo(cx + cos * (R - len), cy + sin * (R - len));
      ctx.lineTo(cx + cos * (R + len), cy + sin * (R + len));
      ctx.stroke();
    }
    const ha = (head - 0.25) * Math.PI * 2;
    ctx.fillStyle = '#1d1d1f';
    ctx.beginPath();
    ctx.arc(cx + Math.cos(ha) * (R + maxLen + 14), cy + Math.sin(ha) * (R + maxLen + 14), Math.max(4, w / 100), 0, Math.PI * 2);
    ctx.fill();
  }
  const ringLoop = new Loop((dt) => { ringTime += dt; drawRing(); });
  inView(ringEl, (v) => { if (reduce) drawRing(); else ringLoop.set(v); });
  new ResizeObserver(() => drawRing()).observe(ringCanvas);

  // ---------------------------------------------------------------- FAQ

  $$('[data-faq] .qa').forEach((qa) => {
    const btn = $('h3 button', qa);
    btn.addEventListener('click', () => {
      const open = !qa.classList.contains('open');
      qa.classList.toggle('open', open);
      btn.setAttribute('aria-expanded', String(open));
    });
  });

  // ---------------------------------------------------------------- swear jar

  const jarEl = $('[data-jar]');
  const coinsG = $('[data-coins]');
  const jarCount = $('[data-jar-count]');
  const SLOTS = [];
  for (let r = 0; r < 12; r++) {
    const n = r % 2 ? 5 : 6, half = r % 2 ? 58 : 72;
    for (let c = 0; c < n; c++) {
      const x = 160 - half + (c * half * 2) / (n - 1) + (hash(r * 13 + c) - 0.5) * 6;
      const mound = Math.sin(((c + 0.5) / n) * Math.PI) * 7 * Math.min(1, r / 3);
      SLOTS.push({ x, y: 344 - r * 7.6 - mound + (hash(r * 7 + c * 3) - 0.5) * 2, rot: (hash(r * 5 + c) - 0.5) * 24 });
    }
  }
  let coinsShown = 0, jarVisible = false;
  function dropCoins() {
    const target = Math.min(state.bleeped, SLOTS.length);
    let n = 0;
    while (coinsShown < target) {
      const s = SLOTS[coinsShown++];
      const outer = document.createElementNS(NS, 'g');
      outer.setAttribute('transform', `translate(${s.x.toFixed(1)} ${s.y.toFixed(1)})`);
      const inner = document.createElementNS(NS, 'g');
      const use = document.createElementNS(NS, 'use');
      use.setAttribute('href', '#coin');
      use.setAttribute('x', '-18'); use.setAttribute('y', '-11'); use.setAttribute('width', '36'); use.setAttribute('height', '22');
      use.setAttribute('transform', `rotate(${s.rot.toFixed(1)})`);
      inner.appendChild(use);
      outer.appendChild(inner);
      coinsG.appendChild(outer);
      if (!reduce && inner.animate) {
        inner.animate([
          { transform: `translateY(${-(s.y + 60)}px)`, opacity: 0, easing: 'cubic-bezier(0.5, 0, 0.9, 0.5)' },
          { opacity: 1, offset: 0.12, easing: 'cubic-bezier(0.5, 0, 0.9, 0.5)' },
          { transform: 'translateY(0)', offset: 0.74, easing: 'cubic-bezier(0.2, 0.8, 0.4, 1)' },
          { transform: 'translateY(-7px)', offset: 0.86, easing: 'cubic-bezier(0.6, 0, 0.9, 0.6)' },
          { transform: 'translateY(0)' },
        ], { duration: 820, delay: n * 70, fill: 'backwards' });
      }
      n++;
    }
  }
  function updateJarCount() {
    const n = state.bleeped;
    if (!n) return;
    jarCount.innerHTML = `This page has bleeped <b>${n} ${n === 1 ? 'word' : 'words'}</b> since you arrived. At 25\u00a2 a word, that's <b>$${(n * 0.25).toFixed(2)}</b>.`;
  }
  on('bleep', () => { updateJarCount(); if (jarVisible) dropCoins(); });
  inView(jarEl, (v) => { jarVisible = v; if (v) dropCoins(); }, '0px 0px -15% 0px');

  const donateBtn = $('[data-donate]');
  $$('[data-amount]').forEach((b) => b.addEventListener('click', () => {
    state.amount = Number(b.dataset.amount);
    $$('[data-amount]').forEach((x) => x.setAttribute('aria-checked', String(x === b)));
    donateBtn.textContent = `Donate $${state.amount}`;
    applyLinks();
  }));

  // ---------------------------------------------------------------- nav follows the section under it

  const nav = $('[data-nav]');
  const themed = $$('main [data-theme], footer[data-theme]');
  const themeMeta = $('meta[name="theme-color"]');
  let navTheme = 'dark', navTicking = false;
  function updateNav() {
    navTicking = false;
    const y = 26;
    let theme = 'dark';
    for (const s of themed) {
      const r = s.getBoundingClientRect();
      if (r.top <= y && r.bottom > y) { theme = s.dataset.theme; break; }
    }
    if (theme !== navTheme) {
      navTheme = theme;
      nav.classList.toggle('theme-dark', theme === 'dark');
      nav.classList.toggle('theme-light', theme === 'light');
      themeMeta.setAttribute('content', theme === 'dark' ? '#000000' : '#ffffff');
    }
  }
  window.addEventListener('scroll', () => { if (!navTicking) { navTicking = true; requestAnimationFrame(updateNav); } }, { passive: true });
  updateNav();

  // ---------------------------------------------------------------- reveals

  $$('.bento .tile').forEach((t, i) => t.style.setProperty('--d', `${(i % 3) * 0.07}s`));
  $$('.words-grid .panel').forEach((t, i) => t.style.setProperty('--d', `${i * 0.08}s`));
  const revealer = new IntersectionObserver((entries) => entries.forEach((e) => {
    if (!e.isIntersecting) return;
    e.target.classList.add('in');
    revealer.unobserve(e.target);
  }), { rootMargin: '0px 0px -8% 0px', threshold: 0.08 });
  $$('.reveal').forEach((el) => revealer.observe(el));

  reduceQuery.addEventListener?.('change', (e) => { reduce = e.matches; });
})();
