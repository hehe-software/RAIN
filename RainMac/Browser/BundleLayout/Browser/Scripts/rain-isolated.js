// Copyright (c) 2022 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Isolated-world bridge for cosmetic.js. It does not sign messages and it is
// not installed in the page world.

"use strict";
(function () {
  if (window.__rain__) return;
  const names = {cosmetic: "$<cosmetic_handler>", classIds: "$<classids_handler>", stats: "$<stats_handler>"};
  const req = "rain-req-$<event_prefix>", rep = "rain-rep-$<event_prefix>", inv = "rain-inv-$<event_prefix>";
  const frameDocument = Math.random().toString(36).slice(2) + Date.now().toString(36);
  let ids = null, generation = 0, confirmed = false, revision = -1, hello = null;
  let held = [];
  const requests = new Map();
  const completed = new Set(), completedOrder = [];
  const posts = new Set();
  const types = new Set(["xmlhttprequest", "websocket", "ping", "script", "image", "stylesheet", "font", "media", "sub_frame", "object"]);
  function relay(item, error, blocked) {
    if (item.done) return;
    item.done = true;
    clearTimeout(item.timer);
    clearTimeout(item.retryTimer);
    requests.delete(item.id);
    completed.add(item.id); completedOrder.push(item.id);
    if (completedOrder.length > 1024) completed.delete(completedOrder.shift());
    held = held.filter(x => x !== item);
    document.dispatchEvent(new CustomEvent(rep, {detail: error ? {id: item.id, error: error} : {id: item.id, blocked: blocked}}));
  }
  function finishPost(item, error, value) {
    if (item.done) return;
    item.done = true;
    clearTimeout(item.timer); clearTimeout(item.retryTimer);
    posts.delete(item); held = held.filter(x => x !== item);
    if (error) {
      if (item.kind === "cosmetic") console.warn("Rain cosmetics unavailable: " + String(error.message || error));
      item.reject(error);
    } else item.resolve(value);
  }
  function failHello(g) {
    if (g !== generation || !hello) return;
    clearTimeout(hello.timer); hello = null; confirmed = false;
    const queue = held; held = [];
    for (const item of queue) {
      if (item.id) relay(item, "unconfirmed");
      else { finishPost(item, new Error("unconfirmed")); }
    }
  }
  function start() {
    if (hello) clearTimeout(hello.timer);
    const g = ++generation;
    confirmed = false;
    for (const item of requests.values()) {
      clearTimeout(item.retryTimer);
      if (!held.includes(item)) held.push(item);
    }
    for (const item of posts) {
      clearTimeout(item.retryTimer);
      if (!held.includes(item)) held.push(item);
    }
    hello = {timer: setTimeout(() => failHello(g), 2000)};
    const body = {event: "hello", restored: ids !== null};
    if (ids) { body.document = ids.document; body.owner = ids.owner; }
    Promise.resolve().then(() => window.webkit.messageHandlers["$<document_handler>"].postMessage(body)).then(value => {
      if (g !== generation || !hello) return;
      if (!value || typeof value.document !== "string" || typeof value.owner !== "string") { failHello(g); return; }
      clearTimeout(hello.timer); hello = null;
      ids = {document: value.document, owner: value.owner};
      if (revision !== value.revision) {
        document.dispatchEvent(new CustomEvent(inv)); revision = value.revision;
      }
      confirmed = true;
      const queue = held; held = [];
      for (const item of queue) send(item);
    }, () => failHello(g));
  }
  function hold(item) {
    if (item.done || held.includes(item)) return;
    if (held.length >= 64) {
      if (item.id) relay(item, "busy"); else { finishPost(item, new Error("busy")); }
      return;
    }
    held.push(item);
    if (!hello) start();
  }
  function send(item) {
    if (item.done) return;
    if (!confirmed) { hold(item); return; }
    const g = generation;
    item.generation = g;
    const body = Object.assign({}, item.body, ids);
    if (!item.id) {
      if (item.kind === "cosmetic" && (++item.attempt > 6 || Date.now() >= item.deadline)) {
        finishPost(item, new Error("cosmetic retry budget exhausted")); return;
      }
      Promise.resolve().then(() => window.webkit.messageHandlers[names[item.kind]].postMessage(body)).then(value => {
        if (item.done || g !== generation) return;
        finishPost(item, null, value);
      }, error => {
        if (item.done || g !== generation) return;
        const reason = String(error && error.message || error);
        // Cosmetic startup has one consumer per document. A transient native
        // failure is not an empty selector answer; retain this same promise.
        if (item.kind === "cosmetic" && ["unknown", "stale", "unready"].some(x => reason.includes(x))) {
          if (item.attempt >= 6 || Date.now() >= item.deadline) {
            finishPost(item, new Error("cosmetic retry budget exhausted")); return;
          }
          item.retryTimer = setTimeout(() => {
            item.retryTimer = null;
            confirmed = false;
            hold(item);
          }, Math.min(2000, 100 * Math.pow(2, Math.min(item.attempt, 5))));
          return;
        }
        finishPost(item, error);
      });
      return;
    }
    body.id = item.id;
    Promise.resolve().then(() => window.webkit.messageHandlers["$<request_handler>"].postMessage(body)).then(value => {
      if (item.done || g !== generation) return;
      if (typeof value !== "boolean") { relay(item, "invalid"); return; }
      relay(item, null, value);
    }, error => {
      if (item.done || g !== generation) return;
      const reason = String(error && error.message || error);
      if (reason.includes("unknown")) {
        confirmed = false;
        hold(item);
        return;
      }
      if (["busy", "unready", "stale"].some(x => reason.includes(x)) && item.attempt < 3) {
        const delay = [100, 200, 400][item.attempt++];
        if (Date.now() + delay + (reason.includes("unready") ? 2000 : 0) < item.deadline) {
          item.retryTimer = setTimeout(() => send(item), delay); return;
        }
      }
      relay(item, reason);
    });
  }
  document.addEventListener(req, event => {
    let d;
    try { d = JSON.parse(JSON.stringify(event.detail)); } catch (_) { return; }
    if (!d || typeof d.id !== "string" || !/^[a-zA-Z0-9]{1,32}$/.test(d.id) ||
        typeof d.url !== "string" || d.url.length > 4096 || !types.has(d.type) || typeof d.observed !== "boolean") return;
    if (requests.has(d.id) || completed.has(d.id)) return;
    const item = {id: d.id, body: {resourceURL: d.url, resourceType: d.type, observed: d.observed},
                  attempt: 0, deadline: Date.now() + 2500, done: false};
    if (requests.size + posts.size >= 64) { relay(item, "busy"); return; }
    requests.set(item.id, item);
    item.timer = setTimeout(() => relay(item, confirmed ? "timeout" : "unconfirmed"), 2500);
    send(item);
  }, true);
  function stop() {
    ++generation; confirmed = false;
    if (hello) clearTimeout(hello.timer);
    hello = null;
    for (const item of requests.values()) {
      clearTimeout(item.retryTimer);
      if (!held.includes(item)) held.push(item);
    }
    for (const item of posts) {
      clearTimeout(item.retryTimer);
      if (!held.includes(item)) held.push(item);
    }
  }
  window.addEventListener("pagehide", event => {
    if (!event.isTrusted) return;
    stop();
    $<lifecycle_diagnostics>
    if (ids) window.webkit.messageHandlers["$<document_handler>"].postMessage(
      Object.assign({event: "hide", persisted: event.persisted}, ids)).catch(() => {});
  }, true);
  window.addEventListener("pageshow", event => { if (event.isTrusted && event.persisted) start(); }, true);
  function post(kind, body) {
    if (!names[kind]) return Promise.reject(new Error("unknown handler"));
    return new Promise((resolve, reject) => {
      const item = {kind: kind, body: Object.assign({}, body || {}, {frameDocument: frameDocument}), resolve: resolve, reject: reject, attempt: 0, deadline: Date.now() + 30000};
      if (posts.size + requests.size >= 64) { finishPost(item, new Error("busy")); return; }
      if (kind === "cosmetic") item.timer = setTimeout(() =>
        finishPost(item, new Error("cosmetic retry budget exhausted")), 30000);
      posts.add(item);
      send(item);
    });
  }
  const api = {postMessage: post, postMessageWithReply: post,
    get identityState() { return {confirmed: confirmed, wouldPark: !confirmed}; }};
  Object.freeze(api); Object.freeze(post);
  Object.defineProperty(window, "__rain__", {value: api, configurable: false, writable: false});
  start();
})();
