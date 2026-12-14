// ToneDown page script. Runs in the page's own JavaScript world at document start.
//
// Web players feed audio to a MediaSource 20 to 50 s before it plays. This
// script copies those audio appends and passes them to the ToneDown app, which
// transcribes them and sends back the media-time stretches to bleep. The video
// element's sound is routed through a WebAudio gain that follows currentTime,
// so each bleep lands on its word with no delay. Play, pause and seek stay
// instant.
//
// Everything here is defensive: a failure in ToneDown must never stop a video.
(() => {
  'use strict';
  const TAG = '__tonedown';
  if (window[TAG + 'Page']) return;
  Object.defineProperty(window, TAG + 'Page', { value: true });

  // Silence before and after a mark is ramped over this long, so edges don't click.
  const RAMP = 0.005;
  // How far ahead (media seconds) gain changes are scheduled on the audio thread.
  const HORIZON = 2.5;
  // Audio sent to ToneDown but not yet checked is held silent for at most this long (ms).
  const HOLD_LIMIT = 3000;

  // ---------------------------------------------------------------- channel

  let port = null;
  const outbox = [];
  function post(message, transfer) {
    if (port) {
      try { port.postMessage(message, transfer || []); } catch (e) { /* page is unloading */ }
    } else if (outbox.length < 400) {
      outbox.push([message, transfer]);
    }
  }
  window.addEventListener('message', (event) => {
    if (event.source !== window || !event.data || typeof event.data !== 'object') return;
    const kind = event.data[TAG];
    // 'ready' is ours, for the content script: let it through.
    if (kind !== 'ping' && kind !== 'port') return;
    event.stopImmediatePropagation();
    if (kind === 'ping' && !port) window.postMessage({ [TAG]: 'ready' }, '*');
    if (kind === 'port' && !port && event.ports && event.ports[0]) {
      port = event.ports[0];
      port.onmessage = (m) => { try { fromApp(m.data); } catch (e) { /* keep playing */ } };
      for (const [message, transfer] of outbox.splice(0)) port.postMessage(message, transfer || []);
    }
  }, true);
  window.postMessage({ [TAG]: 'ready' }, '*');

  // ---------------------------------------------------------------- state from the app

  // 'unknown' until the extension reports; 'connected', 'connecting', 'unavailable', 'off'.
  let linkState = 'unknown';
  let epoch = 0;
  // allowRouting: ToneDown can take this browser off its delay (or isn't delaying).
  let settings = { enabled: true, mode: 'beep', beepFrequency: 1000, beepVolume: 0.25, allowRouting: true, delayed: false };
  const live = new Set();

  function active() {
    return settings.enabled && (linkState === 'connected' || linkState === 'connecting' || linkState === 'unknown');
  }

  function fromApp(message) {
    switch (message.type) {
      case 'status': {
        const previous = epoch;
        linkState = message.state || linkState;
        if (message.settings) settings = Object.assign({}, settings, message.settings);
        if (typeof message.epoch === 'number') epoch = message.epoch;
        for (const session of live) {
          // Sessions announced before the first status went to this epoch's connection.
          if (session.announcedEpoch === 0 && previous === 0) session.announcedEpoch = epoch;
          if (active() && session.announcedEpoch !== epoch) session.announce();
        }
        refreshAll();
        coverageSoon();
        break;
      }
      case 'settings':
        settings = Object.assign({}, settings, message.settings);
        refreshAll();
        coverageSoon();
        break;
      case 'marks': {
        const session = byId.get(message.media);
        if (session) session.receive(message);
        break;
      }
    }
  }

  // ---------------------------------------------------------------- intervals

  function merge(spans) {
    spans.sort((a, b) => a[0] - b[0]);
    const out = [];
    for (const [a, b] of spans) {
      if (b <= a) continue;
      const last = out[out.length - 1];
      if (last && a <= last[1]) last[1] = Math.max(last[1], b);
      else out.push([a, b]);
    }
    return out;
  }
  function subtract(spans, cuts) {
    let out = spans.slice();
    for (const [c0, c1] of cuts) {
      const next = [];
      for (const [a, b] of out) {
        if (b <= c0 || a >= c1) { next.push([a, b]); continue; }
        if (a < c0) next.push([a, c0]);
        if (b > c1) next.push([c1, b]);
      }
      out = next;
    }
    return out;
  }
  function inside(spans, t) {
    return spans.some(([a, b]) => a <= t && t < b);
  }

  // ---------------------------------------------------------------- init segments

  // Byte length of the init segment at the start of an append, or 0 if there is none.
  function initLength(u8) {
    if (u8.length >= 4 && u8[0] === 0x1a && u8[1] === 0x45 && u8[2] === 0xdf && u8[3] === 0xa3) return webmInitLength(u8);
    return mp4InitLength(u8);
  }
  function mp4InitLength(u8) {
    let o = 0, sawMoov = false;
    while (o + 8 <= u8.length) {
      let size = ((u8[o] << 24) | (u8[o + 1] << 16) | (u8[o + 2] << 8) | u8[o + 3]) >>> 0;
      const type = String.fromCharCode(u8[o + 4], u8[o + 5], u8[o + 6], u8[o + 7]);
      if (size === 1 && o + 16 <= u8.length) size = Number((BigInt(((u8[o + 8] << 24) | (u8[o + 9] << 16) | (u8[o + 10] << 8) | u8[o + 11]) >>> 0) << 32n) | BigInt(((u8[o + 12] << 24) | (u8[o + 13] << 16) | (u8[o + 14] << 8) | u8[o + 15]) >>> 0));
      if (size < 8) break;
      if (type === 'moov') sawMoov = true;
      if (type === 'moof' || type === 'mdat' || type === 'styp' || type === 'sidx' || type === 'emsg') break;
      o += size;
      if (o > u8.length) return 0;
    }
    return sawMoov ? Math.min(o, u8.length) : 0;
  }
  function vint(u8, o, keepMarker) {
    if (o >= u8.length) return null;
    const first = u8[o];
    let length = 1, mask = 0x80;
    while (length <= 8 && !(first & mask)) { length++; mask >>= 1; }
    if (length > 8 || o + length > u8.length) return null;
    let value = keepMarker ? first : first & (mask - 1);
    for (let i = 1; i < length; i++) value = value * 256 + u8[o + i];
    return { value, length };
  }
  function webmInitLength(u8) {
    const id = vint(u8, 0, true), size = id && vint(u8, id.length);
    if (!size) return 0;
    let o = id.length + size.length + size.value;          // after the EBML header
    const segment = vint(u8, o, true);
    if (!segment || segment.value !== 0x18538067) return 0;
    const segmentSize = vint(u8, o + segment.length);
    if (!segmentSize) return 0;
    o += segment.length + segmentSize.length;               // inside the Segment
    while (o < u8.length) {
      const child = vint(u8, o, true);
      if (!child) return 0;
      if (child.value === 0x1f43b675) return o;             // first Cluster
      const childSize = vint(u8, o + child.length);
      if (!childSize) return 0;
      o += child.length + childSize.length + childSize.value;
    }
    return Math.min(o, u8.length);
  }

  // ---------------------------------------------------------------- sessions

  let counter = 0;
  const byId = new Map();
  const sessionOfSource = new WeakMap();   // MediaSource -> Session
  const sourceOfUrl = new Map();           // blob URL -> MediaSource
  const trackOf = new WeakMap();           // SourceBuffer -> Track

  class Session {
    constructor(source) {
      this.id = 'm' + (++counter);
      this.source = source;
      this.element = null;
      this.tracks = [];
      this.marks = [];          // from the current app connection: [{s, e, c, w}]
      this.scanned = [];        // media time ToneDown has checked
      this.earlierMarks = [];   // kept across a reconnection
      this.earlierScanned = [];
      this.received = [];       // media time whose audio ToneDown has (from the app)
      this.failure = null;
      this.announcedEpoch = -1;
      this.reported = new Set();
      this.lateMarks = new Set();
      this.pendingSince = 0;
      this.lastTime = 0;
      byId.set(this.id, this);
      live.add(this);
      source.addEventListener('sourceclose', () => this.close());
    }

    attach(element) {
      if (this.element === element) return;
      this.element = element;
      const previous = sessionOfElement.get(element);
      if (previous && previous !== this) previous.close();
      sessionOfElement.set(element, this);
      gateFor(element);
      if (this.tracks.length) this.sendState();
    }

    announce() {
      if (!this.tracks.length) return;
      if (this.announcedEpoch >= 0 && this.announcedEpoch !== epoch) {
        // The app lost what we sent before: keep what it found, resend the init segments.
        this.earlierMarks = mergeMarks(this.earlierMarks.concat(this.marks));
        this.earlierScanned = merge(this.earlierScanned.concat(this.scanned));
        this.marks = [];
        this.scanned = [];
        this.received = [];
      }
      this.announcedEpoch = epoch;
      post({ type: 'open', media: this.id, url: location.href, title: document.title });
      for (const track of this.tracks) {
        post({ type: 'track', media: this.id, track: track.id, mime: track.mime });
        if (track.init) {
          const copy = track.init.slice();
          post({ type: 'append', media: this.id, track: track.id, offset: track.initOffset, data: copy.buffer }, [copy.buffer]);
        }
      }
      this.sendState();
    }

    sendState() {
      const el = this.element;
      if (!el || !active()) return;
      post({ type: 'state', media: this.id, time: el.currentTime, rate: el.playbackRate || 1,
             paused: el.paused || el.ended, duration: isFinite(el.duration) ? el.duration : null });
    }

    receive(message) {
      const el = this.element;
      const now = el ? el.currentTime : 0;
      for (const mark of message.marks || []) {
        const key = mark.s.toFixed(2);
        if (!this.marks.some((m) => m.s.toFixed(2) === key) && el && !el.paused && mark.s < now) this.lateMarks.add(key);
      }
      this.marks = message.marks || [];
      this.scanned = merge((message.scanned || []).map((r) => r.slice()));
      this.received = merge((message.received || []).map((r) => r.slice()));
      if (message.failure && !this.failure) {
        this.failure = message.failure;
        post({ type: 'failure', media: this.id, reason: message.failure });
        coverageSoon();
      }
      if (el) gateFor(el).schedule();
    }

    allMarks() { return this.earlierMarks.length ? this.earlierMarks.concat(this.marks) : this.marks; }

    // What to do with media time [from, to]: marked words are bleeped; sound
    // ToneDown hasn't checked yet is held silent for a moment (it usually is
    // within 0.1 to 0.2 s, after a seek or at the start).
    censored(from, to) {
      const marks = [];
      for (const m of this.allMarks()) if (m.e > from && m.s < to) marks.push([m.s, m.e]);
      const holds = [];
      if (!this.failure && settings.enabled && linkState === 'connected') {
        const checked = this.earlierScanned.length ? merge(this.earlierScanned.concat(this.scanned)) : this.scanned;
        const unchecked = subtract([[from, to]], checked);
        const el = this.element;
        const t = el ? el.currentTime : 0;
        if (inside(unchecked, t) && el && !el.paused) {
          if (!this.pendingSince) this.pendingSince = performance.now();
        } else if (!inside(unchecked, t)) {
          this.pendingSince = 0;
        }
        // Fail open if ToneDown falls behind: silence is worse than an unchecked word.
        if (!this.pendingSince || performance.now() - this.pendingSince < HOLD_LIMIT) holds.push(...unchecked);
      }
      return { marks: merge(marks), holds: merge(holds) };
    }

    // Tells the app (and the toolbar badge) when a marked word plays.
    reportPlayed(t) {
      const from = this.lastTime;
      this.lastTime = t;
      if (t < from || t - from > 2) return;   // a seek, not playback
      for (const m of this.allMarks()) {
        const key = m.s.toFixed(2);
        if (m.s + 0.06 > from && m.s + 0.06 <= t && !this.reported.has(key)) {
          this.reported.add(key);
          post({ type: 'bleeped', media: this.id, start: m.s, end: m.e, masked: m.w, category: m.c,
                 late: this.lateMarks.has(key) });
        }
      }
    }

    close() {
      if (!live.has(this)) return;
      live.delete(this);
      coverageSoon();
      byId.delete(this.id);
      if (this.announcedEpoch >= 0) post({ type: 'close', media: this.id });
      if (this.element && sessionOfElement.get(this.element) === this) sessionOfElement.delete(this.element);
    }
  }

  function mergeMarks(marks) {
    const seen = new Set();
    return marks.filter((m) => {
      const key = m.s.toFixed(2);
      if (seen.has(key)) return false;
      seen.add(key);
      return true;
    });
  }

  class Track {
    constructor(session, buffer, mime) {
      this.id = 't' + (++counter);
      this.session = session;
      this.buffer = buffer;
      this.mime = mime;
      this.init = null;
      this.initOffset = 0;
    }

    onAppend(data) {
      const u8 = data instanceof ArrayBuffer ? new Uint8Array(data)
        : ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) : null;
      if (!u8 || !u8.length) return;
      const initBytes = initLength(u8);
      if (initBytes > 0) {
        this.init = u8.slice(0, initBytes);
        this.initOffset = this.buffer.timestampOffset || 0;
      }
      const session = this.session;
      if (!active() || session.failure) return;
      if (this.buffer.mode === 'sequence') {
        session.failure = 'sequence mode';
        post({ type: 'failure', media: session.id, reason: 'The player appends in sequence mode.' });
        return;
      }
      if (session.announcedEpoch !== epoch && !(session.announcedEpoch === 0 && epoch === 0)) session.announce();
      const copy = u8.slice();
      post({ type: 'append', media: session.id, track: this.id, offset: this.buffer.timestampOffset || 0,
             data: copy.buffer }, [copy.buffer]);
    }
  }

  function sessionFor(source) {
    let session = sessionOfSource.get(source);
    if (!session) {
      session = new Session(source);
      sessionOfSource.set(source, session);
    }
    return session;
  }

  // ---------------------------------------------------------------- MSE hooks

  const sessionOfElement = new WeakMap();

  try {
    const createObjectURL = URL.createObjectURL;
    URL.createObjectURL = function (object) {
      const url = createObjectURL.apply(this, arguments);
      try { if (window.MediaSource && object instanceof MediaSource) sourceOfUrl.set(url, object); } catch (e) { /* ignore */ }
      return url;
    };
    const revokeObjectURL = URL.revokeObjectURL;
    URL.revokeObjectURL = function (url) {
      try { sourceOfUrl.delete(url); } catch (e) { /* ignore */ }
      return revokeObjectURL.apply(this, arguments);
    };

    const linkElement = (element, url) => {
      const source = typeof url === 'string' && sourceOfUrl.get(url);
      if (source) {
        sourceOfUrl.delete(url);
        sessionFor(source).attach(element);
      }
    };
    const srcDescriptor = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
    if (srcDescriptor && srcDescriptor.set) {
      Object.defineProperty(HTMLMediaElement.prototype, 'src', {
        configurable: true,
        enumerable: srcDescriptor.enumerable,
        get: srcDescriptor.get,
        set(value) {
          try { linkElement(this, value); } catch (e) { /* ignore */ }
          return srcDescriptor.set.call(this, value);
        },
      });
    }
    const setAttribute = Element.prototype.setAttribute;
    Element.prototype.setAttribute = function (name, value) {
      try {
        if (this instanceof HTMLMediaElement && String(name).toLowerCase() === 'src') linkElement(this, value);
      } catch (e) { /* ignore */ }
      return setAttribute.apply(this, arguments);
    };

    const addSourceBuffer = MediaSource.prototype.addSourceBuffer;
    MediaSource.prototype.addSourceBuffer = function (mime) {
      const buffer = addSourceBuffer.apply(this, arguments);
      try {
        if (/^audio\//i.test(String(mime))) {
          const session = sessionFor(this);
          const track = new Track(session, buffer, String(mime));
          session.tracks.push(track);
          trackOf.set(buffer, track);
          if (!session.element) {
            // Find the element playing this source if its src was set some other way.
            for (const el of document.querySelectorAll('video, audio')) {
              if (sourceOfUrl.get(el.src) === this) { session.attach(el); break; }
            }
          }
          if (active()) session.announce();
        }
      } catch (e) { /* never break the player */ }
      return buffer;
    };

    const appendBuffer = SourceBuffer.prototype.appendBuffer;
    SourceBuffer.prototype.appendBuffer = function (data) {
      const track = trackOf.get(this);
      if (track) {
        try { track.onAppend(data); } catch (e) { /* never break the player */ }
      }
      return appendBuffer.apply(this, arguments);
    };

    const abort = SourceBuffer.prototype.abort;
    SourceBuffer.prototype.abort = function () {
      const track = trackOf.get(this);
      if (track && track.session.announcedEpoch >= 0) post({ type: 'abort', media: track.session.id, track: track.id });
      return abort.apply(this, arguments);
    };
  } catch (e) { /* MSE unavailable */ }

  // ---------------------------------------------------------------- the gate

  let context = null;
  let waitingForGesture = false;
  const gates = new WeakMap();

  function audioContext() {
    if (!context) {
      try {
        context = new AudioContext({ latencyHint: 'interactive' });
        context.addEventListener('statechange', () => {
          if (context.state === 'running') routeWaiting();
          coverageSoon();
        });
      } catch (e) { context = null; }
    }
    return context;
  }

  const waiting = new Set();
  function routeWaiting() {
    for (const gate of Array.from(waiting)) {
      gate.schedule();   // routes if everything allows it now
      if (gate.routed) waiting.delete(gate);
    }
  }
  function waitForGesture() {
    if (waitingForGesture) return;
    waitingForGesture = true;
    const resume = () => {
      if (context && context.state !== 'running') context.resume().then(routeWaiting, () => {});
    };
    for (const type of ['pointerdown', 'keydown', 'touchstart', 'click']) window.addEventListener(type, resume, true);
  }

  class Gate {
    constructor(element) {
      this.element = element;
      this.routed = false;
      this.failed = null;
      this.ctx = null;
    }

    // Routes the element's sound through our gain. Only done once the audio
    // context runs: a suspended context would silence the video.
    route() {
      if (this.routed || this.failed) return this.routed;
      const ctx = audioContext();
      if (!ctx) { this.failed = 'no WebAudio'; return false; }
      if (ctx.state !== 'running') {
        ctx.resume().then(routeWaiting, () => {});
        waiting.add(this);
        waitForGesture();
        return false;
      }
      let source;
      try {
        ourCall = true;
        source = ctx.createMediaElementSource(this.element);
      } catch (e) {
        this.failed = String(e && e.message || e);
        return false;
      } finally {
        ourCall = false;
      }
      this.build(ctx);
      this.source = source;
      originalConnect.call(source, this.gain);
      originalConnect.call(this.gain, ctx.destination);
      this.schedule();
      coverageSoon();
      return true;
    }

    // The page made its own source node for this element (to process the sound
    // itself). Put our gain between that node and whatever the page connects it to.
    adopt(ctx, source) {
      if (this.routed) return;
      this.build(ctx);
      this.source = source;
      originalConnect.call(source, this.gain);
      adopted.set(source, this);
      this.schedule();
    }

    build(ctx) {
      this.ctx = ctx;
      this.gain = ctx.createGain();
      this.beepGain = ctx.createGain();
      this.beepGain.gain.value = 0;
      this.tone = ctx.createOscillator();
      this.tone.type = 'sine';
      this.tone.frequency.value = settings.beepFrequency || 1000;
      originalConnect.call(this.tone, this.beepGain);
      originalConnect.call(this.beepGain, ctx.destination);
      this.tone.start();
      this.routed = true;
      waiting.delete(this);
    }

    // Plans the gain on the audio thread for the next few seconds of playback.
    schedule() {
      const session = sessionOfElement.get(this.element);
      if (!this.routed) {
        // Leave the page's sound alone until ToneDown is connected and on, and
        // can take the browser off its delay: Chrome doesn't hold back a routed
        // video's picture for the output latency, so a delayed route loses sync.
        // (Routing a video that already plays through the delay is fine: when
        // the browser comes off the delay, ToneDown drops the buffered sound.)
        if (session && session.tracks.length && settings.enabled && linkState === 'connected' &&
            settings.allowRouting !== false) this.route();
        if (!this.routed) return;
      }
      const ctx = this.ctx, el = this.element;
      const now = ctx.currentTime;
      const t = el.currentTime;
      const rate = el.playbackRate || 1;
      const playing = !el.paused && !el.ended && !el.seeking && el.readyState > 2;
      const level = settings.mode === 'beep' ? (settings.beepVolume || 0) * (el.muted ? 0 : el.volume) : 0;
      if (this.tone.frequency.value !== settings.beepFrequency) this.tone.frequency.value = settings.beepFrequency || 1000;

      const plan = settings.enabled && session ? session.censored(t - 0.05, t + HORIZON * rate) : { marks: [], holds: [] };
      // The programme is silent for marks and holds; the beep only plays over marked words.
      const silent = merge(plan.marks.concat(plan.holds));
      automate(this.gain.gain, silent, 0, 1, now, t, rate, playing);
      automate(this.beepGain.gain, plan.marks, level, 0, now, t, rate, playing);
    }
  }

  // Schedules an AudioParam to sit at `on` over media-time spans and `off`
  // elsewhere, for the next few seconds of playback, with short ramps. Every
  // span gets its ramp to `on`, even one that starts right away or right
  // after another: a skipped ramp would let a word through.
  function automate(param, spans, on, off, now, t, rate, playing) {
    hold(param, now);
    // Gaps shorter than two ramps can't be heard: join them.
    const joined = [];
    for (const [a, z] of spans) {
      const last = joined[joined.length - 1];
      if (last && a - last[1] < 2 * RAMP * rate) last[1] = Math.max(last[1], z);
      else joined.push([a, z]);
    }
    // A span starting within the first ramp counts as already started.
    let value = joined.some(([a, z]) => a <= t + 2 * RAMP * rate && t < z) ? on : off;
    let cursor = now + RAMP;
    param.linearRampToValueAtTime(value, cursor);
    if (!playing) return;
    for (const [a, z] of joined) {
      const ta = now + (a - t) / rate, tz = now + (z - t) / rate;
      if (tz <= cursor) continue;
      if (value !== on) {
        const end = Math.max(ta, cursor + RAMP);
        param.setValueAtTime(off, end - RAMP);
        param.linearRampToValueAtTime(on, end);
        value = on;
      }
      param.setValueAtTime(on, tz);
      param.linearRampToValueAtTime(off, tz + RAMP);
      value = off;
      cursor = tz + RAMP;
    }
  }

  // Source nodes the page created whose output we gate: page.connect(x) becomes gain.connect(x).
  const adopted = new WeakMap();
  let ourCall = false;
  const originalConnect = AudioNode.prototype.connect;
  const originalDisconnect = AudioNode.prototype.disconnect;
  try {
    AudioNode.prototype.connect = function () {
      const gate = adopted.get(this);
      return originalConnect.apply(gate ? gate.gain : this, arguments);
    };
    AudioNode.prototype.disconnect = function () {
      const gate = adopted.get(this);
      return originalDisconnect.apply(gate ? gate.gain : this, arguments);
    };
    const createSource = AudioContext.prototype.createMediaElementSource;
    AudioContext.prototype.createMediaElementSource = function (element) {
      if (ourCall) return createSource.apply(this, arguments);
      const gate = gates.get(element);
      if (gate && gate.routed && gate.ctx !== this) {
        // We already route this element, and an element can only have one
        // source node. Hand the page a stand-in so its code keeps working;
        // the sound reaches the speakers through our route.
        const standIn = this.createGain();
        Object.defineProperty(standIn, 'mediaElement', { value: element });
        return standIn;
      }
      const node = createSource.apply(this, arguments);
      try { gateFor(element).adopt(this, node); } catch (e) { /* ignore */ }
      return node;
    };
  } catch (e) { /* no WebAudio */ }

  function hold(param, time) {
    if (param.cancelAndHoldAtTime) param.cancelAndHoldAtTime(time);
    else { param.cancelScheduledValues(time); param.setValueAtTime(param.value, time); }
  }

  function gateFor(element) {
    let gate = gates.get(element);
    if (!gate) {
      gate = new Gate(element);
      gates.set(element, gate);
    }
    return gate;
  }

  function refreshAll() {
    for (const session of live) if (session.element) gateFor(session.element).schedule();
  }

  // ---------------------------------------------------------------- coverage

  // ToneDown takes the browser off its delayed path only while everything
  // audible in it is gated by this script. Each frame reports its media: videos
  // routed through a gate, and audible media that isn't (encrypted audio, plain
  // files, players this script doesn't understand).
  const seen = new Set();
  function watch(el) {
    if (seen.has(el)) return;
    seen.add(el);
    for (const type of ['playing', 'pause', 'ended', 'emptied', 'volumechange']) el.addEventListener(type, coverageSoon);
  }
  function isCovered(el) {
    const session = sessionOfElement.get(el), gate = gates.get(el);
    return !!(session && session.tracks.length && !session.failure && gate && gate.routed &&
              settings.enabled && linkState === 'connected');
  }
  // A video ToneDown hears and could gate right away, once the browser may
  // route: a healthy session and a running audio context (a suspended one
  // would silence the video). Playing or not: when routing is allowed, the
  // page routes it at once, and ToneDown drops what the delay line buffered.
  function isReady(el) {
    const session = sessionOfElement.get(el), gate = gates.get(el);
    if (!session || !session.tracks.length || session.failure || !settings.enabled || linkState !== 'connected') return false;
    if (gate && (gate.routed || gate.failed)) return false;
    const ctx = audioContext();
    return !!ctx && ctx.state === 'running';
  }

  // A routed video between two MediaSources (YouTube's next video) has no
  // session for a moment; only call it uncovered if that lasts.
  const uncoveredSince = new WeakMap();
  function isUncovered(el) {
    if (!isAudible(el)) { uncoveredSince.delete(el); return false; }
    const gate = gates.get(el);
    if (!gate || !gate.routed) return true;
    const since = uncoveredSince.get(el) || performance.now();
    uncoveredSince.set(el, since);
    if (performance.now() - since < 1000) { setTimeout(coverageSoon, 1050); return false; }
    return true;
  }
  function isAudible(el) {
    return !el.paused && !el.ended && !el.muted && el.volume > 0;
  }
  let coverageTimer = 0;
  let lastCoverage = '';
  function coverageSoon() {
    if (!coverageTimer) coverageTimer = setTimeout(reportCoverage, 0);
  }
  function reportCoverage() {
    coverageTimer = 0;
    let covered = 0, ready = 0, uncovered = 0, playing = 0;
    const elements = new Set(seen);
    for (const session of live) if (session.element) elements.add(session.element);
    for (const el of elements) {
      if (isCovered(el)) {
        covered++;
        if (isAudible(el)) playing++;
        uncoveredSince.delete(el);
      } else if (isReady(el)) {
        ready++;
        if (isAudible(el)) playing++;
      } else if (isUncovered(el)) {
        uncovered++;
      } else if (!el.isConnected && el.paused) {
        seen.delete(el);
      }
    }
    const key = [covered, ready, uncovered, playing].join(':');
    if (key === lastCoverage || (!lastCoverage && key === '0:0:0:0')) return;
    lastCoverage = key;
    post({ type: 'coverage', covered, ready, uncovered, playing });
  }
  try {
    const play = HTMLMediaElement.prototype.play;
    HTMLMediaElement.prototype.play = function () {
      try { watch(this); coverageSoon(); } catch (e) { /* ignore */ }
      return play.apply(this, arguments);
    };
  } catch (e) { /* no media */ }
  document.addEventListener('playing', (event) => {
    if (event.target instanceof HTMLMediaElement) { watch(event.target); coverageSoon(); }
  }, true);

  // ---------------------------------------------------------------- media events

  const onMediaEvent = (event) => {
    const el = event.target;
    if (!(el instanceof HTMLMediaElement)) return;
    const session = sessionOfElement.get(el);
    if (!session) return;
    try {
      gateFor(el).schedule();
      if (event.type !== 'volumechange') session.sendState();
    } catch (e) { /* keep playing */ }
  };
  for (const type of ['play', 'playing', 'pause', 'seeking', 'seeked', 'ratechange', 'volumechange', 'waiting',
                      'canplay', 'ended', 'durationchange', 'loadedmetadata']) {
    document.addEventListener(type, onMediaEvent, true);
  }

  // While anything plays: keep the schedule ahead of the playhead and the app informed.
  let ticks = 0;
  setInterval(() => {
    ticks++;
    for (const session of live) {
      const el = session.element;
      if (!el || el.paused) continue;
      try {
        if (gates.get(el)) gates.get(el).schedule();
        session.reportPlayed(el.currentTime);
        if (ticks % 5 === 0) session.sendState();
      } catch (e) { /* keep playing */ }
    }
  }, 200);

  // Development only: records the gate's input, output and beep for a few
  // seconds, to measure where bleeps land. Enabled by localStorage 'tonedown.debug'.
  let debugging = false;
  try { debugging = localStorage.getItem('tonedown.debug') === '1'; } catch (e) { /* no storage */ }
  if (debugging) {
    Object.defineProperty(window, '__tonedownProbe', {
      value: (seconds) => new Promise((resolve) => {
        const session = Array.from(live).find((x) => x.element && gates.get(x.element) && gates.get(x.element).routed);
        if (!session) { resolve({ error: 'no routed video' }); return; }
        const gate = gates.get(session.element), ctx = gate.ctx, el = session.element;
        const merger = ctx.createChannelMerger(3);
        const recorder = ctx.createScriptProcessor(1024, 3, 1);
        const sink = ctx.createGain();
        sink.gain.value = 0;
        originalConnect.call(gate.source, merger, 0, 0);
        originalConnect.call(gate.gain, merger, 0, 1);
        originalConnect.call(gate.beepGain, merger, 0, 2);
        originalConnect.call(merger, recorder);
        originalConnect.call(recorder, sink);
        originalConnect.call(sink, ctx.destination);
        const channels = [[], [], []];
        const blocks = [];
        const end = performance.now() + seconds * 1000;
        recorder.onaudioprocess = (event) => {
          blocks.push([event.playbackTime, ctx.currentTime, el.currentTime, channels[0].length]);
          for (let c = 0; c < 3; c++) {
            const data = event.inputBuffer.getChannelData(c);
            for (let i = 0; i < data.length; i += 3) channels[c].push(data[i]);   // 48 kHz to 16 kHz, crude
          }
          if (performance.now() > end) {
            recorder.onaudioprocess = null;
            originalDisconnect.call(merger);
            originalDisconnect.call(recorder);
            const encode = (values) => {
              const pcm = new Int16Array(values.length);
              for (let i = 0; i < values.length; i++) pcm[i] = Math.max(-1, Math.min(1, values[i])) * 32767;
              const bytes = new Uint8Array(pcm.buffer);
              let text = '';
              for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
              return btoa(text);
            };
            resolve({ rate: ctx.sampleRate / 3, blocks, marks: session.allMarks(), input: encode(channels[0]),
                      output: encode(channels[1]), beep: encode(channels[2]), outputLatency: ctx.outputLatency,
                      baseLatency: ctx.baseLatency });
          }
        };
      }),
    });
  }

  // Read-only view for debugging (from DevTools: __tonedownDebug()).
  Object.defineProperty(window, '__tonedownDebug', {
    value: () => ({
      linkState, epoch, settings,
      context: context ? { state: context.state, baseLatency: context.baseLatency, outputLatency: context.outputLatency } : null,
      sessions: Array.from(live).map((s) => ({
        id: s.id, tracks: s.tracks.map((t) => t.mime), failure: s.failure,
        element: s.element ? { time: s.element.currentTime, paused: s.element.paused } : null,
        routed: s.element && gates.get(s.element) ? gates.get(s.element).routed : false,
        gateFailure: s.element && gates.get(s.element) ? gates.get(s.element).failed : null,
        marks: s.allMarks().map((m) => [+m.s.toFixed(2), +m.e.toFixed(2), m.w]),
        scanned: s.scanned.map((r) => r.map((x) => +x.toFixed(2))),
        received: s.received.map((r) => r.map((x) => +x.toFixed(2))),
      })),
    }),
  });
})();
