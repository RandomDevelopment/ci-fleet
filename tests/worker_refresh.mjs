import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

let now = 0;
let focused = false;
const calls = [];
const timers = new Map();
const events = {};
const status = {};
const view = { contains: () => focused, dataset: { available: "true" } };
const document = {
  hidden: false,
  addEventListener: (name, handler) => { events[name] = handler; },
  getElementById: id => id === "observations" ? view : status,
};
const source = new URL("../scripts/endpoint_ui_assets/worker.js", import.meta.url);
vm.runInNewContext(readFileSync(source, "utf8"), {
  document, performance: { now: () => now }, location: { pathname: "/jobs", search: "?state=running" },
  setTimeout(fn, delay) { timers.set(fn, delay); return fn; },
  clearTimeout(fn) { timers.delete(fn); },
  AbortController, TextDecoder, queueMicrotask,
  DOMParser: class { parseFromString() { focused = true; return document; } },
  async fetch(path, options) {
    calls.push({ path, cache: options.cache, redirect: options.redirect });
    if (calls.length > 1) throw new Error("offline");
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
await tick(15000);
assert.match(status.textContent, /paused/);
focused = false;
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
