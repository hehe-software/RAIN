// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import AppKit
import OSLog
import WebKit
import XCTest
@testable import RainMac

/// The lead records all-process Time Profiler samples; these intervals delimit
/// WebContent work. This scenario deliberately makes no timing assertions.
@MainActor
final class WebsiteDarkModePerfTests: XCTestCase {
    func testDarkPagePerformance() async throws {
        executionTimeAllowance = 240
        guard ProcessInfo.processInfo.environment["RAIN_DARK_PERF"] == "1" else {
            throw XCTSkip("Opt in with TEST_RUNNER_RAIN_DARK_PERF=1")
        }
        let settings = BrowserAppearanceSettings.shared // Uses TestHostIsolation.defaults.
        let oldMode = settings.websiteDarkMode
        let oldTheme = settings.websiteDarkTheme
        let oldMotion = settings.motion
        let oldStore = SiteDarkMode.shared.store
        let oldShields = SiteShields.store
        let oldSuppression = EngineStore.shared.suppressEnginesForTesting
        SiteDarkMode.shared.install(MemorySiteDarkModeStore())
        SiteShields.install(MemorySiteShieldSettingsStore())
        EngineStore.shared.suppressEnginesForTesting = true
        settings.websiteDarkMode = .off
        settings.websiteDarkTheme = "dark"
        settings.motion = .full
        defer {
            settings.websiteDarkMode = oldMode
            settings.websiteDarkTheme = oldTheme
            settings.motion = oldMotion
            SiteDarkMode.shared.install(oldStore)
            SiteShields.install(oldShields)
            EngineStore.shared.suppressEnginesForTesting = oldSuppression
        }

        let server = try PlaylistFixtureServer(bindHost: "0.0.0.0")
        defer { server.stop() }
        Self.installFixture(on: server)
        let context = BrowsingContext(mode: .normal)
        let session = BrowserSession(browsingContext: context, rulesLoader: { _ in [] }, webViewFactory: { config in
            config.websiteDataStore = context.websiteDataStore
            return WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: config)
        }, pageTextDefaults: TestHostIsolation.defaults, readerDefaults: TestHostIsolation.defaults)
        defer { session.close() }
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = runtime.webView
        let window = NSWindow(contentRect: webView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Rain dark mode performance fixture"
        window.contentView = webView
        WindowOrdering.makeKeyAndOrderFront(window)
        defer { window.contentView = nil; window.close() }

        let signposter = OSSignposter(subsystem: "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").perf", category: "dark")
        func phase(_ name: StaticString, _ action: () async throws -> Void) async throws {
            let interval = signposter.beginInterval(name, id: signposter.makeSignpostID())
            NSLog("RAINPERF %@ begin", String(describing: name))
            defer {
                signposter.endInterval(name, interval)
                NSLog("RAINPERF %@ end", String(describing: name))
            }
            try await action()
        }
        func load(_ run: Int, dark: Bool) async throws {
            settings.websiteDarkMode = dark ? .always : .off
            let url = URL(string: "http://localhost:\(server.port)/heavy?r=\(run)")!
            session.enqueueLoad(url)
            let deadline = Date().addingTimeInterval(20)
            while session.committedURL != url || webView.isLoading
                    || (dark && runtime.websiteDarkMode?.state != "on") {
                guard Date() < deadline else {
                    throw NSError(domain: "WebsiteDarkModePerfTests", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Fixture did not settle: \(url)"])
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .seconds(3))
        }

        try await phase("warmup") { try await load(0, dark: false) }
        for repetition in 0..<3 {
            try await phase("load-off") { try await load(repetition * 2 + 1, dark: false) }
            try await phase("load-always") { try await load(repetition * 2 + 2, dark: true) }
            if repetition == 0 {
                let lightness = try await webView.evaluateJavaScript("""
                    (() => {
                        const rgb = getComputedStyle(document.body).backgroundColor.match(/[0-9.]+/g).slice(0, 3).map(Number);
                        return (Math.max(...rgb) + Math.min(...rgb)) / 510;
                    })()
                    """) as? Double
                XCTAssertLessThan(lightness ?? 1, 0.25, "Always must darken the fixture body")
            }
        }
        try await phase("idle-always") { try await Task.sleep(for: .seconds(60)) }
    }

    private static func installFixture(on server: PlaylistFixtureServer) {
        let other = "http://127.0.0.1:\(server.port)"
        var links = ""
        for sheet in 0..<25 {
            let path = "/sheet-\(sheet).css"
            var css = ""
            for rule in 0..<150 {
                css += """
                    .sheet\(sheet).rule\(rule) {
                        --x: rgb(\(220 + rule % 30), 238, 245);
                        color: rgb(\(20 + rule % 80), 40, 60);
                        background-color: var(--x);
                        border: 1px solid rgb(\(130 + rule % 70), 155, 180);
                        background-image: linear-gradient(120deg, #fff, var(--x));
                    }
                    .sheet\(sheet).rule\(rule).active { color: #483040; background-color: #fff2dc; }
                    """
            }
            let crossOrigin = sheet >= 20
            server.serveRoute(path: path, body: css, contentType: "text/css",
                              headers: crossOrigin ? ["Access-Control-Allow-Origin": "*"] : [:])
            links += "<link rel=\"stylesheet\" href=\"\(crossOrigin ? other : "")\(path)\">"
        }
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
        for image in 0..<40 { server.servePNG(path: "/image-\(image).png", data: png) }

        // 40 sections * (heading + 10 cards * 11 elements) ~= 4,500 elements (each card
        // heading carries a stroked chevron icon); images, a 1,000-bar chart, shadow hosts
        // and the 200 dynamic nodes bring this near 5,700.
        var sections = ""
        for section in 0..<40 {
            sections += "<section class=\"section section\(section % 8)\"><h2>Section \(section)</h2>"
            for card in 0..<10 {
                let index = section * 10 + card
                let image = index < 20 ? "background-image:url('/image-\(index).png');" : ""
                sections += """
                    <article class="card sheet\(index % 25) rule\(index % 150)" style="color:#243448;background-color:#f4f6fa;\(image)">
                    <h3>Card \(index) <svg width="12" height="8" viewBox="0 0 12 8"><path d="M1 1L6 6L11 1" stroke="#101214" fill="none"/></svg></h3><ul><li>First item</li><li>Second item</li></ul>
                    <table><tbody><tr><td>Value \(index)</td></tr></tbody></table></article>
                    """
            }
            sections += "</section>"
        }
        let images = (20..<40).map { "<img src=\"/image-\($0).png\" width=\"64\" height=\"64\" alt=\"Fixture \($0)\">" }.joined()
        // A chart whose 1,000 bars are drawn with fill attributes, 200 of them repainted
        // every 100 ms for 3 s: the engine's SVG attribute observer under churn.
        let bars = (0..<1000).map { "<rect x=\"\($0 % 200 * 4)\" y=\"\($0 / 200 * 40)\" width=\"3\" height=\"30\" fill=\"#333\"/>" }.joined()
        let chart = "<svg id=\"chart\" width=\"800\" height=\"200\">\(bars)</svg>"
        let shadows = (0..<30).map { "<rain-perf-card>Shadow card \($0)</rain-perf-card>" }.joined()
        server.setRoutes(["/heavy": """
            <!doctype html><html><head><meta charset="utf-8"><title>Heavy light fixture</title>
            <style>
            html,body { background:#fff; color:#202830; }
            body { margin:16px; } section { padding:8px; }
            .card { display:inline-block; width:220px; padding:6px; }
            table { border-collapse:collapse; } td { border:1px solid #ccd; }
            .active li { background:#fff0dc; color:#402010; }
            </style>\(links)</head><body>\(sections)\(images)\(chart)\(shadows)<div id="dynamic"></div>
            <script>
            customElements.define('rain-perf-card', class extends HTMLElement {
                connectedCallback() {
                    this.attachShadow({mode:'open'}).innerHTML =
                        '<style>:host {display:block;background:#fafafa;color:#243448} p {border:1px solid #ccc;background:linear-gradient(#fff,#eee)}</style><p><slot></slot></p>';
                }
            });
            let batch = 0;
            const nodes = setInterval(() => {
                const fragment = document.createDocumentFragment();
                for (let i = 0; i < 20; i++) {
                    const node = document.createElement('div');
                    node.className = 'card sheet' + (i % 25) + ' rule' + ((batch * 20 + i) % 150);
                    node.textContent = 'Dynamic ' + batch + ':' + i;
                    fragment.appendChild(node);
                }
                document.getElementById('dynamic').appendChild(fragment);
                document.querySelectorAll('article').forEach((card, i) => {
                    if (i % 10 === batch % 10) card.classList.toggle('active');
                });
                if (++batch === 10) clearInterval(nodes);
            }, 300);
            let frames = 0;
            const rects = document.querySelectorAll('#chart rect');
            const repaint = setInterval(() => {
                for (let i = frames % 5; i < rects.length; i += 5) rects[i].setAttribute('fill', frames % 2 ? '#555' : '#333');
                if (++frames === 30) clearInterval(repaint);
            }, 100);
            let styles = 0;
            const sheets = setInterval(() => {
                const style = document.createElement('style');
                style.textContent = '.section' + styles + ' li {color:#314159;background:#f4f7fa;border-color:#bacada}';
                document.head.appendChild(style);
                if (++styles === 3) clearInterval(sheets);
            }, 1000);
            </script></body></html>
            """], cacheable: false)
    }
}
