'use strict';

const STATES = {
  connected: 'Listening ahead, no delay',
  connecting: 'Connecting to ToneDown…',
  off: 'ToneDown is switched off',
  unavailable: 'ToneDown isn\'t running',
  idle: 'Waiting for a video',
};

function render(info) {
  const stateLine = document.getElementById('state');
  const main = document.getElementById('main');
  stateLine.textContent = STATES[info.state] || info.state;
  main.textContent = '';

  if (info.state === 'unavailable') {
    const p = document.createElement('p');
    p.className = 'muted';
    p.textContent = info.reason || 'Open ToneDown on this Mac to bleep swearing in videos here.';
    main.append(p);
    return;
  }

  if (info.state === 'connected' && info.delayed) {
    // Something audible here can't be heard ahead, so the whole browser goes through the delay.
    stateLine.textContent = 'Listening ahead, through ToneDown\'s delay';
  }

  const count = document.createElement('div');
  count.innerHTML = `<span class="count">${info.bleeped}</span> <span class="muted">${info.bleeped === 1 ? 'word' : 'words'} bleeped on this page</span>`;
  main.append(count);

  if (!info.videos.length) {
    const p = document.createElement('p');
    p.className = 'muted';
    p.textContent = 'No video playing here yet.';
    main.append(p);
    return;
  }
  const list = document.createElement('ul');
  for (const video of info.videos) {
    const item = document.createElement('li');
    item.textContent = video.title || video.url || 'Video';
    if (video.failure) {
      const why = document.createElement('span');
      why.className = 'why';
      why.textContent = `Can't listen ahead: ${video.failure}`;
      item.append(why);
    }
    list.append(item);
  }
  main.append(list);
}

chrome.tabs.query({ active: true, currentWindow: true }, ([tab]) => {
  chrome.runtime.sendMessage({ type: 'popup', tabId: tab ? tab.id : -1 }, (info) => {
    if (info) render(info);
  });
});
