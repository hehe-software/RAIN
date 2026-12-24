// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// The page's own Picture in Picture, answered by a Rain floating video
// (mac-floating-videos 1.D). WebKit's Picture in Picture is off in a macOS
// WKWebView, so a player's PiP button or its own menu item asked and nothing
// happened. Page world, every frame, document start: a request becomes an event
// on the video; the isolated world (sidebarMedia.js) checks the user's gesture
// and asks Rain to float it, then answers with an event the promise settles on.
(function () {
  'use strict';
  var rainWrap = $<native_helper>;
  var V = window.HTMLVideoElement && HTMLVideoElement.prototype;
  var D = window.Document && Document.prototype;
  if (!V || !D || typeof V.requestPictureInPicture !== 'function') return;

  var nativeSupports = V.webkitSupportsPresentationMode;
  var nativeSetMode = V.webkitSetPresentationMode;
  var nativeMode = Object.getOwnPropertyDescriptor(V, 'webkitPresentationMode');
  var active = null;
  var pending = new Map();
  var exits = [];

  function define(target, name, descriptor) {
    try {
      var old = Object.getOwnPropertyDescriptor(target, name);
      // Each replacement prints as the function it replaces (nativeMask.js).
      ['value', 'get', 'set'].forEach(function (kind) {
        if (old && typeof descriptor[kind] === 'function') descriptor[kind] = rainWrap(descriptor[kind], old[kind]);
      });
      descriptor.configurable = true;
      descriptor.enumerable = old ? old.enumerable : true;
      if ('value' in descriptor) descriptor.writable = true;
      Object.defineProperty(target, name, descriptor);
    } catch (e) {}
  }
  function ask(video, what) {
    video.dispatchEvent(new Event('rainpictureinpicture' + what, {bubbles: true, composed: true}));
  }
  function pictureInPictureWindow() {
    var w = new EventTarget();
    w.width = Math.round(window.innerWidth);
    w.height = Math.round(window.innerHeight);
    w.onresize = null;
    return w;
  }
  function fire(video, type) {
    var event = new Event(type, {bubbles: true});
    if (type !== 'webkitpresentationmodechanged') {
      try { Object.defineProperty(event, 'pictureInPictureWindow', {value: pictureInPictureWindow()}); } catch (e) {}
    }
    video.dispatchEvent(event);
  }
  function refusal(message, name) { return new DOMException(message, name); }
  // Rain's answers travel as events on the video; one inside a closed shadow tree never
  // shows as their target, so it can't wait for one.
  function closedShadow(node) {
    for (var root = node.getRootNode(); root instanceof ShadowRoot; root = root.host.getRootNode()) {
      if (root.mode === 'closed') return true;
    }
    return false;
  }

  define(V, 'requestPictureInPicture', {value: function requestPictureInPicture() {
    var video = this;
    if (!(video instanceof HTMLVideoElement)) return Promise.reject(new TypeError('Illegal invocation'));
    if (video.disablePictureInPicture) {
      return Promise.reject(refusal('Picture in Picture is disabled for this video.', 'InvalidStateError'));
    }
    if (!video.isConnected) return Promise.reject(refusal('The video is not in a document.', 'InvalidStateError'));
    if (active === video) return Promise.resolve(pictureInPictureWindow());
    if (closedShadow(video)) {
      return Promise.reject(refusal('Rain can’t float a video in a closed shadow tree.', 'NotSupportedError'));
    }
    return new Promise(function (resolve, reject) {
      var earlier = pending.get(video);
      if (earlier) { clearTimeout(earlier.timer); earlier.reject(refusal('A newer request replaced this one.', 'AbortError')); }
      var entry = {resolve: resolve, reject: reject, timer: 0};
      // Rain answers at once; this only covers a request that never reaches it.
      entry.timer = setTimeout(function () {
        if (pending.get(video) !== entry) return;
        pending.delete(video);
        reject(refusal('Rain could not float this video.', 'NotAllowedError'));
      }, 5000);
      pending.set(video, entry);
      ask(video, 'request');
    });
  }});

  define(D, 'exitPictureInPicture', {value: function exitPictureInPicture() {
    if (!active || !active.isConnected) {
      return Promise.reject(refusal('No video is in Picture in Picture.', 'InvalidStateError'));
    }
    var video = active;
    return new Promise(function (resolve) {
      exits.push(resolve);
      setTimeout(resolve, 5000);
      ask(video, 'exit');
    });
  }});

  define(D, 'pictureInPictureEnabled', {get: function () { return true; }});
  define(D, 'pictureInPictureElement', {get: function () {
    var node = active && active.isConnected ? active : null;
    // Retarget to this document, as for a video inside a shadow tree.
    while (node && node.getRootNode() !== this) node = node.getRootNode().host || null;
    return node;
  }});

  // The Safari-style API, as players written for Safari use it.
  if (typeof nativeSupports === 'function') {
    define(V, 'webkitSupportsPresentationMode', {value: function webkitSupportsPresentationMode(mode) {
      return mode === 'picture-in-picture' ? true : nativeSupports.call(this, mode);
    }});
  }
  if (typeof nativeSetMode === 'function') {
    define(V, 'webkitSetPresentationMode', {value: function webkitSetPresentationMode(mode) {
      if (mode === 'picture-in-picture') {
        if (active !== this) this.requestPictureInPicture().catch(function () {});
        return;
      }
      if (mode === 'inline' && active === this) {
        document.exitPictureInPicture().catch(function () {});
        return;
      }
      return nativeSetMode.call(this, mode);
    }});
  }
  if (nativeMode && typeof nativeMode.get === 'function') {
    define(V, 'webkitPresentationMode', {get: function () {
      return this === active ? 'picture-in-picture' : nativeMode.get.call(this);
    }});
  }

  // The isolated world's answers, on the video.
  window.addEventListener('rainpictureinpictureenter', function (event) {
    var video = event.composedPath()[0];
    if (!(video instanceof HTMLVideoElement)) return;
    active = video;
    var entry = pending.get(video);
    if (entry) { pending.delete(video); clearTimeout(entry.timer); entry.resolve(pictureInPictureWindow()); }
    fire(video, 'enterpictureinpicture');
    fire(video, 'webkitpresentationmodechanged');
  }, true);
  // An answer about a video that left its document comes on the document.
  window.addEventListener('rainpictureinpicturerefuse', function (event) {
    var target = event.composedPath()[0];
    var videos = target instanceof HTMLVideoElement ? [target]
      : Array.from(pending.keys()).filter(function (video) { return !video.isConnected; });
    videos.forEach(function (video) {
      var entry = pending.get(video);
      if (!entry) return;
      pending.delete(video);
      clearTimeout(entry.timer);
      entry.reject(refusal('Rain could not float this video. Picture in Picture needs a click or a key press.', 'NotAllowedError'));
    });
  }, true);
  window.addEventListener('rainpictureinpictureleave', function (event) {
    var target = event.composedPath()[0];
    var video = target instanceof HTMLVideoElement ? target : active;
    if (!video || active !== video) return;
    active = null;
    var waiting = exits;
    exits = [];
    waiting.forEach(function (resolve) { resolve(); });
    fire(video, 'leavepictureinpicture');
    fire(video, 'webkitpresentationmodechanged');
  }, true);
})();
