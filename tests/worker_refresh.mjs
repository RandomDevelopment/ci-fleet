import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

let now = 0;
let focused = false;
let offline = false;
let signal;
let replacements = 0;
const calls = [];
const timers = new Map();
const events = {};
const status = {};
const controls = { hidden: true };
const pause = { addEventListener(name, handler) { this[name] = handler; } };
const refresh = {
  ...pause,
  setAttribute(name, value) { this[name] = value; },
  removeAttribute(name) { delete this[name]; },
};
const view = {
  contains: () => focused,
  dataset: { available: "true" },
  replaceWith() { replacements++; },
};
const elements = {
  observations: view, "refresh-status": status, "refresh-controls": controls,
  "pause-refresh": pause, "refresh-now": refresh,
};
const document = {
  hidden: false,
  addEventListener: (name, handler) => { events[name] = handler; },
  getElementById: id => elements[id],
};
const source = new URL("../scripts/endpoint_ui_assets/worker.js", import.meta.url);
vm.runInNewContext(readFileSync(source, "utf8"), {
  document, performance: { now: () => now }, location: { pathname: "/jobs", search: "?state=running" },
  setTimeout(fn, delay) { timers.set(fn, delay); return fn; },
  clearTimeout(fn) { timers.delete(fn); },
  AbortController, TextDecoder, queueMicrotask,
  DOMParser: class { parseFromString() { return document; } },
  async fetch(path, options) {
    calls.push({ path, cache: options.cache, redirect: options.redirect });
    signal = options.signal;
    if (offline) throw new Error("offline");
    return new Response("view", { headers: { "content-type": "text/html; charset=utf-8" } });
  },
});

async function tick(expected) {
  assert.equal(timers.size, 1);
  const [[fn, delay]] = timers;
  assert.equal(delay, expected);
  timers.delete(fn);
  now += delay;
  await fn();
}

// Focus moves into the view while the first request is in flight.
assert.equal(controls.hidden, false);
const first = tick(15000);
focused = true;
await first;
assert.equal(replacements, 0);
assert.match(status.textContent, /paused/);
focused = false;
offline = true;
events.focusout();
await tick(5000);
for (const delay of [30000, 60000, 120000, 120000]) await tick(delay);
assert.equal(calls.length, 6);
for (const call of calls) {
  assert.deepEqual(call, { path: "/jobs?state=running", cache: "no-store", redirect: "error" });
}
document.hidden = true;
events.visibilitychange();
assert.equal(timers.size, 0);
document.hidden = false;
events.visibilitychange();
focused = true;
await tick(120000);
assert.equal(calls.length, 6);
assert.equal(timers.size, 0);
assert.match(status.textContent, /paused/);

// A manual refresh can run while paused, without starting a second request or timer.
focused = false;
events.focusout();
pause.click();
assert.equal(pause.textContent, "Resume refresh");
assert.match(status.textContent, /paused/);
await refresh.click();
assert.match(status.textContent, /unavailable.*paused/);
assert.equal(timers.size, 0);
pause.click();
assert.match(status.textContent, /unavailable/);
assert.doesNotMatch(status.textContent, /paused/);
pause.click();
offline = false;
const manual = refresh.click();
assert.equal(refresh["aria-disabled"], "true");
await refresh.click();
await manual;
assert.equal(calls.length, 8);
assert.equal(replacements, 1);
assert.equal(refresh["aria-disabled"], undefined);
assert.match(status.textContent, /refreshed.*paused/);
assert.doesNotMatch(status.textContent, /unavailable/);
assert.equal(timers.size, 0);

// Pausing and hiding cancel in-flight requests, even if the response arrives after resuming.
pause.click();
assert.equal(pause.textContent, "Pause refresh");
const automatic = tick(15000);
pause.click();
assert.equal(signal.aborted, true);
pause.click();
await automatic;
assert.equal(replacements, 1);
assert.equal(status.textContent, "");
const pending = refresh.click();
document.hidden = true;
events.visibilitychange();
assert.equal(signal.aborted, true);
await pending;
await refresh.click();
assert.equal(calls.length, 10);
assert.equal(replacements, 1);
assert.equal(timers.size, 0);
document.hidden = false;
events.visibilitychange();
await tick(15000);
assert.equal(replacements, 2);
assert.equal(status.textContent, "");

// A successful HTTP request can still contain an unavailable snapshot.
view.dataset.available = "false";
await refresh.click();
assert.match(status.textContent, /unavailable/);
view.dataset.available = "true";
await tick(30000);
assert.equal(status.textContent, "");
await tick(15000);
