// Copyright (c) 2022 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Ported from Brave iOS

"use strict";

(function() {
  if (window.__rain__) {
    return;
  }

  const api = {
    execute: function(fn) {
      if (typeof fn === "function") {
        fn();
        return true;
      }
      return false;
    },
    mediaControl: function(action) {
      try {
        var media = window.__rainMediaTarget;
        if (!(media instanceof HTMLMediaElement)) {
          media = null;
          var nodes = document.querySelectorAll("video,audio");
          for (var i = 0; i < nodes.length; i++) {
            if (!nodes[i].paused) {
              media = nodes[i];
            }
          }
          if (!media && nodes.length) {
            media = nodes[nodes.length - 1];
          }
        }
        if (!media) {
          return "no-media";
        }
        if (action === "state") {
          return JSON.stringify({
            paused: media.paused,
            ended: media.ended,
            currentTime: media.currentTime,
            readyState: media.readyState,
            networkState: media.networkState,
            error: media.error ? media.error.code : null,
            visibility: document.visibilityState,
            hidden: document.hidden,
            src: String(media.currentSrc || media.src || "").slice(0, 40)
          });
        }
        if (action === "play") {
          var maybe = media.play();
          if (maybe && typeof maybe.catch === "function") {
            maybe.catch(function() {});
          }
          return "ok";
        }
        if (action === "pause") {
          media.pause();
          return "ok";
        }
        if (action === "pip") {
          if (typeof media.webkitSetPresentationMode === "function") {
            media.webkitSetPresentationMode("picture-in-picture");
            return "ok";
          }
          return "unsupported";
        }
        if (action === "fullscreen") {
          if (typeof media.webkitEnterFullscreen === "function") {
            media.webkitEnterFullscreen();
            return "ok";
          }
          if (media.requestFullscreen) {
            media.requestFullscreen();
            return "ok";
          }
          return "unsupported";
        }
        if (action === "exitfullscreen") {
          if (typeof media.webkitExitFullscreen === "function") {
            media.webkitExitFullscreen();
            return "ok";
          }
          if (document.exitFullscreen) {
            document.exitFullscreen();
            return "ok";
          }
          return "unsupported";
        }
        return "unknown";
      } catch (e) {
        return String(e && e.message ? e.message : e);
      }
    },
    mediaAtPoint: function(x, y) {
      try {
        var impl = window.__rainMediaAtPoint;
        if (typeof impl === "function") {
          return impl(x, y);
        }
      } catch (e) {}
      return null;
    }
  };

  Object.freeze(api);
  Object.freeze(api.execute);
  Object.freeze(api.mediaControl);
  Object.freeze(api.mediaAtPoint);

  Object.defineProperty(window, "__rain__", {
    enumerable: false,
    configurable: false,
    writable: false,
    value: api
  });
})();
