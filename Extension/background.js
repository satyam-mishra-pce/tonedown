// ToneDown service worker.
//
// Holds one native messaging connection to the ToneDown app (through the
// `dev.tonedown.bridge` host) and routes messages between it and every frame
// that plays media. Media IDs are prefixed with the frame's port so they are
// unique on the app's side.
'use strict';

const HOST = 'dev.tonedown.bridge';
const RETRY_MS = [2000, 5000, 10000, 30000];

let native = null;
let state = 'idle';          // idle, connecting, connected, unavailable, off
let reason = '';
let settings = null;
// Bumps with every new native connection. Starts from the clock so a restarted
// service worker never repeats a value a page has already seen.
let epoch = Date.now();
let failures = 0;
let retryTimer = null;
let lastAttempt = 0;

const pages = new Map();     // page id -> { port, tabId, frameId, media: Map(local id -> info), coverage }
let nextPage = 1;
const tabStats = new Map();  // tab id -> { bleeped, videos }

function status() {
  return { type: 'status', state: settings && !settings.enabled && state === 'connected' ? 'off' : state,
           reason, settings, epoch };
}

function broadcast(message) {
  for (const page of pages.values()) {
    try { page.port.postMessage(message); } catch (e) { /* closing */ }
  }
}

function setState(next, why) {
  state = next;
  reason = why || '';
  broadcast(status());
  updateBadges();
}

function connectNative() {
  if (native) return;
  clearTimeout(retryTimer);
  retryTimer = null;
  lastAttempt = Date.now();
  epoch += 1;
  setState('connecting');
  let port;
  try {
    port = chrome.runtime.connectNative(HOST);
  } catch (e) {
    setState('unavailable', 'The ToneDown helper is not installed.');
    scheduleRetry();
    return;
  }
  native = port;
  port.onMessage.addListener((message) => fromNative(port, message));
  port.onDisconnect.addListener(() => {
    if (native !== port) return;
    native = null;
    const error = chrome.runtime.lastError && chrome.runtime.lastError.message;
    if (state !== 'unavailable') {
      setState('unavailable', error && /not found/i.test(error)
        ? 'The ToneDown helper is not installed. Open ToneDown and turn on browser support.'
        : 'ToneDown isn\'t running.');
    }
    scheduleRetry();
  });
  port.postMessage({ type: 'hello', browser: navigator.userAgent, version: chrome.runtime.getManifest().version });
}

function scheduleRetry() {
  if (retryTimer || !hasMedia()) return;
  const delay = RETRY_MS[Math.min(failures, RETRY_MS.length - 1)];
  failures += 1;
  retryTimer = setTimeout(() => {
    retryTimer = null;
    if (hasMedia()) connectNative();
  }, delay);
}

function hasMedia() {
  for (const page of pages.values()) if (page.media.size) return true;
  return false;
}

function fromNative(port, message) {
  if (native !== port) return;
  switch (message.type) {
    case 'hello':
      failures = 0;
      settings = message.settings || settings;
      setState('connected');
      lastCoverage = '';
      sendCoverage();
      break;
    case 'settings':
      settings = message.settings;
      broadcast(status());
      updateBadges();
      break;
    case 'unavailable':
      setState('unavailable', message.reason || 'ToneDown isn\'t running.');
      break;
    case 'marks': {
      const split = String(message.media || '').indexOf(':');
      const page = pages.get(Number(message.media.slice(0, split)));
      if (!page) return;
      const local = message.media.slice(split + 1);
      const info = page.media.get(local);
      if (info && message.failure) info.failure = message.failure;
      try { page.port.postMessage(Object.assign({}, message, { media: local })); } catch (e) { /* closing */ }
      break;
    }
  }
}

function fromPage(id, page, message) {
  if (message.media) {
    if (message.type === 'open') {
      page.media.set(message.media, { title: message.title, url: message.url, failure: null });
    } else if (message.type === 'close') {
      page.media.delete(message.media);
    } else if (message.type === 'failure') {
      const info = page.media.get(message.media);
      if (info) info.failure = message.reason;
    }
  }
  if (message.type === 'bleeped') {
    const stats = statsFor(page.tabId);
    stats.bleeped += 1;
    updateBadge(page.tabId);
  }
  if (message.type === 'coverage') {
    const playing = message.playing | 0;
    const wasPlaying = page.coverage ? page.coverage.playing : 0;
    // When a gated video was last heard playing: now, if it plays or just stopped.
    page.coverage = { covered: message.covered | 0, ready: message.ready | 0, uncovered: message.uncovered | 0, playing,
                      lastPlaying: playing || wasPlaying ? Date.now() : (page.coverage ? page.coverage.lastPlaying : 0) };
    sendCoverage();
    if (!playing) setTimeout(sendCoverage, LINGER_MS + 100);
    return;
  }
  if (message.type === 'failure') return;
  if (!native) {
    if (message.type === 'open' && Date.now() - lastAttempt > 2000) connectNative();
    if (!native) return;
  }
  const forward = message.media ? Object.assign({}, message, { media: id + ':' + message.media }) : message;
  try { native.postMessage(forward); } catch (e) { /* reconnects on the next message */ }
}

chrome.runtime.onConnect.addListener((port) => {
  if (port.name !== 'tonedown-page') return;
  const id = nextPage++;
  const page = { port, tabId: port.sender && port.sender.tab ? port.sender.tab.id : -1,
                 frameId: port.sender ? port.sender.frameId : 0, media: new Map() };
  pages.set(id, page);
  port.onMessage.addListener((message) => fromPage(id, page, message));
  port.onDisconnect.addListener(() => {
    if (native) {
      for (const local of page.media.keys()) {
        try { native.postMessage({ type: 'close', media: id + ':' + local }); } catch (e) { /* gone */ }
      }
    }
    pages.delete(id);
    sendCoverage();
  });
  // A new video is a good moment to look for ToneDown again (the user may have just opened it).
  if (!native && Date.now() - lastAttempt > 2000) connectNative();
  port.postMessage(status());
});

// ---------------------------------------------------------------- coverage

// ToneDown takes this browser off its delayed path only while everything
// audible in it is gated by the page script. Frames report their own media.
// An audible tab is accounted for only while one of its frames is playing a
// gated video (or did a moment ago: Chrome keeps a tab "audible" for a while
// after its sound stops) or reports an ungated sound. Any other audible tab
// (browser pages, other extensions, WebAudio sound, frames the script can't
// run in) counts as uncovered.
const audibleTabs = new Set();
const LINGER_MS = 5000;   // Chrome keeps a tab "audible" about 3 s after its sound stops
let lastCoverage = '';

function sendCoverage() {
  let covered = 0, ready = 0, uncovered = 0, playing = 0;
  const accounted = new Set();
  const now = Date.now();
  for (const page of pages.values()) {
    const c = page.coverage;
    if (!c) continue;
    covered += c.covered;
    ready += c.ready;
    uncovered += c.uncovered;
    playing += c.playing;
    if (c.uncovered || c.playing || now - c.lastPlaying < LINGER_MS) accounted.add(page.tabId);
  }
  for (const tabId of audibleTabs) if (!accounted.has(tabId)) uncovered += 1;
  const key = [covered, ready, uncovered, playing].join(':');
  if (key === lastCoverage || !native || state !== 'connected') return;
  lastCoverage = key;
  try { native.postMessage({ type: 'coverage', covered, ready, uncovered, playing }); } catch (e) { /* reconnects later */ }
}

chrome.tabs.query({ audible: true }).then((tabs) => {
  for (const tab of tabs) audibleTabs.add(tab.id);
  sendCoverage();
}).catch(() => {});
chrome.tabs.onUpdated.addListener((tabId, change) => {
  if (change.audible === undefined) return;
  if (change.audible) audibleTabs.add(tabId); else audibleTabs.delete(tabId);
  sendCoverage();
});

// ---------------------------------------------------------------- badge and popup

function statsFor(tabId) {
  let stats = tabStats.get(tabId);
  if (!stats) {
    stats = { bleeped: 0 };
    tabStats.set(tabId, stats);
  }
  return stats;
}

function updateBadge(tabId) {
  if (tabId < 0) return;
  const stats = statsFor(tabId);
  const text = state === 'connected' && stats.bleeped ? String(stats.bleeped) : '';
  chrome.action.setBadgeText({ tabId, text }).catch(() => {});
  chrome.action.setBadgeBackgroundColor({ tabId, color: '#FF6B57' }).catch(() => {});
}

function updateBadges() {
  for (const tabId of tabStats.keys()) updateBadge(tabId);
}

chrome.tabs.onRemoved.addListener((tabId) => {
  tabStats.delete(tabId);
  if (audibleTabs.delete(tabId)) sendCoverage();
});
chrome.tabs.onUpdated.addListener((tabId, change) => {
  if (change.status === 'loading' && change.url) {
    tabStats.delete(tabId);
    chrome.action.setBadgeText({ tabId, text: '' }).catch(() => {});
  }
});

// The popup asks what's happening in its tab.
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (message && message.type === 'popup') {
    const videos = [];
    for (const page of pages.values()) {
      if (page.tabId !== message.tabId) continue;
      for (const info of page.media.values()) videos.push(info);
    }
    reply({ state: status().state, reason, videos, bleeped: statsFor(message.tabId).bleeped,
            delayed: !!(settings && settings.delayed) });
  }
});
