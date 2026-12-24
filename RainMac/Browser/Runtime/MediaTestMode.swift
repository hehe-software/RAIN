// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit

/// Debug-only developer QA. Ordinary launches and Release builds never install this.
///
/// Opt in with `--rain-test-muted`, or on the QA bundle when its copied Info.plist
/// has `RainQAMuted` set. That mode:
/// - sets `mediaTypesRequiringUserActionForPlayback` to `.all` (no audible autoplay)
/// - injects a page-world script that forces HTML `<video>` and `<audio>` to `muted`
///   and `volume` 0, including `play()`, property setters, and nodes inserted later
/// - constructs WebAudio contexts suspended and ignores `resume()`
///
/// WebAudio is affected on purpose so those contexts cannot produce sound. This is
/// not an audio-fidelity claim, and it does not promise silence. It does not mute
/// the system, call private WebKit API, or cover WebRTC, or audio that never
/// touches `HTMLMediaElement` or `AudioContext` in the page.
enum MediaTestMode {
    static var isEnabled: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--rain-test-muted") {
            return true
        }
        // QA copies set RainQAMuted on the local artifact only. A sky or
        // LaunchServices relaunch drops process arguments; the flag does not.
        return Bundle.main.bundleIdentifier == "hehe.software.rain.mac.qa"
            && (Bundle.main.object(forInfoDictionaryKey: "RainQAMuted") as? Bool) == true
        #else
        false
        #endif
    }

    #if DEBUG
    static let userScript = WKUserScript(
        source: script,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false,
        in: .page
    )

    /// Page-world mute. Installed only when `isEnabled` is true.
    static let script = #"""
    (() => {
      if (window.__rainTestMuted) return;
      try {
        Object.defineProperty(window, "__rainTestMuted", { value: true });
      } catch (e) {
        return;
      }

      const mediaProto = window.HTMLMediaElement && HTMLMediaElement.prototype;
      const nativeMuted = mediaProto && Object.getOwnPropertyDescriptor(mediaProto, "muted");
      const nativeVolume = mediaProto && Object.getOwnPropertyDescriptor(mediaProto, "volume");

      function silence(el) {
        if (!el || el.nodeType !== 1) return;
        const tag = el.tagName;
        if (tag !== "VIDEO" && tag !== "AUDIO") return;
        try {
          if (nativeMuted && nativeMuted.set) {
            const current = nativeMuted.get ? nativeMuted.get.call(el) : undefined;
            if (current !== true) nativeMuted.set.call(el, true);
          }
        } catch (e) {}
        try {
          if (nativeVolume && nativeVolume.set) {
            const current = nativeVolume.get ? nativeVolume.get.call(el) : undefined;
            if (current !== 0) nativeVolume.set.call(el, 0);
          }
        } catch (e) {}
      }

      function walk(node) {
        if (!node || node.nodeType !== 1) return;
        silence(node);
        if (typeof node.querySelectorAll === "function") {
          node.querySelectorAll("video, audio").forEach(silence);
        }
      }

      if (mediaProto && typeof mediaProto.play === "function") {
        const nativePlay = mediaProto.play;
        mediaProto.play = function () {
          silence(this);
          return nativePlay.apply(this, arguments);
        };
      }

      if (nativeMuted && nativeMuted.get && nativeMuted.set) {
        Object.defineProperty(mediaProto, "muted", {
          configurable: true,
          enumerable: nativeMuted.enumerable,
          get: nativeMuted.get,
          set: function () {
            let current;
            try { current = nativeMuted.get.call(this); } catch (e) { current = undefined; }
            if (current !== true) nativeMuted.set.call(this, true);
          }
        });
      }

      if (nativeVolume && nativeVolume.get && nativeVolume.set) {
        Object.defineProperty(mediaProto, "volume", {
          configurable: true,
          enumerable: nativeVolume.enumerable,
          get: nativeVolume.get,
          set: function () {
            let current;
            try { current = nativeVolume.get.call(this); } catch (e) { current = undefined; }
            if (current !== 0) nativeVolume.set.call(this, 0);
          }
        });
      }

      function armObserver() {
        const root = document.documentElement;
        if (!root || root.__rainMuteObserved) return;
        try { Object.defineProperty(root, "__rainMuteObserved", { value: true }); } catch (e) {}
        walk(root);
        const observer = new MutationObserver((records) => {
          records.forEach((record) => {
            record.addedNodes.forEach(walk);
          });
        });
        observer.observe(root, { childList: true, subtree: true });
      }

      armObserver();
      document.addEventListener("DOMContentLoaded", armObserver, { once: true });

      const onMedia = (event) => silence(event.target);
      document.addEventListener("play", onMedia, true);
      document.addEventListener("playing", onMedia, true);
      document.addEventListener("volumechange", onMedia, true);
      document.addEventListener("loadedmetadata", onMedia, true);

      const nativeCreate = Document.prototype.createElement;
      Document.prototype.createElement = function () {
        const el = nativeCreate.apply(this, arguments);
        silence(el);
        return el;
      };

      if (typeof window.Audio === "function") {
        const NativeAudio = window.Audio;
        const WrappedAudio = function (src) {
          const el = new NativeAudio(src);
          silence(el);
          return el;
        };
        WrappedAudio.prototype = NativeAudio.prototype;
        window.Audio = WrappedAudio;
      }

      // WebAudio: keep contexts suspended. resume() does not start them.
      // This changes WebAudio behavior. It is not a fidelity or silence proof.
      function blockResume(proto) {
        if (!proto || typeof proto.resume !== "function" || proto.resume.__rainTestMuted) return;
        const replacement = function () {
          try { if (typeof this.suspend === "function") this.suspend(); } catch (e) {}
          return Promise.resolve();
        };
        replacement.__rainTestMuted = true;
        proto.resume = replacement;
      }

      function wrapContext(name) {
        const Original = window[name];
        if (typeof Original !== "function") return;
        blockResume(Original.prototype);
        const Wrapped = function () {
          const ctx = new Original(...arguments);
          try { if (typeof ctx.suspend === "function") ctx.suspend(); } catch (e) {}
          return ctx;
        };
        Wrapped.prototype = Original.prototype;
        window[name] = Wrapped;
      }

      wrapContext("AudioContext");
      wrapContext("webkitAudioContext");
    })();
    """#
    #endif
}
