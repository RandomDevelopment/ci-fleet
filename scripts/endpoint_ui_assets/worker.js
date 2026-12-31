"use strict";

const interval = 15000;
const minimumInterval = 5000;
const maxInterval = 120000;
const maxBytes = 1024 * 1024;
const pauseMessage = "Refresh paused while you use this view. Displayed measurements are from the last update.";
const refreshStatus = document.getElementById("refresh-status");
const pauseButton = document.getElementById("pause-refresh");
const refreshButton = document.getElementById("refresh-now");
let observations = document.getElementById("observations");
let paused = false;
let refreshFailed = false;
let delay = interval;
let nextRefresh = performance.now() + interval;
let timer;
let request;

function report(message) {
  if (refreshFailed) message = `Refresh unavailable. Displayed measurements are from the last loaded page. ${message}`.trim();
  if (paused) message = `${message} Automatic refresh is paused.`.trim();
  if (refreshStatus.textContent !== message) {
    refreshStatus.textContent = message;
  }
}

function schedule() {
  clearTimeout(timer);
  if (paused || document.hidden || request) return;
  const remaining = Math.max(0, nextRefresh - performance.now());
  if (!remaining && observations.contains(document.activeElement)) {
    report(pauseMessage);
    return;
  }
  timer = setTimeout(refresh, remaining);
}

async function readPage(response) {
  if (![200, 409].includes(response.status) ||
      !response.headers.get("content-type")?.startsWith("text/html;") ||
      Number(response.headers.get("content-length")) > maxBytes) {
    throw new Error("Invalid refresh response");
  }

  const reader = response.body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let html = "";
  let bytes = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      bytes += value.byteLength;
      if (bytes > maxBytes) throw new Error("Refresh response too large");
      html += decoder.decode(value, { stream: true });
    }
    return new DOMParser().parseFromString(html + decoder.decode(), "text/html");
  } finally {
    await reader.cancel();
  }
}

async function refresh(manual = false) {
  if (request || document.hidden || (paused && !manual)) return;
  if (observations.contains(document.activeElement)) {
    report(pauseMessage);
    return;
  }

  clearTimeout(timer);
  refreshButton.setAttribute("aria-disabled", "true");
  if (manual) report("Refreshing view.");
  const started = performance.now();
  request = new AbortController();
  const timeout = setTimeout(() => request.abort(), 8000);
  let retryAfterFocus = false;
  try {
    const response = await fetch(location.pathname + location.search, {
      cache: "no-store",
      mode: "same-origin",
      redirect: "error",
      signal: request.signal,
    });
    const updated = (await readPage(response)).getElementById("observations");
    request.signal.throwIfAborted();
    if (!updated) throw new Error("Worker view missing");
    const available = updated.dataset.available === "true";
    if (!document.hidden) {
      if (observations.contains(document.activeElement)) {
        retryAfterFocus = available;
        report(pauseMessage);
      } else {
        observations.replaceWith(updated);
        observations = updated;
        refreshFailed = false;
        report(manual ? (available ? "View refreshed." : "Observations unavailable.") : "");
      }
    }
    delay = available ? interval : Math.min(delay * 2, maxInterval);
  } catch {
    if (!document.hidden && request.signal.reason !== "cancelled") {
      refreshFailed = true;
      report("");
      delay = Math.min(delay * 2, maxInterval);
    }
  } finally {
    clearTimeout(timeout);
    request = undefined;
    refreshButton.removeAttribute("aria-disabled");
    nextRefresh = started + (retryAfterFocus ? minimumInterval : delay);
    schedule();
  }
}

pauseButton.addEventListener("click", () => {
  paused = !paused;
  pauseButton.textContent = paused ? "Resume refresh" : "Pause refresh";
  if (paused) request?.abort("cancelled");
  report("");
  schedule();
});
refreshButton.addEventListener("click", () => refresh(true));
document.getElementById("refresh-controls").hidden = false;
document.addEventListener("visibilitychange", () => {
  if (document.hidden && request) {
    request.abort("cancelled");
    report("");
  }
  schedule();
});
document.addEventListener("focusout", () => queueMicrotask(schedule));
document.addEventListener("click", (event) => {
  if (event.target.id !== "diagnostic-download") return;
  const preview = document.getElementById("diagnostic-preview");
  const url = URL.createObjectURL(new Blob([preview.textContent], { type: "application/json" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = "ci-fleet-worker-diagnostics.json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 0);
});
schedule();
