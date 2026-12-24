// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import JavaScriptCore
import WebKit
import XCTest
@testable import RainMac

/// The bundled library must resolve the `+js(...)` names the lists use.
/// A missing alias drops the rule silently. The negative control strips that alias.
final class ScriptletCoverageTests: XCTestCase {
    private static let rules = """
    example.com##+js(trusted-rpfr, '"adPlacements"', '"fetch_no_ads"', player?)
    example.com##+js(trusted-replace-xhr-response, '"adSlots"', '"xhr_no_ads"', /player/)
    example.com##+js(set, pageConfig.adPlacements, undefined)
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, [?.attestationRequest][?.context.client.userAgent*="channel"].context.client[?.clientName=="WEB"]+={"clientScreen":"CHANNEL"})
    example.com##+js(json-edit-fetch-response, ..itemSectionRenderer.contents.*[?.adSlotRenderer], propsToMatch, /get_watch)
    """

    func testBundledResourcesResolveScriptlets() throws {
        let page = try XCTUnwrap(URL(string: "https://example.com/watch"))
        let engine = try XCTUnwrap(AdblockEngine(lists: [AdblockEngine.List(entry: try Self.trustedEntry(), text: Self.rules)]))
        let resources = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertTrue(engine.useResources(json: resources))
        let script = try XCTUnwrap(engine.cosmeticResources(for: page)).injectedScript
        XCTAssertTrue(script.contains("fetch_no_ads"), "trusted-rpfr rule was dropped (alias missing from resources.json)")
        XCTAssertTrue(script.contains("xhr_no_ads"), "trusted-replace-xhr-response was dropped")
        XCTAssertTrue(script.contains("pageConfig.adPlacements"), "set-constant rule was dropped")
        XCTAssertTrue(script.contains("clientScreen"), "trusted-edit-inbound-object rule was dropped")
        XCTAssertTrue(script.contains("adSlotRenderer"), "json-edit-fetch-response rule was dropped")

        let stripped = try Self.removingAliases(from: resources, of: "trusted-replace-fetch-response.js")
        let bare = try XCTUnwrap(AdblockEngine(lists: [AdblockEngine.List(entry: try Self.trustedEntry(), text: Self.rules)]))
        XCTAssertTrue(bare.useResources(json: stripped))
        let bareScript = try XCTUnwrap(bare.cosmeticResources(for: page)).injectedScript
        XCTAssertFalse(bareScript.contains("fetch_no_ads"), "negative control failed: rule injected without its alias")
        XCTAssertTrue(bareScript.contains("xhr_no_ads"))
    }

    /// Regression: an untrusted list could run trusted scriptlets.
    func testAnUntrustedListCouldRunTrustedScriptlets() throws {
        let trusted = try Self.trustedEntry()
        let customURL = try XCTUnwrap(URL(string: "https://example.net/custom.txt"))
        let custom = FilterListEntry(
            id: FilterListPreferences.customID(for: customURL), title: "Custom",
            url: customURL, defaultEnabled: true, level: .standard, updateHours: 24
        )
        let engine = try XCTUnwrap(AdblockEngine(lists: [
            .init(entry: trusted, text: """
            example.com##+js(trusted-set-cookie, rain_t, 1)
            example.com##+js(trusted-set-local-storage-item, rain_trusted_ls, x)
            example.com##+js(trusted-set-constant, rain_json_object, json:{"value":42})
            example.com##+js(trusted-set-constant, rain_json_envelope, {"value":42})
            """),
            .init(entry: custom, text: """
            example.org##+js(trusted-set-cookie, rain_t, 1)
            example.org##+js(set-constant, rain_untrusted_constant, true)
            example.org##+js(rmnt, script, rain_remove_text)
            example.org##+js(set-local-storage-item, rain_ls, true)
            example.org##+js(set-local-storage-item, rain_ls2, <script>x</script>)
            example.org##+js(set-constant, rain_c, {"a":1})
            example.org##+js(trusted-set-local-storage-item, rain_tls, x)
            example.org##+js(rpnt, script, rain_replace_text, x)
            example.org##+js(set-local-storage-item, x';window.rain_pwned=1;//, true)
            example.org##+js(set-local-storage-item, x\\\";window.rain_pwned2=1;//, true)
            example.org##+js(set-constant, x';window.rain_pwned3=1;//, true)
            example.org##+js(set-attr, x';window.rain_pwned4=1;//, title, true)
            example.org##+js(set-local-storage-item, x\u{2028}';window.rain_pwned5=1;//, true)
            example.org##+js(set-local-storage-item, x\u{2029}';window.rain_pwned6=1;//, true)
            example.org##+js(set-local-storage-item, x";window.rain_pwned7=1;//, true)
            example.org##+js(set-attr, iframe, srcdoc, [data-html])
            example.org##+js(set-attr, iframe, href, [data-html])
            example.org##+js(set-attr, iframe, title, [data-label])
            example.org##+js(set-attr, iframe, src, false)
            example.org##+js(prevent-innerHTML, template, , <img src=x onerror=rain_html_pwned=1>)
            example.org##+js(href-sanitizer, a.bad, [data-url])
            example.org##+js(href-sanitizer, a.good, [data-url])
            example.org##+js(href-sanitizer, link[rel=stylesheet], [data-url])
            example.org##+js(href-sanitizer, a.query, ?next)
            example.org##+js(href-sanitizer, a.query-good, ?next)
            example.org##+js(set-attr, svg.use, p:href, [data-url])
            example.org##+js(set-attr, svg.use, title, [data-label])
            example.org##+js(set-attr, svg.inert, title, [data-label])
            example.org##+js(set-attr, svg.source, title, [data-label])
            example.org##+js(set-attr, svg.animate, attributeName, false)
            example.org##+js(set-attr, svg.animate, values, 1)
            example.org##+js(spoof-css, template, background-image, url(https://example.net/payload))
            example.org##+js(spoof-css, template, width, 12px)
            """),
        ]))
        let resources = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertTrue(engine.useResources(json: resources), "adblock 0.13.3 must deserialize resource permissions")
        func script(_ host: String, in engine: AdblockEngine) throws -> String {
            let url = try XCTUnwrap(URL(string: "https://\(host)/"))
            return try XCTUnwrap(engine.cosmeticResources(for: url)).injectedScript
        }
        func assertPermissions(in engine: AdblockEngine) throws {
            let trustedScript = try script("example.com", in: engine)
            XCTAssertTrue(trustedScript.contains("rain_t"))
            XCTAssertTrue(trustedScript.contains("rain_trusted_ls"))
            let untrusted = try script("example.org", in: engine)
            XCTAssertFalse(untrusted.contains("rain_t"), "an untrusted list could run trusted scriptlets")
            XCTAssertFalse(untrusted.contains("rain_tls"))
            XCTAssertFalse(untrusted.contains("rain_replace_text"), "rpnt requires trust under every name")
            XCTAssertTrue(untrusted.contains("rain_untrusted_constant"))
            XCTAssertTrue(untrusted.contains("rain_remove_text"), "ordinary rmnt must remain available")
            XCTAssertTrue(untrusted.contains("rain_ls"), "ordinary storage scriptlets must remain available")

            XCTAssertTrue(untrusted.contains("rain_ls2"), "unsafe storage fixture must reach its value guard")
            XCTAssertTrue(untrusted.contains("rain_c"), "unsafe constant fixture must reach its value guard")
            let breakoutMarkers = ["rain_pwned", "rain_pwned2", "rain_pwned3", "rain_pwned4", "rain_pwned5", "rain_pwned6", "rain_pwned7"]
            for marker in breakoutMarkers {
                XCTAssertTrue(untrusted.contains(marker + "=1;"), "breakout fixture was dropped: \(marker)")
            }
            // Execute the engine output: injection alone cannot prove the value gate.
            let context = try XCTUnwrap(JSContext())
            var errors: [String] = []
            context.exceptionHandler = { _, error in errors.append(error?.toString() ?? "unknown") }
            context.evaluateScript("""
            var window = this;
            function Element() {}
            Object.defineProperty(Element.prototype, 'innerHTML', {
              configurable: true,
              get: function() { return this.html || ''; },
              set: function(value) { this.html = String(value); }
            });
            Element.prototype.matches = function(selector) { return selector === 'template'; };
            Element.prototype.getBoundingClientRect = function() { return { x: 0, y: 0, width: 1, height: 1 }; };
            var template = new Element();
            template.html = 'original';
            window.getComputedStyle = function() {
              return { getPropertyValue: function(name) { return name === 'width' ? '1px' : 'none'; } };
            };
            // Model URL's parsed fields and query access; positive controls below
            // ensure href-sanitizer actually runs in JSContext, which has no URL.
            function URL(value, base) {
              var match = /^([a-z][a-z0-9+.-]*):/i.exec(value);
              if (!match) throw new TypeError('absolute URL required');
              this.protocol = match[1].toLowerCase() + ':';
              this.href = value;
              this.searchParams = { get: function(name) {
                var query = value.split('?')[1] || '';
                var parts = query.split('&');
                for (var i = 0; i < parts.length; i++) {
                  var pair = parts[i].split('=');
                  if (pair[0] === name) return decodeURIComponent(pair.slice(1).join('='));
                }
                return null;
              } };
            }
            var location = { href: 'https://example.org/' };
            function MutationObserver(callback) { this.observe = function() {}; }
            var element = {
              attrs: { 'data-html': '<script>window.rain_attr_pwned=1;</script>', 'data-label': 'label' },
              getAttribute: function(name) { return name in this.attrs ? this.attrs[name] : null; },
              setAttribute: function(name, value) { this.attrs[name] = String(value); },
              getAttributeNode: function(name) {
                return name in this.attrs ? { namespaceURI: null } : null;
              }
            };
            function node(attrs) {
              return Object.assign(Object.create(element), { attrs: attrs });
            }
            var badLink = node({ 'data-url': 'javascript:rain_href_pwned=1', href: 'https://example.org/original' });
            var goodLink = node({ 'data-url': 'https://example.net/clean' });
            var queryLink = node({ href: 'https://example.org/?next=javascript%3Arain_query_pwned%3D1' });
            queryLink.href = queryLink.attrs.href;
            var goodQueryLink = node({ href: 'https://example.org/?next=https%3A%2F%2Fexample.net%2Fquery' });
            goodQueryLink.href = goodQueryLink.attrs.href;
            [badLink, goodLink, queryLink, goodQueryLink].forEach(function(link) {
              link.namespaceURI = 'http://www.w3.org/1999/xhtml';
              link.localName = 'a';
            });
            var stylesheetLink = node({ rel: 'stylesheet', 'data-url': 'https://example.net/x.css' });
            stylesheetLink.namespaceURI = 'http://www.w3.org/1999/xhtml';
            stylesheetLink.localName = 'link';
            var svgUse = node({ 'p:href': '#original', 'data-url': 'https://example.net/untrusted', 'data-label': 'bad copy' });
            svgUse.getAttributeNode = function(name) {
              return name in this.attrs ? { localName: name === 'p:href' ? 'href' : name, namespaceURI: name === 'p:href' ? 'urn:rain:test' : null } : null;
            };
            svgUse.namespaceURI = 'http://www.w3.org/2000/svg';
            svgUse.localName = 'use';
            var svgInert = node({ title: 'original', 'data-label': 'namespaced target' });
            svgInert.getAttributeNode = function(name) {
              return { namespaceURI: name === 'title' ? 'urn:rain:test' : null };
            };
            var svgSource = node({ 'data-label': 'namespaced source' });
            svgSource.getAttributeNode = function(name) {
              return name === 'data-label' ? { namespaceURI: 'urn:rain:test' } : null;
            };
            var svgAnimate = node({});
            svgAnimate.namespaceURI = 'http://www.w3.org/2000/svg';
            svgAnimate.localName = 'animate';
            var fixtures = {
              iframe: element, 'a.bad': badLink, 'a.good': goodLink, 'a.query': queryLink,
              'a.query-good': goodQueryLink, 'svg.use': svgUse, 'svg.inert': svgInert,
              'link[rel=stylesheet]': stylesheetLink,
              'svg.source': svgSource, 'svg.animate': svgAnimate
            };
            var document = {
              readyState: 'complete',
              querySelectorAll: function(selector) { return fixtures[selector] ? [fixtures[selector]] : []; }
            };
            var localStorage = {
              values: Object.create(null),
              setItem: function(key, value) { this.values[key] = String(value); },
              removeItem: function(key) { delete this.values[key]; },
              getItem: function(key) { return key in this.values ? this.values[key] : null; }
            };
            """)
            context.evaluateScript(untrusted)
            XCTAssertTrue(errors.isEmpty, errors.joined(separator: "\n"))
            XCTAssertEqual(context.evaluateScript("localStorage.getItem('rain_ls')")?.toString(), "true")
            XCTAssertEqual(context.evaluateScript("localStorage.getItem('rain_ls2') === null")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("Object.prototype.hasOwnProperty.call(window, 'rain_c')")?.toBool(), false)
            XCTAssertEqual(context.evaluateScript("rain_untrusted_constant === true")?.toBool(), true)
            for marker in breakoutMarkers {
                XCTAssertEqual(context.evaluateScript("typeof window.\(marker) === 'undefined'")?.toBool(), true)
            }
            // A live element model proves dangerous copies were refused while
            // inert copies and safe literals on URL targets remain available.
            XCTAssertEqual(context.evaluateScript("element.getAttribute('srcdoc') === null && element.getAttribute('href') === null")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("element.getAttribute('title')")?.toString(), "label")
            XCTAssertEqual(context.evaluateScript("element.getAttribute('src')")?.toString(), "false")
            XCTAssertEqual(context.evaluateScript("template.innerHTML === ''")?.toBool(), true,
                           "ordinary prevent-innerHTML must never return list-supplied HTML")
            XCTAssertEqual(context.evaluateScript("badLink.attrs.href === 'https://example.org/original'")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("goodLink.attrs.href === 'https://example.net/clean'")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("stylesheetLink.getAttribute('href') === null && goodLink.attrs.href === 'https://example.net/clean'")?.toBool(), true,
                           "href-sanitizer must leave stylesheet links dormant while sanitizing HTML anchors")
            XCTAssertEqual(context.evaluateScript("queryLink.attrs.href === queryLink.href")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("goodQueryLink.attrs.href === 'https://example.net/query'")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("svgUse.getAttribute('p:href') === '#original' && svgUse.getAttribute('title') === null")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("svgInert.getAttribute('title') === 'original' && svgSource.getAttribute('title') === null")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("svgAnimate.getAttribute('attributeName') === null && svgAnimate.getAttribute('values') === null")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("getComputedStyle(template).getPropertyValue('background-image') === 'none'")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("getComputedStyle(template).getPropertyValue('width') === '12px'")?.toBool(), true)
            context.evaluateScript(trustedScript)
            XCTAssertTrue(errors.isEmpty, errors.joined(separator: "\n"))
            XCTAssertEqual(context.evaluateScript("rain_json_object.value === 42 && typeof rain_json_object === 'object'")?.toBool(), true)
            XCTAssertEqual(context.evaluateScript("rain_json_envelope === 42")?.toBool(), true)
        }
        try assertPermissions(in: engine)

        // Regression: a remote legacy/iOS library must not undo the bundled
        // argument and permission boundaries, even inside a v2 wrapper.
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(resources.utf8)) as? [String: Any])
        let entries = try XCTUnwrap(payload["resources"] as? [[String: Any]])
        var rejected: [Any] = [entries, ["format": 1, "resources": entries], ["resources": entries]]
        var legacy = entries
        for index in legacy.indices { legacy[index].removeValue(forKey: "permission") }
        rejected.append(legacy)
        rejected.append(["format": 2, "resources": legacy])
        let ordinaryIndex = try XCTUnwrap(entries.firstIndex { $0["name"] as? String == "set-local-storage-item.js" })
        var aliased = entries
        aliased[ordinaryIndex]["aliases"] = ["trusted-set-local-storage-item.js"]
        rejected.append(["format": 2, "resources": aliased])
        for body in [
            "localStorage.setItem('{{1}}', '{{2}}');",
            "localStorage.setItem(\"prefix{{1}}\", \"{{2}}\");",
            "localStorage.setItem({{1}}, \"{{2}}\");",
            "// \"{{1}}\"\nlocalStorage.clear();",
            "var pattern = /\"{{1}}\"/;",
            "var value = \"{{1}}\"; var template = `literal`;",
        ] {
            var unsafe = entries
            unsafe[ordinaryIndex]["content"] = Data(body.utf8).base64EncodedString()
            rejected.append(["format": 2, "resources": unsafe])
        }
        for invalid in rejected {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: invalid), as: UTF8.self)
            XCTAssertFalse(engine.useResources(json: json), "legacy or unsafe resources must be rejected as a whole")
            try assertPermissions(in: engine)
        }
        XCTAssertTrue(engine.useResources(json: resources), "valid Mac v2 library must be accepted")
        try assertPermissions(in: engine)

        // Persisted engines retain the boundary, and pre-permission caches are rejected.
        let bytes = try XCTUnwrap(engine.serialized())
        let restored = try XCTUnwrap(AdblockEngine(serialized: bytes))
        XCTAssertTrue(restored.useResources(json: resources))
        try assertPermissions(in: restored)
        let oldBytes = Data(bytes.dropFirst((AdblockEngine.cacheVersion + "\n").utf8.count))
        XCTAssertNil(AdblockEngine(serialized: oldBytes))
    }

    private static func trustedEntry() throws -> FilterListEntry {
        try XCTUnwrap(FilterListCatalogLoader.bundled().lists.first { $0.id == "ubo-filters" })
    }

    /// Reads cached lists with bundled source fallbacks; never fetches or writes lists.
    func testCachedListsResolveEveryScriptletNameAndAlias() throws {
        let cache: URL
        if let path = ProcessInfo.processInfo.environment["RAIN_FILTER_LIST_CACHE"] {
            cache = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            let support = try XCTUnwrap(FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first)
            cache = support.appendingPathComponent("Rain/Browser/lists", isDirectory: true)
        }
        let catalog = FilterListCatalogLoader.bundled()
        let files = catalog.lists.filter(\.defaultEnabled).compactMap { entry -> URL? in
            let cached = cache.appendingPathComponent("\(entry.id).txt")
            if FileManager.default.fileExists(atPath: cached.path) { return cached }
            return BrowserFilterStorage.bundleResource(
                entry.id, extension: "txt",
                subdirectories: ["Browser/Resources/filter-sources", "Resources/filter-sources", "filter-sources"]
            )
        }
        XCTAssertFalse(files.isEmpty, "No cached or bundled default-enabled filter sources found")
        let json = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let resources = try XCTUnwrap(payload["resources"] as? [[String: Any]])
        var names = Set<String>()
        for resource in resources {
            if let name = resource["name"] as? String { names.insert(Self.normalized(name)) }
            for alias in resource["aliases"] as? [String] ?? [] { names.insert(Self.normalized(alias)) }
        }
        var referenced = Set<String>()
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let used = try Self.scriptletNames(in: text)
            referenced.formUnion(used)
            XCTAssertTrue(used.subtracting(names).isEmpty,
                          "\(file.lastPathComponent): unresolved scriptlets \(used.subtracting(names).sorted())")
        }
        XCTAssertFalse(referenced.isEmpty, "Cached or bundled filter sources must exercise +js(...) rules")
        // Exercise the same parser and resolver with an intentionally absent name.
        let missing = "rain-coverage-negative-control"
        let control = try Self.scriptletNames(in: "example.com##+js(\(missing), value)")
        XCTAssertEqual(control.subtracting(names), [missing])
    }

    private static func normalized(_ name: String) -> String {
        name.hasSuffix(".js") ? String(name.dropLast(3)) : name
    }

    private static func scriptletNames(in text: String) throws -> Set<String> {
        let regex = try NSRegularExpression(pattern: #"\+js\(\s*([^,\s)]+)"#)
        var result = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("!"), !line.hasPrefix("[") else { continue }
            for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                if let range = Range(match.range(at: 1), in: line) {
                    result.insert(normalized(String(line[range])))
                }
            }
        }
        return result
    }

    private static func removingAliases(from json: String, of name: String) throws -> String {
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        var entries = try XCTUnwrap(payload["resources"] as? [[String: Any]])
        for index in entries.indices where entries[index]["name"] as? String == name {
            entries[index]["aliases"] = [String]()
        }
        payload["resources"] = entries
        return String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
    }

    /// Task 3b.8 (2026-11-12): the video site's newer player takes a pristine `fetch` from
    /// a fresh about:blank iframe, stepping around the response scriptlets, and the quick-fix
    /// rule that stops it ran a stub that ignored its arguments. Ads came back.
    @MainActor
    func testPreventDomBypassHandsNewFramesThePagesFetch() async throws {
        let rules = """
        example.com##+js(trusted-prevent-dom-bypass, Node.prototype.appendChild, fetch)
        example.com##+js(trusted-prevent-dom-bypass, Node.prototype.appendChild, Request)
        """
        let entry = try XCTUnwrap(FilterListCatalogLoader.bundled().lists.first { $0.id == "ubo-quick-fixes" })
        let engine = try XCTUnwrap(AdblockEngine(lists: [.init(entry: entry, text: rules)]))
        XCTAssertTrue(engine.useResources(json: try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())))
        let injected = try XCTUnwrap(engine.cosmeticResources(for: URL(string: "https://example.com/watch")!)).injectedScript
        XCTAssertFalse(injected.isEmpty)

        func page(running script: String?) async throws -> String? {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300),
                                    configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = .nonPersistent(); return c }())
            let loaded = expectation(description: "page")
            let delegate = LoadWaiter { loaded.fulfill() }
            webView.navigationDelegate = delegate
            webView.loadHTMLString("<!doctype html><body></body>", baseURL: URL(string: "https://example.com/watch"))
            await fulfillment(of: [loaded], timeout: 10)
            // Another scriptlet has already wrapped fetch and Request in this page.
            _ = try await webView.evaluateJavaScript("""
                window.fetch = function rainPatchedFetch() {}; window.Request = function RainPatchedRequest() {}; 0
                """)
            if let script { _ = try await webView.evaluateJavaScript(script + "; 0") }
            let result = try await webView.evaluateJavaScript("""
                (function() {
                  var direct = document.createElement('iframe');
                  document.body.appendChild(direct);
                  var wrapper = document.createElement('div');
                  wrapper.appendChild(document.createElement('iframe'));
                  document.body.appendChild(wrapper);
                  var nested = wrapper.querySelector('iframe');
                  return JSON.stringify({
                    direct: direct.contentWindow.fetch === window.fetch,
                    request: direct.contentWindow.Request === window.Request,
                    nested: nested.contentWindow.fetch === window.fetch,
                    native: Function.prototype.toString.call(Node.prototype.appendChild).indexOf('[native code]') !== -1
                  });
                })()
                """) as? String
            withExtendedLifetime(delegate) {}
            return result
        }
        let protected = try await page(running: injected)
        XCTAssertEqual(protected, #"{"direct":true,"request":true,"nested":true,"native":true}"#)
        let control = try await page(running: nil)
        XCTAssertEqual(control, #"{"direct":false,"request":false,"nested":false,"native":true}"#)
    }

    /// Regression (2026-12-13): a video site's watch page requires Trusted Types, so the
    /// quick-fix rule that rewrites its inline script threw on a plain string, did nothing,
    /// and the site's ad-blocker wall came up.
    @MainActor
    func testNodeTextRulesRewriteScriptsOnATrustedTypesPage() async throws {
        let rules = """
        example.com##+js(rpnt, script, rain_original, rain_rewritten)
        example.com##+js(rmnt, script, rainRemoved)
        """
        let entry = try XCTUnwrap(FilterListCatalogLoader.bundled().lists.first { $0.id == "ubo-quick-fixes" })
        let engine = try XCTUnwrap(AdblockEngine(lists: [.init(entry: entry, text: rules)]))
        XCTAssertTrue(engine.useResources(json: try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())))
        let base = try XCTUnwrap(URL(string: "https://example.com/watch"))
        let injected = try XCTUnwrap(engine.cosmeticResources(for: base)).injectedScript

        func page(running script: String?) async throws -> String? {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            if let script {
                configuration.userContentController.addUserScript(
                    WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            let loaded = expectation(description: "page")
            let delegate = LoadWaiter { loaded.fulfill() }
            webView.navigationDelegate = delegate
            webView.loadHTMLString("""
                <!doctype html><meta http-equiv="Content-Security-Policy" content="require-trusted-types-for 'script'">
                <body><script>window.rainRan = "rain_original";</script><script>window.rainRemoved = true;</script></body>
                """, baseURL: base)
            await fulfillment(of: [loaded], timeout: 10)
            let result = try await webView.evaluateJavaScript("""
                (function() {
                  var plain = 'allowed';
                  try { document.createElement('script').textContent = '0'; } catch (e) { plain = 'refused'; }
                  return [window.rainRan, String(window.rainRemoved), plain].join(' ');
                })()
                """) as? String
            withExtendedLifetime(delegate) {}
            return result
        }
        let protected = try await page(running: injected)
        XCTAssertEqual(protected, "rain_rewritten undefined refused")
        let control = try await page(running: nil)
        XCTAssertEqual(control, "rain_original true refused")
    }
}

private final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var done: (() -> Void)?
    init(_ done: @escaping () -> Void) { self.done = done }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?(); done = nil }
}
