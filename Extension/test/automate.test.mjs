// Checks the gate's AudioParam scheduling (page.js `automate`) against a fake
// AudioParam that evaluates the scheduled automation. Run: node Extension/test/automate.test.mjs
import fs from 'node:fs';
import assert from 'node:assert/strict';

const source = fs.readFileSync(new URL('../page.js', import.meta.url), 'utf8');
const grab = (name) => {
  const start = source.indexOf(`function ${name}(`);
  let depth = 0, i = source.indexOf('{', start);
  for (; i < source.length; i++) {
    if (source[i] === '{') depth++;
    if (source[i] === '}' && --depth === 0) break;
  }
  return source.slice(start, i + 1);
};
const RAMP = Number(/const RAMP = ([\d.]+)/.exec(source)[1]);

// Minimal AudioParam: setValueAtTime, linearRampToValueAtTime, cancelAndHoldAtTime.
class FakeParam {
  constructor(value) { this.events = [{ type: 'set', time: 0, value }]; }
  valueAt(time) {
    let value = this.events[0].value, prevTime = 0;
    for (const e of this.events) {
      if (e.time > time) {
        if (e.type === 'ramp') return value + (e.value - value) * Math.max(0, (time - prevTime)) / Math.max(1e-9, e.time - prevTime);
        break;
      }
      value = e.value; prevTime = e.time;
    }
    return value;
  }
  cancelAndHoldAtTime(time) {
    const held = this.valueAt(time);
    this.events = this.events.filter((e) => e.time < time);
    this.events.push({ type: 'set', time, value: held });
  }
  setValueAtTime(value, time) { this.push({ type: 'set', time, value }); }
  linearRampToValueAtTime(value, time) { this.push({ type: 'ramp', time, value }); }
  push(event) {
    const last = this.events[this.events.length - 1];
    assert.ok(event.time >= last.time - 1e-12, `event at ${event.time} before ${last.time}`);
    this.events.push(event);
  }
}

const automate = new Function('RAMP', 'hold', 'inside', `${grab('automate')}; return automate;`)(
  RAMP,
  (param, time) => param.cancelAndHoldAtTime(time),
  (spans, t) => spans.some(([a, b]) => a <= t && t < b),
);

// Context time `now` = 10 s, media time t = 100 s, so media m plays at 10 + (m - 100) / rate.
function check(name, spans, rate = 1) {
  const param = new FakeParam(1);
  automate(param, spans, 0, 1, 10, 100, rate, true);
  for (const [a, b] of spans) {
    // Every span must be fully at 0 from one ramp after its start (or after now) to its end.
    const from = Math.max(10 + (a - 100) / rate, 10 + 2 * RAMP) + RAMP;
    for (let m = from; m < 10 + (b - 100) / rate; m += 0.001) {
      assert.equal(param.valueAt(m), 0, `${name}: span [${a}, ${b}] audible at context ${m.toFixed(4)}`);
    }
  }
  console.log('ok', name);
}

check('one word ahead', [[100.5, 100.8]]);
check('word starting within one ramp of the playhead', [[100.003, 100.3]]);
check('word starting within two ramps', [[100.008, 100.3]]);
check('playhead inside a word', [[99.9, 100.2]]);
check('two words 3 ms apart', [[100.2, 100.5], [100.503, 100.8]]);
check('two words 12 ms apart', [[100.2, 100.5], [100.512, 100.8]]);
check('at 2x speed', [[100.2, 100.5], [100.504, 100.9]], 2);

// Between spans, sound comes back.
const param = new FakeParam(1);
automate(param, [[100.2, 100.3], [100.6, 100.7]], 0, 1, 10, 100, 1, true);
assert.equal(param.valueAt(10.45), 1, 'sound returns between words');
assert.equal(param.valueAt(10.1), 1, 'sound plays before the first word');
console.log('ok sound returns between words');
