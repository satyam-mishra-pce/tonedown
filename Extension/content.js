// ToneDown content script (the extension's isolated world).
//
// Hands the page script a private MessageChannel, and relays its messages to
// the service worker, which talks to the ToneDown app. Runtime messaging only
// carries JSON, so audio bytes are base64-encoded here.
(() => {
  'use strict';
  const TAG = '__tonedown';
  const channel = new MessageChannel();
  let handedOver = false;
  let runtime = null;

  window.addEventListener('message', (event) => {
    if (event.source !== window || !event.data || typeof event.data !== 'object') return;
    if (event.data[TAG] !== 'ready') return;
    event.stopImmediatePropagation();
    if (handedOver) return;
    handedOver = true;
    window.postMessage({ [TAG]: 'port' }, '*', [channel.port2]);
  }, true);
  // In case the page script started first and its 'ready' was missed.
  window.postMessage({ [TAG]: 'ping' }, '*');

  function connect() {
    try {
      runtime = chrome.runtime.connect({ name: 'tonedown-page' });
    } catch (e) {
      runtime = null;   // the extension was reloaded or removed
      return;
    }
    runtime.onMessage.addListener((message) => channel.port1.postMessage(message));
    runtime.onDisconnect.addListener(() => {
      runtime = null;
      channel.port1.postMessage({ type: 'status', state: 'connecting' });
    });
  }

  function base64(buffer) {
    const bytes = new Uint8Array(buffer);
    if (typeof bytes.toBase64 === 'function') return bytes.toBase64();
    let text = '';
    for (let i = 0; i < bytes.length; i += 0x8000) {
      text += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    }
    return btoa(text);
  }

  channel.port1.onmessage = (event) => {
    const message = event.data;
    if (!message || typeof message !== 'object') return;
    if (message.data instanceof ArrayBuffer) message.data = base64(message.data);
    if (!runtime) connect();
    if (!runtime) return;
    try {
      runtime.postMessage(message);
    } catch (e) {
      runtime = null;
    }
  };
})();
