// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

/// Reads the candidate's element again in `rain.media` immediately before insert.
/// A missing element, a changed `src`, or a live duration is not addable.
@MainActor
enum PlaylistLiveness {
    struct Verdict: Sendable {
        var verified: Bool
        var live: Bool

        static let rejected = Verdict(verified: false, live: false)
    }

    static func inspect(webView: WKWebView, media: DetectedMedia, frame: WKFrameInfo?) async -> Verdict {
        let source = script(for: media)
        // A script that returns immediately completes inside `evaluateJavaScript`,
        // before `withCheckedContinuation` has suspended. Resume on a later turn.
        let target: WKFrameInfo? = frame?.isMainFrame == false ? frame : nil
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                webView.evaluateJavaScript(source, in: target, in: BrowserScripts.mediaWorld) { result in
                    DispatchQueue.main.async {
                        continuation.resume(returning: verdict(from: try? result.get()))
                    }
                }
            }
        }
    }

    private static func verdict(from value: Any?) -> Verdict {
        let fields: [String: Any]?
        if let dictionary = value as? [String: Any] {
            fields = dictionary
        } else if let dictionary = value as? NSDictionary {
            var copied: [String: Any] = [:]
            for (key, entry) in dictionary {
                guard let key = key as? String else { continue }
                copied[key] = entry
            }
            fields = copied
        } else {
            fields = nil
        }
        guard let fields else { return .rejected }
        return Verdict(verified: isTrue(fields["verified"]), live: isTrue(fields["live"]))
    }

    private static func isTrue(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return false
    }

    private static let scriptTemplate: String = """
        (function () {
          var expected = $EXPECTED;
          var pageOnly = $PAGEONLY;
          var floor = 365 * 24 * 60 * 60;
          var nativeHTMLMediaElement = HTMLMediaElement;
          function isNativeMedia(el) {
            try { return !!nativeHTMLMediaElement && el instanceof nativeHTMLMediaElement; }
            catch (e) { return false; }
          }
          function resolve(value) {
            if (!value || typeof value !== "string") return null;
            try { return new URL(value, document.baseURI).href; } catch (e) { return null; }
          }
          function usable(url) {
            if (!url || url === location.href) return false;
            var lower = String(url).toLowerCase();
            if (lower.indexOf("blob:") === 0 || lower.indexOf("mediasource:") === 0) return false;
            if (lower.indexOf("data:") === 0 || lower.indexOf("javascript:") === 0) return false;
            return /^https?:/i.test(url);
          }
          function urls(el) {
            var found = [];
            var raw = "";
            try { raw = el.currentSrc || el.src || ""; } catch (e0) { raw = ""; }
            var href = resolve(raw);
            if (href && usable(href)) found.push(href);
            var child = null;
            try { child = el.firstChild; } catch (e1) { child = null; }
            var guard = 0;
            while (child && guard < 32) {
              guard += 1;
              var tag = "";
              try { tag = child.nodeName || ""; } catch (e2) { tag = ""; }
              if (tag === "SOURCE") {
                var fromSource = "";
                try { fromSource = child.getAttribute("src") || ""; } catch (e3) { fromSource = ""; }
                var sourceURL = resolve(fromSource);
                if (sourceURL && usable(sourceURL)) found.push(sourceURL);
              }
              try { child = child.nextSibling; } catch (e4) { break; }
            }
            return found;
          }
          function live(el) {
            var value = 0;
            try { value = el.duration; } catch (e) { return false; }
            return value === Infinity || (typeof value === "number" && value > floor);
          }
          function walk(root, out, depth) {
            if (!root || depth > 8 || !root.querySelectorAll || out.length >= 32) return;
            var nodes = [];
            try { nodes = root.querySelectorAll("video, audio"); } catch (e) { nodes = []; }
            for (var i = 0; i < nodes.length && out.length < 32; i++) {
              if (isNativeMedia(nodes[i])) out.push(nodes[i]);
            }
            var all = [];
            try { all = root.querySelectorAll("*"); } catch (e2) { return; }
            for (var j = 0; j < all.length; j++) {
              var host = all[j];
              var tag = "";
              try { tag = host.nodeName || ""; } catch (e3) { tag = ""; }
              if (tag === "VIDEO" || tag === "AUDIO" || isNativeMedia(host)) continue;
              var shadow = null;
              try { shadow = host.shadowRoot; } catch (e4) { shadow = null; }
              if (shadow) walk(shadow, out, depth + 1);
            }
          }
          var elements = [];
          walk(document, elements, 0);
          if (!pageOnly) {
            for (var n = 0; n < elements.length; n++) {
              var list = urls(elements[n]);
              for (var k = 0; k < list.length; k++) {
                if (list[k] === expected) return { verified: true, live: live(elements[n]) };
              }
            }
            return { verified: false, live: false };
          }
          var saw = false;
          var anyLive = false;
          for (var p = 0; p < elements.length; p++) {
            if (urls(elements[p]).length !== 0) continue;
            saw = true;
            if (live(elements[p])) anyLive = true;
          }
          if (!saw) return { verified: false, live: false };
          return { verified: true, live: anyLive };
        })()
        """

    private static func script(for media: DetectedMedia) -> String {
        // The template is a static. Building this string with interpolation
        // inside the async inspect call corrupts that task's allocator.
        scriptTemplate
            .replacingOccurrences(of: "$EXPECTED", with: jsonLiteral(media.src?.absoluteString ?? ""))
            .replacingOccurrences(of: "$PAGEONLY", with: media.src == nil ? "true" : "false")
    }

    private static func jsonLiteral(_ text: String) -> String {
        // JSONSerialization rejects a top-level string. JSONEncoder emits a quoted literal.
        guard let data = try? JSONEncoder().encode(text),
              let encoded = String(data: data, encoding: .utf8)
        else { return "\"\"" }
        return encoded
    }
}
