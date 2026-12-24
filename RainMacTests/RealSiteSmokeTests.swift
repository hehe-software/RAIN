// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

/// Opt-in real-site smoke pass (interim step towards `mac-qa-gate`'s smoke scenario).
/// Real-site URLs come from the environment, never from the repository:
///   TEST_RUNNER_RAIN_QA_URLS        newline-separated URLs (the corpus lives in $RAIN_QA_HOME)
///   TEST_RUNNER_RAIN_QA_DARK_MODE   off, matchAppearance or always (default: the app's setting)
///   TEST_RUNNER_RAIN_QA_APPEARANCE  light or dark: the test window's appearance (default: the system's)
///   TEST_RUNNER_RAIN_QA_TOGGLE      1: load each page with Website Dark Mode off, measure, switch to
///                                   the chosen mode in the same document and measure again
/// Each URL loads in a private Rain window through the real runtime (Shields included), and
/// the pass writes evidence for the QA reviewers to the host's temporary folder: a 1280 × 800
/// snapshot per site and `results.json` (final URL, title, timing, load error, page text
/// length, image count, Shields counts, the dark mode state and a contrast probe). It judges
/// nothing itself; reviewers compare the evidence with a Chrome capture of the same corpus.
///
/// The contrast probe measures what the reader sees: every visible text run's computed colour
/// against the median of the rendered pixels behind it (so images, gradients and overlays
/// count), with the DOM's own idea of the background and, for the worst runs, the style rules
/// that set their colours (the engine's own rules included). Small graphics (icons and logos,
/// inline SVG or images up to 64 pt tall) are judged by their pixels alone: the pixel furthest
/// from the backdrop around them, against the 3:1 non-text bar. What still paints light is
/// counted in 32 pt cells and named by its source (`light` in each contrast record).
@MainActor
final class RealSiteSmokeTests: XCTestCase {
    private var workspace: BrowserWorkspace?

    override func tearDown() async throws {
        workspace?.closeAll(recordClosedTabs: false)
        workspace = nil
        try await super.tearDown()
    }

    func testRealSiteSmokePass() async throws {
        let env = ProcessInfo.processInfo.environment
        let urls = (env["RAIN_QA_URLS"] ?? "").split(whereSeparator: \.isNewline)
            .compactMap { URL(string: String($0).trimmingCharacters(in: .whitespaces)) }
        guard !urls.isEmpty else { throw XCTSkip("Opt in with TEST_RUNNER_RAIN_QA_URLS") }
        executionTimeAllowance = 60 * 60
        let settings = BrowserAppearanceSettings.shared
        let savedDarkMode = settings.websiteDarkMode
        defer { settings.websiteDarkMode = savedDarkMode }
        let target = env["RAIN_QA_DARK_MODE"].flatMap(BrowserAppearanceSettings.WebsiteDarkMode.init(rawValue:))
            ?? settings.websiteDarkMode
        let toggle = env["RAIN_QA_TOGGLE"] == "1"
        settings.websiteDarkMode = toggle ? .off : target

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("rain-qa-smoke", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        print("RAIN_QA_OUT", out.path)

        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(id: id, browsingContext: BrowsingContext(mode: .privateBrowsing))
        })
        self.workspace = workspace
        let controller = try workspace.newWindow()
        switch env["RAIN_QA_APPEARANCE"] {
        case "dark": controller.window?.appearance = NSAppearance(named: .darkAqua)
        case "light": controller.window?.appearance = NSAppearance(named: .aqua)
        default: break
        }
        controller.window?.setContentSize(NSSize(width: 1280 + 240, height: 800 + 16))
        // Above other windows: a covered window's pages are hidden, get no animation frames
        // and keep the dark mode engine's first-paint cover (each record notes visibility).
        controller.window?.level = .floating
        WindowOrdering.orderFront(controller.window)

        var results: [[String: Any]] = []
        for (index, url) in urls.enumerated() {
            let session = controller.session
            for _ in 0..<100 where session.runtime?.protectionReady != true { try await Task.sleep(for: .milliseconds(100)) }
            var record: [String: Any] = ["index": index, "url": url.absoluteString]
            let started = ContinuousClock.now
            session.runtime?.requestLoad(url)
            // Load, then settle: the page's own late work (consent banners, lazy images).
            let deadline = started + .seconds(25)
            try await Task.sleep(for: .milliseconds(300))
            while ContinuousClock.now < deadline, session.webView?.isLoading != false {
                try await Task.sleep(for: .milliseconds(100))
            }
            record["timedOut"] = session.webView?.isLoading == true
            try await Task.sleep(for: .seconds(2))
            let elapsed = started.duration(to: .now)
            record["ms"] = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            record["committedURL"] = session.committedURL?.absoluteString ?? NSNull()
            record["showingPage"] = session.showingPage
            record["failedLoad"] = session.failedLoad.map { String(describing: $0) } ?? NSNull()
            record["loadError"] = session.loadError.map { String(describing: $0) } ?? NSNull()
            record["protectionError"] = session.protectionError.map { String(describing: $0) } ?? NSNull()
            record["pageCrashed"] = session.pageCrashed
            if let webView = session.webView {
                let probe = """
                    JSON.stringify({ title: document.title, finalURL: location.href,
                      textLength: document.body ? document.body.innerText.length : 0,
                      images: document.images.length, height: document.documentElement.scrollHeight,
                      readyState: document.readyState, colorSchemeDark: matchMedia('(prefers-color-scheme: dark)').matches,
                      visibility: document.visibilityState })
                    """
                if let json = try? await webView.evaluateJavaScript(probe) as? String,
                   let page = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
                    record.merge(page) { _, new in new }
                }
                let base = String(format: "%02d", index)
                if toggle {
                    // One document, before and after: which side of each colour pair moved.
                    record["contrastOff"] = await ContrastProbe.measure(webView, remember: true, png: out.appendingPathComponent(base + "-off.png"))
                    settings.websiteDarkMode = target
                    try await Task.sleep(for: .seconds(4))
                    record["websiteDarkState"] = session.runtime?.websiteDarkMode?.state ?? "none"
                    record["contrast"] = await ContrastProbe.measure(webView, compare: true, png: out.appendingPathComponent(base + ".png"))
                    // A hidden page (its window covered) gets no animation frames, so the engine's
                    // first-paint cover never lifts: its numbers aren't evidence.
                    record["visibilityOn"] = try? await webView.evaluateJavaScript("document.visibilityState") as? String
                    settings.websiteDarkMode = .off
                } else {
                    record["websiteDarkState"] = session.runtime?.websiteDarkMode?.state ?? "none"
                    record["contrast"] = await ContrastProbe.measure(webView, png: out.appendingPathComponent(base + ".png"))
                    // The engine catches late style sheets at 1.2 s and 3.5 s and fetches
                    // cross-origin ones; a second look tells timing from colour rules.
                    try await Task.sleep(for: .seconds(6))
                    record["websiteDarkStateLate"] = session.runtime?.websiteDarkMode?.state ?? "none"
                    record["contrastLate"] = await ContrastProbe.measure(webView, png: out.appendingPathComponent(base + "-late.png"))
                    record["visibilityLate"] = try? await webView.evaluateJavaScript("document.visibilityState") as? String
                }
                record["snapshot"] = base + ".png"
                record["viewport"] = "\(Int(webView.bounds.width))x\(Int(webView.bounds.height))"
            }
            record["websiteDarkMode"] = target.rawValue
            record["toggle"] = toggle
            record["systemAppearance"] = controller.window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "dark" : "light"
            record["shieldsBlocked"] = session.blockedOnThisPage
            record["shieldsBlockedRequests"] = session.blockedRequestsOnThisPage
            results.append(record)
            let low = (record["contrast"] as? [String: Any])?["low"] ?? "-"
            print("RAIN_QA_SITE", index, url.absoluteString, record["title"] ?? "", record["failedLoad"] ?? "", "low:", low)
        }
        let data = try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: out.appendingPathComponent("results.json"))
    }
}

/// The contrast probe (see the type comment above). Diagnostic only: it runs in the page's
/// world and leaves `window.__rainQA` behind for the second measurement of a toggle pass.
@MainActor
private enum ContrastProbe {
    static let lowRatio = 3.0
    static let poorRatio = 4.5

    struct RGB { var r, g, b: Double }

    static func measure(_ webView: WKWebView, remember: Bool = false, compare: Bool = false, png: URL) async -> [String: Any] {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(origin: .zero, size: webView.bounds.size)
        guard let json = try? await webView.evaluateJavaScript(collectScript(remember: remember, compare: compare)) as? String,
              let page = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              var items = page["items"] as? [[String: Any]],
              let image = try? await webView.takeSnapshot(configuration: configuration),
              let pixels = Pixels(image) else { return ["error": "probe failed"] }
        if let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
           let data = bitmap.representation(using: .png, properties: [:]) {
            try? data.write(to: png)
        }
        let scale = Double(pixels.width) / max(1, Double(webView.bounds.width))
        for index in items.indices {
            guard let rect = items[index]["rect"] as? [Double], rect.count == 4,
                  let fg = (items[index]["fg"] as? [Double]).map({ RGB(r: $0[0], g: $0[1], b: $0[2]) }),
                  let sample = pixels.sample(x: rect[0] * scale, y: rect[1] * scale, width: rect[2] * scale, height: rect[3] * scale)
            else { continue }
            items[index]["pixelBg"] = [sample.median.r, sample.median.g, sample.median.b].map { $0.rounded() }
            items[index]["ratio"] = (ratio(fg, sample.median) * 100).rounded() / 100
            // The rendered text's own contrast: the pixel furthest from the background.
            items[index]["ratioPx"] = (ratio(sample.extreme, sample.median) * 100).rounded() / 100
        }
        // Icons and logos: the pixel furthest from the backdrop around them (3:1 is the
        // non-text contrast bar).
        var graphics = page["graphics"] as? [[String: Any]] ?? []
        for index in graphics.indices {
            guard let rect = graphics[index]["rect"] as? [Double], rect.count == 4,
                  let sample = pixels.sample(x: rect[0] * scale, y: rect[1] * scale, width: rect[2] * scale, height: rect[3] * scale)
            else { continue }
            graphics[index]["pixelBg"] = [sample.median.r, sample.median.g, sample.median.b].map { $0.rounded() }
            graphics[index]["extreme"] = [sample.extreme.r, sample.extreme.g, sample.extreme.b].map { $0.rounded() }
            graphics[index]["ratioPx"] = (ratio(sample.extreme, sample.median) * 100).rounded() / 100
        }
        let graphicsMeasured = graphics.filter { $0["ratioPx"] != nil }
        let graphicsLow = graphicsMeasured.filter { ($0["ratioPx"] as? Double ?? 99) < lowRatio }
            .sorted { ($0["ratioPx"] as? Double ?? 0) < ($1["ratioPx"] as? Double ?? 0) }
        let measured = items.filter { $0["ratio"] != nil }
        let low = measured.filter { ($0["ratio"] as? Double ?? 99) < lowRatio }
            .sorted { ($0["ratio"] as? Double ?? 0) < ($1["ratio"] as? Double ?? 0) }
        let poor = measured.filter { ($0["ratio"] as? Double ?? 99) < poorRatio }
        var detailed = Array(low.prefix(25))
        var unreadable = page["unreadable"] ?? []
        let ids = detailed.prefix(12).compactMap { $0["id"] as? Int }
        if !ids.isEmpty,
           let json = try? await webView.evaluateJavaScript(diagnoseScript(ids)) as? String,
           let rules = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
            for index in detailed.indices {
                if let id = detailed[index]["id"] as? Int, let info = rules[String(id)] { detailed[index]["rules"] = info }
            }
            if let sheets = rules["unreadable"] { unreadable = sheets }
        }
        let light = await lightAreas(webView, pixels: pixels, scale: scale)
        return ["light": light, "checked": measured.count, "low": low.count, "poor": poor.count, "items": detailed,
                "unreadable": unreadable, "engineSheets": page["engineSheets"] ?? 0, "covered": page["covered"] ?? 0,
                "dynamicLength": page["dynamicLength"] ?? 0,
                "graphicsChecked": graphicsMeasured.count, "graphicsLow": graphicsLow.count,
                "graphicsItems": Array(graphicsLow.prefix(20))]
    }

    /// What still paints light on the page: the viewport in 32 pt cells, the light ones (median
    /// relative luminance of at least 0.5) named by what the DOM says paints there (an image, an
    /// inline SVG, a CSS background image, a plain colour and so on), with the largest sources.
    static func lightAreas(_ webView: WKWebView, pixels: Pixels, scale: Double) async -> [String: Any] {
        let cell = 32.0
        var points: [[Double]] = []
        var cells = 0
        var y = 0.0
        while y + cell <= Double(webView.bounds.height) {
            var x = 0.0
            while x + cell <= Double(webView.bounds.width) {
                cells += 1
                if let sample = pixels.sample(x: x * scale, y: y * scale, width: cell * scale, height: cell * scale),
                   ratio(sample.median, RGB(r: 0, g: 0, b: 0)) >= 11 {
                    points.append([x + cell / 2, y + cell / 2])
                }
                x += cell
            }
            y += cell
        }
        guard let json = try? JSONSerialization.data(withJSONObject: points),
              let found = try? await webView.evaluateJavaScript(lightScript(String(decoding: json, as: UTF8.self))) as? String,
              var result = try? JSONSerialization.jsonObject(with: Data(found.utf8)) as? [String: Any] else {
            return ["cells": cells, "light": points.count, "error": "probe failed"]
        }
        result["cells"] = cells
        result["light"] = points.count
        return result
    }

    static func lightScript(_ points: String) -> String {
        """
        (() => {
          const points = \(points);
          const name = el => {
            let s = el.tagName.toLowerCase();
            if (el.id) s += '#' + el.id;
            const cls = typeof el.className === 'string' ? el.className : (el.className && el.className.baseVal) || '';
            cls.split(/\\s+/).filter(Boolean).slice(0, 2).forEach(c => s += '.' + c);
            return s;
          };
          const path = el => { const parts = []; for (let e = el, i = 0; e && e.nodeType === 1 && i < 3; e = e.parentElement, i++) parts.unshift(name(e)); return parts.join(' > '); };
          const alpha = s => { const m = s && s.match(/^rgba?\\(([^)]*)\\)$/); if (!m) return 1; const p = m[1].split(/[\\s,\\/]+/).filter(Boolean).map(parseFloat); return p.length > 3 ? p[3] : 1; };
          const paints = (e, pseudo) => {
            const cs = getComputedStyle(e, pseudo || null);
            if (pseudo && (cs.content === 'none' || cs.content === 'normal')) return null;
            const image = cs.backgroundImage || '';
            if (image.indexOf('url(') >= 0) return 'bgimage';
            if (image.indexOf('gradient(') >= 0) return 'gradient';
            if (cs.backgroundColor && alpha(cs.backgroundColor) >= 0.5 && cs.backgroundColor !== 'rgba(0, 0, 0, 0)') return 'color';
            return null;
          };
          const kinds = {}, sources = new Map();
          for (const [x, y] of points) {
            let kind = 'none', owner = null;
            for (const e of document.elementsFromPoint(x, y)) {
              const svg = e.namespaceURI === 'http://www.w3.org/2000/svg';
              const tag = e.tagName;
              if (svg) { kind = 'svg'; owner = e.ownerSVGElement || e; while (owner.ownerSVGElement) owner = owner.ownerSVGElement; break; }
              if (tag === 'IMG' || tag === 'PICTURE') { kind = 'img'; owner = e; break; }
              if (tag === 'VIDEO' || tag === 'CANVAS' || tag === 'IFRAME' || tag === 'OBJECT' || tag === 'EMBED') { kind = tag.toLowerCase(); owner = e; break; }
              const k = paints(e) || paints(e, '::before') || paints(e, '::after');
              if (k) { kind = k; owner = e; break; }
            }
            kinds[kind] = (kinds[kind] || 0) + 1;
            if (!owner) continue;
            const entry = sources.get(owner) || { kind, path: path(owner), cells: 0 };
            entry.cells++;
            if (kind === 'bgimage') entry.image = getComputedStyle(owner).backgroundImage.replace(/\\?[^)"']*/g, '').slice(0, 90);
            if (kind === 'img') { entry.src = (owner.currentSrc || '').split('?')[0].slice(-60); entry.inverted = owner.classList.contains('rain-dark-invert'); }
            if (kind === 'svg') { const r = owner.getBoundingClientRect(); entry.size = Math.round(r.width) + 'x' + Math.round(r.height); }
            sources.set(owner, entry);
          }
          const top = Array.from(sources.values()).sort((a, b) => b.cells - a.cells).slice(0, 8);
          return JSON.stringify({ kinds, top });
        })()
        """
    }

    static func ratio(_ a: RGB, _ b: RGB) -> Double {
        func linear(_ c: Double) -> Double { let c = c / 255; return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func luminance(_ c: RGB) -> Double { 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b) }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// The snapshot as sRGB bytes.
    struct Pixels {
        let width: Int, height: Int
        private let bytes: [UInt8]

        init?(_ image: NSImage) {
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let w = cg.width, h = cg.height
            var buffer = [UInt8](repeating: 0, count: w * h * 4)
            let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                              bytesPerRow: w * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard drawn else { return nil }
            width = w; height = h; bytes = buffer
        }

        /// The median colour inside a rect (top-left origin) and the pixel furthest from it.
        func sample(x: Double, y: Double, width w: Double, height h: Double) -> (median: RGB, extreme: RGB)? {
            let x0 = max(0, Int(x)), y0 = max(0, Int(y))
            let x1 = min(width, Int(x + w)), y1 = min(height, Int(y + h))
            guard x1 - x0 >= 2, y1 - y0 >= 2 else { return nil }
            let step = max(1, Int((Double((x1 - x0) * (y1 - y0)) / 1600).squareRoot()))
            var samples: [RGB] = []
            var py = y0
            while py < y1 {
                var px = x0
                while px < x1 {
                    let i = (py * width + px) * 4
                    samples.append(RGB(r: Double(bytes[i]), g: Double(bytes[i + 1]), b: Double(bytes[i + 2])))
                    px += step
                }
                py += step
            }
            guard !samples.isEmpty else { return nil }
            func luma(_ c: RGB) -> Double { 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }
            let sorted = samples.sorted { luma($0) < luma($1) }
            let median = sorted[sorted.count / 2]
            let far = sorted.max { abs(luma($0) - luma(median)) < abs(luma($1) - luma(median)) } ?? median
            return (median, far)
        }
    }

    static func collectScript(remember: Bool, compare: Bool) -> String {
        """
        (() => {
          const REMEMBER = \(remember), COMPARE = \(compare);
          const parse = s => {
            const m = s && s.match(/^rgba?\\(([^)]*)\\)$/);
            if (!m) return null;
            const p = m[1].split(/[\\s,\\/]+/).filter(Boolean).map(parseFloat);
            if (p.length < 3 || p.some(isNaN)) return null;
            return [p[0], p[1], p[2], p.length > 3 ? p[3] : 1];
          };
          const name = el => {
            if (!el || el.nodeType !== 1) return '';
            let s = el.tagName.toLowerCase();
            if (el.id) s += '#' + el.id;
            const cls = typeof el.className === 'string' ? el.className : (el.className && el.className.baseVal) || '';
            cls.split(/\\s+/).filter(Boolean).slice(0, 3).forEach(c => s += '.' + c);
            return s;
          };
          const path = el => {
            const parts = [];
            for (let e = el, i = 0; e && e.nodeType === 1 && i < 4; e = e.parentElement, i++) parts.unshift(name(e));
            return parts.join(' > ');
          };
          const MEDIA = new Set(['IMG', 'VIDEO', 'CANVAS', 'PICTURE', 'IFRAME', 'svg', 'OBJECT', 'EMBED']);
          // What the DOM says is behind the text: the first opaque layer, an image or a gradient.
          const behind = (el, x, y) => {
            const stack = document.elementsFromPoint(x, y);
            let list = stack.indexOf(el) >= 0 ? stack.slice(stack.indexOf(el)) : [];
            if (!list.length) for (let e = el; e; e = e.parentElement) list.push(e);
            for (const e of list) {
              if (e !== el && MEDIA.has(e.tagName) && !e.contains(el)) return { kind: 'media', el: e };
              const cs = getComputedStyle(e);
              if (cs.backgroundImage && cs.backgroundImage !== 'none')
                return { kind: cs.backgroundImage.includes('url(') ? 'image' : 'gradient', el: e,
                         color: parse(cs.backgroundColor), value: cs.backgroundImage.slice(0, 100) };
              const c = parse(cs.backgroundColor);
              if (c && c[3] >= 0.5) return { kind: 'color', el: e, color: c };
            }
            return { kind: 'canvas', el: document.documentElement };
          };
          // Large images or videos under the point, including ones that ignore the pointer.
          const media = Array.from(document.querySelectorAll('img, video, canvas')).filter(m => {
            const r = m.getBoundingClientRect(); return r.width * r.height > 20000 && r.bottom > 0 && r.top < innerHeight;
          });
          const mediaUnder = (el, x, y) => {
            const m = media.find(m => { const r = m.getBoundingClientRect(); return x >= r.left && x <= r.right && y >= r.top && y <= r.bottom && !m.contains(el); });
            return m ? path(m) : null;
          };
          // Pseudo-elements that paint (they never appear in elementsFromPoint).
          const pseudoPaint = el => {
            const found = [];
            for (let e = el, i = 0; e && e.nodeType === 1 && i < 6; e = e.parentElement, i++) for (const p of ['::before', '::after']) {
              const cs = getComputedStyle(e, p);
              if (cs.content === 'none' || cs.content === 'normal') continue;
              const c = parse(cs.backgroundColor);
              if ((cs.backgroundImage && cs.backgroundImage !== 'none') || (c && c[3] > 0.3))
                found.push(name(e) + p + ' ' + (cs.backgroundImage !== 'none' ? cs.backgroundImage.slice(0, 60) : cs.backgroundColor));
            }
            return found.length ? found : null;
          };
          const opacity = el => { let o = 1; for (let e = el; e && e.nodeType === 1; e = e.parentElement) o *= parseFloat(getComputedStyle(e).opacity) || 0; return o; };
          const memory = window.__rainQA || (window.__rainQA = new WeakMap());
          const elements = window.__rainQAItems = [];
          const items = [], seen = new Set();
          let covered = 0;
          const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT);
          const vw = innerWidth, vh = innerHeight;
          for (let node = walker.nextNode(), n = 0; node && n < 700; node = walker.nextNode()) {
            const text = node.nodeValue.trim();
            const el = node.parentElement;
            if (text.length < 2 || !el || seen.has(el) || /^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|TITLE)$/.test(el.tagName)) continue;
            const range = document.createRange(); range.selectNodeContents(node);
            const rect = Array.from(range.getClientRects()).find(r => r.width > 3 && r.height > 6 && r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw);
            if (!rect) continue;
            seen.add(el); n++;
            const cs = getComputedStyle(el);
            if (cs.visibility !== 'visible') continue;
            const box = el.getBoundingClientRect();
            if (box.width <= 2 || box.height <= 2 || (cs.clip && cs.clip !== 'auto') || (cs.clipPath && cs.clipPath !== 'none' && box.width < 4)) continue;
            let fg = parse(cs.webkitTextFillColor) || parse(cs.color);
            if (!fg || fg[3] < 0.1) continue; // clipped or transparent text (gradient text)
            const o = opacity(el);
            if (o < 0.15) continue;
            const x = Math.min(vw - 1, Math.max(0, rect.left + rect.width / 2)), y = Math.min(vh - 1, Math.max(0, rect.top + rect.height / 2));
            // Text under an unrelated element (a banner or scrim slid over it) isn't readable
            // at all, whatever its colours: count it apart.
            // Only an opaque coloured layer counts: a transparent link stretched over a card
            // doesn't, and neither does an image (text that ignores the pointer sits on its
            // image in paint order but behind it in hit testing).
            let hidden = false;
            for (const e of document.elementsFromPoint(x, y)) {
              if (e === el || e.contains(el) || el.contains(e)) break;
              if (e.tagName === 'IFRAME') { hidden = true; break; } // an embedded banner or dialog
              if (MEDIA.has(e.tagName)) break;
              const c = parse(getComputedStyle(e).backgroundColor);
              if (c && c[3] >= 0.5) { hidden = true; break; }
            }
            if (hidden) { covered++; continue; }
            const bg = behind(el, x, y);
            const item = { id: elements.length, text: text.slice(0, 50), path: path(el), fg: fg.slice(0, 3),
                           rect: [Math.max(0, rect.left), Math.max(0, rect.top), Math.min(rect.width, vw - Math.max(0, rect.left)), Math.min(rect.height, vh - Math.max(0, rect.top))],
                           size: parseFloat(cs.fontSize), weight: cs.fontWeight, opacity: Math.round(o * 100) / 100,
                           bgKind: bg.kind, bgPath: path(bg.el), domBg: bg.color ? bg.color.slice(0, 3) : null,
                           shadow: el.getRootNode() !== document };
            if (bg.value) item.bgImage = bg.value;
            const under = mediaUnder(el, x, y); if (under) item.mediaUnder = under;
            const pseudo = pseudoPaint(bg.el || el); if (pseudo) item.pseudo = pseudo;
            if (REMEMBER) memory.set(el, { fg: item.fg, domBg: item.domBg, bgKind: item.bgKind });
            if (COMPARE && memory.has(el)) item.off = memory.get(el);
            elements.push({ el, bg: bg.el });
            items.push(item);
          }
          // Small graphics (icons, logos): judged by their pixels against the backdrop around them.
          const graphics = [];
          for (const g of document.querySelectorAll('svg, img')) {
            if (graphics.length >= 200) break;
            if (g.tagName === 'svg' && g.parentElement && g.parentElement.closest('svg')) continue;
            const r = g.getBoundingClientRect();
            const small = g.tagName === 'svg' ? (r.width >= 6 && r.height >= 6 && r.width <= 64 && r.height <= 64)
                                              : (r.height >= 6 && r.height <= 64 && r.width <= 400 && r.width * r.height >= 100);
            if (!small || r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) continue;
            if (getComputedStyle(g).visibility !== 'visible' || opacity(g) < 0.15) continue;
            const x = Math.min(vw - 1, Math.max(0, r.left + r.width / 2)), y = Math.min(vh - 1, Math.max(0, r.top + r.height / 2));
            let hidden = false;
            for (const e of document.elementsFromPoint(x, y)) {
              if (e === g || g.contains(e) || e.contains(g)) break;
              if (e.tagName === 'IFRAME') { hidden = true; break; }
              const c = parse(getComputedStyle(e).backgroundColor);
              if (c && c[3] >= 0.5) { hidden = true; break; }
            }
            if (hidden) continue;
            graphics.push({ kind: g.tagName.toLowerCase(), path: path(g), rect: [r.left - 3, r.top - 3, r.width + 6, r.height + 6],
                            src: g.tagName === 'IMG' ? (g.currentSrc || '').split('?')[0].slice(-60) : undefined });
          }
          const engineSheets = document.querySelectorAll('style.rain-dark-style').length;
          const dynamic = document.querySelector('style.rain-dark-style[data-rain-dark=dynamic]');
          return JSON.stringify({ items, graphics, engineSheets, covered, dynamicLength: dynamic ? dynamic.textContent.length : 0 });
        })()
        """
    }

    /// The rules that set the worst runs' colours, in cascade source order (last listed wins
    /// among equals), engine rules marked, plus the style sheets the page can't read.
    static func diagnoseScript(_ ids: [Int]) -> String {
        """
        (() => {
          const ids = \(ids);
          const items = window.__rainQAItems || [];
          const unreadable = [];
          const sheets = [];
          const lists = Array.from(document.styleSheets).concat(Array.from(document.adoptedStyleSheets || []));
          for (const sheet of lists) {
            let rules; try { rules = sheet.cssRules; } catch (e) { if (sheet.href) unreadable.push(sheet.href.slice(0, 120)); continue; }
            const node = sheet.ownerNode;
            const source = node && node.classList && node.classList.contains('rain-dark-style') ? 'engine:' + (node.dataset.rainDark || '')
              : sheet.href ? sheet.href.split('?')[0].slice(-60) : node ? '<' + node.tagName.toLowerCase() + '>' : 'adopted';
            sheets.push({ rules, source });
          }
          const props = { fg: ['color', '-webkit-text-fill-color'], bg: ['background-color', 'background', 'background-image'] };
          const find = (el, role) => {
            const found = [];
            const visit = (rules, source) => {
              for (const rule of rules) {
                try {
                  if (rule.media && rule.cssRules && !rule.selectorText) { if (matchMedia(rule.media.mediaText).matches) visit(rule.cssRules, source); continue; }
                  if (rule.styleSheet) { try { visit(rule.styleSheet.cssRules, source); } catch (e) {} continue; }
                  if (rule.selectorText && rule.style) {
                    let hit = false; try { hit = el.matches(rule.selectorText); } catch (e) {}
                    if (hit) for (const p of props[role]) {
                      const v = rule.style.getPropertyValue(p);
                      if (v) found.push({ source, sel: rule.selectorText.slice(0, 90), prop: p, value: v.slice(0, 90), important: rule.style.getPropertyPriority(p) === 'important' });
                    }
                  }
                  if (rule.cssRules && !rule.media) visit(rule.cssRules, source);
                } catch (e) {}
              }
            };
            for (const s of sheets) visit(s.rules, s.source);
            const inline = el.getAttribute && el.getAttribute('style');
            return { rules: found.slice(-6), inline: inline ? inline.slice(0, 140) : null,
                     attrs: Array.from(el.attributes || []).filter(a => a.name.startsWith('data-rain-dark')).map(a => a.name + '=' + a.value.slice(0, 40)) };
          };
          const out = { unreadable };
          for (const id of ids) {
            const entry = items[id]; if (!entry) continue;
            out[id] = { fg: find(entry.el, 'fg'), bg: entry.bg && entry.bg !== entry.el ? find(entry.bg, 'bg') : find(entry.el, 'bg') };
          }
          return JSON.stringify(out);
        })()
        """
    }
}
