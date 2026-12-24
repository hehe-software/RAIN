// Copyright (c) 2022 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Ported from Brave iOS PlaylistSwizzlerScript.js
// Injected only into the hidden Playlist re-detect web view, never visible tabs.

"use strict";

(function () {
  function strip(name) {
    try {
      if (name in window) {
        delete window[name];
      }
    } catch (e) {}
  }
  strip("MediaSource");
  strip("WebKitMediaSource");
  strip("ManagedMediaSource");
})();
