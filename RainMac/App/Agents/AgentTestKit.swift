// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Where the test kit may work (mac-agent-bridge D29): the owner's local development servers,
/// never the web.
enum AgentTestOrigins {
    static let maximumExtra = 32

    /// Whether `url` is on a local development origin: http or https with no name or
    /// password, any port, and a host that is `localhost`, a name under `.localhost` or
    /// `.test`, `127.0.0.1`, `::1`, or a pattern from the owner's `extra` list.
    static func isLocal(_ url: URL?, extra: [String]) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil,
              let host = normalizedHost(url.host(percentEncoded: false)) else { return false }
        guard host.allSatisfy(\.isASCII) else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".test") { return true }
        if isLoopback(host) { return true }
        return extra.contains { matches(host, pattern: $0) }
    }

    /// `127.0.0.1` exactly (the owner's list), or any spelling of `::1`. Other `127/8`
    /// addresses, mapped, short, hex and octal forms are not local.
    static func isLoopback(_ host: String) -> Bool {
        if host == "127.0.0.1" { return true }
        guard host.contains(":") else { return false }
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return false }
        return withUnsafeBytes(of: &address) { bytes in bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1 }
    }

    /// A pattern the owner may add in Settings: a host (`myapp.internal`, `192.168.1.20`) or
    /// `*.` and a domain below a public suffix (`*.dev.example`), never a bare top-level
    /// domain, a port, a path or a scheme. Nil when it isn't one.
    static func pattern(from text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasSuffix(".") { value.removeLast() }
        guard !value.isEmpty, value.count <= 253 else { return nil }
        let wildcard = value.hasPrefix("*.")
        let host = wildcard ? String(value.dropFirst(2)) : value
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }) else { return nil }
        // `*.com` or `*.co.uk` would be the web: a wildcard needs a domain below a public suffix.
        if wildcard, labels.count < 2 || PublicSuffix.registrableDomain(host: "x." + host) == "x." + host { return nil }
        return value
    }

    static func normalizedHost(_ host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty ? nil : host
    }

    static func matches(_ host: String, pattern: String) -> Bool {
        if pattern.hasPrefix("*.") { return host.hasSuffix(String(pattern.dropFirst())) }
        return host == pattern
    }

    /// The host and port the activity log keeps for a test tab: two dev servers differ only
    /// by port (D33).
    static func loggedHost(_ url: URL?) -> String? {
        guard let host = normalizedHost(url?.host(percentEncoded: false)) else { return nil }
        if let port = url?.port { return "\(host):\(port)" }
        return host
    }
}

/// One test tab's record (mac-agent-bridge D32): what its pages logged, threw and fetched,
/// as the page's own shim reported it, so untrusted, bounded and rate-limited. The main
/// document's status comes from WebKit and is marked trusted.
@MainActor
final class AgentTestPage: NSObject, WKScriptMessageHandler {
    static let handlerName = "rainTestKit"
    static let ringLimit = 500
    static let longestText = 2048
    static let messagesPerSecond = 200

    /// Whether an address is local; the bench's rule, read at every check.
    let isLocal: (URL?) -> Bool
    private let started = Date()
    private(set) var console: [[String: Any]] = []
    private(set) var consoleDropped = 0
    private var consoleSeq = 0
    /// Errors, page errors, rejections and failed loads since the agent last read the console.
    private(set) var errorsUnread = 0
    private(set) var network: [[String: Any]] = []
    private(set) var networkDropped = 0
    private var networkSeq = 0
    private var inflight: [String: (method: String, url: String, started: Date)] = [:]
    private(set) var lastNetworkChange = Date()
    private var rateWindow = Date()
    private var rateCount = 0
    /// While an `evaluate` runs, a confirm or prompt is answered at once (D31).
    var evaluating = 0

    init(isLocal: @escaping (URL?) -> Bool) {
        self.isLocal = isLocal
    }

    var inflightCount: Int { inflight.count }
    var oldestInflight: String? { inflight.values.min { $0.started < $1.started }?.url }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.world == .page, let body = message.body as? [String: Any], let kind = body["k"] as? String else { return }
        let now = Date()
        if now.timeIntervalSince(rateWindow) >= 1 { rateWindow = now; rateCount = 0 }
        rateCount += 1
        // A request's end is always taken, so a flood can't leave it open for ever.
        guard rateCount <= Self.messagesPerSecond || (kind == "net" && body["phase"] as? String == "end") else {
            if kind == "net" { networkDropped += 1 } else { consoleDropped += 1 }
            return
        }
        // Which frame posted it comes from WebKit, never from the page.
        let top = message.frameInfo.isMainFrame
        switch kind {
        case "console":
            guard let level = body["kind"] as? String,
                  ["log", "info", "warn", "error", "debug", "pageerror", "rejection", "resource_error"].contains(level) else { return }
            var entry: [String: Any] = ["kind": level, "text": Self.cut(body["text"])]
            if let source = body["source"] as? String { entry["source"] = String(source.prefix(600)) }
            if !top { entry["frame"] = true }
            appendConsole(entry)
            if ["error", "pageerror", "rejection", "resource_error"].contains(level) { errorsUnread += 1 }
        case "net":
            guard let id = body["id"] as? String, id.count <= 40, let phase = body["phase"] as? String else { return }
            if phase == "start" {
                guard inflight.count < Self.ringLimit else { networkDropped += 1; return }
                inflight[id] = (String((body["method"] as? String ?? "GET").prefix(16)), Self.cut(body["url"]), now)
                lastNetworkChange = now
            } else if phase == "end", let open = inflight.removeValue(forKey: id) {
                lastNetworkChange = now
                var entry: [String: Any] = ["method": open.method, "url": open.url,
                                            "duration_ms": (body["ms"] as? NSNumber)?.intValue ?? Int(now.timeIntervalSince(open.started) * 1000)]
                if let status = (body["status"] as? NSNumber)?.intValue { entry["status"] = status }
                if let error = body["error"] as? String {
                    entry["failed"] = String(error.prefix(500))
                    errorsUnread += 1
                } else if let status = entry["status"] as? Int, status >= 400 {
                    errorsUnread += 1
                }
                if !top { entry["frame"] = true }
                appendNetwork(entry)
            }
        default:
            return
        }
    }

    /// The main document's response, from WebKit's navigation delegate.
    func noteDocument(_ url: URL?, status: Int?) {
        var entry: [String: Any] = ["method": "GET", "url": Self.cut(url?.absoluteString), "document": true, "trusted": true]
        if let status { entry["status"] = status }
        if let status, status >= 400 { errorsUnread += 1 }
        appendNetwork(entry)
    }

    /// A main-frame load that failed or was refused.
    func noteDocumentFailure(_ url: URL?, reason: String) {
        appendNetwork(["method": "GET", "url": Self.cut(url?.absoluteString), "document": true, "trusted": true,
                       "failed": String(reason.prefix(500))])
        errorsUnread += 1
    }

    /// A new document: a marker, never a clear, so errors during redirects stay readable.
    func noteNavigation(_ url: URL?) {
        appendConsole(["kind": "navigation", "text": Self.cut(url?.absoluteString)])
        // Requests of the page that left will never end.
        inflight.removeAll()
        lastNetworkChange = Date()
    }

    /// Console entries after `since` (a `seq`), of `kinds`; marks errors read.
    func readConsole(since: Int?, kinds: Set<String>?) -> [String: Any] {
        let rows = console.filter { row in
            (since.map { (row["seq"] as? Int ?? 0) > $0 } ?? true) && (kinds.map { $0.contains(row["kind"] as? String ?? "") } ?? true)
        }
        errorsUnread = 0
        return ["entries": rows, "dropped": consoleDropped, "last": consoleSeq]
    }

    func readNetwork(since: Int?, failedOnly: Bool) -> [String: Any] {
        let rows = network.filter { row in
            guard since.map({ (row["seq"] as? Int ?? 0) > $0 }) ?? true else { return false }
            guard failedOnly else { return true }
            return row["failed"] != nil || (row["status"] as? Int ?? 0) >= 400
        }
        let open = inflight.values.sorted { $0.started < $1.started }.map { ["method": $0.method, "url": $0.url] }
        return ["entries": rows, "in_flight": open, "dropped": networkDropped, "last": networkSeq]
    }

    private func appendConsole(_ entry: [String: Any]) {
        consoleSeq += 1
        var entry = entry
        entry["seq"] = consoleSeq
        entry["ms"] = Int(Date().timeIntervalSince(started) * 1000)
        console.append(entry)
        if console.count > Self.ringLimit { console.removeFirst(console.count - Self.ringLimit); consoleDropped += 1 }
    }

    private func appendNetwork(_ entry: [String: Any]) {
        networkSeq += 1
        var entry = entry
        entry["seq"] = networkSeq
        entry["ms"] = Int(Date().timeIntervalSince(started) * 1000)
        network.append(entry)
        if network.count > Self.ringLimit { network.removeFirst(network.count - Self.ringLimit); networkDropped += 1 }
    }

    private static func cut(_ value: Any?) -> String {
        String(String(describing: value.flatMap { $0 as? String } ?? "").prefix(longestText))
    }

    /// The shim: console, page errors, rejections, failed loads, and fetch and XHR start and
    /// end, posted to the handler from every frame at document start. The page can call the
    /// handler too, so nothing it posts is trusted.
    static let shim = #"""
    (() => {
      const handlers = window.webkit && window.webkit.messageHandlers;
      const handler = handlers && handlers.rainTestKit;
      if (!handler) return;
      const post = handler.postMessage.bind(handler);
      const top = window === window.top;
      const frameKey = Math.random().toString(36).slice(2, 10);
      const LONG = 2048;
      const text = (v) => {
        try {
          if (typeof v === 'string') return v;
          if (v instanceof Error) return v.stack ? v.name + ': ' + v.message + '\n' + v.stack : String(v);
          const j = JSON.stringify(v);
          return j === undefined ? String(v) : j;
        } catch (e) { try { return String(v); } catch (e2) { return '[unprintable]'; } }
      };
      const send = (m) => { try { m.top = top; post(m); } catch (e) {} };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level];
        if (typeof original !== 'function') continue;
        console[level] = function (...args) {
          send({ k: 'console', kind: level, text: args.map(text).join(' ').slice(0, LONG) });
          return original.apply(this, args);
        };
      }
      addEventListener('error', (e) => {
        const t = e.target;
        if (t && t !== window && t.tagName) {
          send({ k: 'console', kind: 'resource_error', text: (t.tagName.toLowerCase() + ' ' + String(t.currentSrc || t.src || t.href || '')).slice(0, LONG) });
          return;
        }
        const m = { k: 'console', kind: 'pageerror', text: text(e.error || e.message).slice(0, LONG) };
        if (e.filename) m.source = String(e.filename).slice(0, 500) + ':' + e.lineno + ':' + e.colno;
        send(m);
      }, true);
      addEventListener('unhandledrejection', (e) => send({ k: 'console', kind: 'rejection', text: text(e.reason).slice(0, LONG) }));
      let seq = 0;
      const absolute = (u) => { try { return new URL(String(u), location.href).href.slice(0, LONG); } catch (e) { return String(u).slice(0, LONG); } };
      const fetch0 = window.fetch;
      if (typeof fetch0 === 'function') {
        window.fetch = function (input, init) {
          const id = frameKey + ':' + (++seq);
          let method = 'GET', url = '';
          try {
            method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
            url = absolute(input && typeof input === 'object' && 'url' in input ? input.url : input);
          } catch (e) {}
          const t0 = performance.now();
          send({ k: 'net', phase: 'start', id, method, url });
          let result;
          try { result = fetch0.apply(this, arguments); } catch (e) { send({ k: 'net', phase: 'end', id, error: text(e).slice(0, 500), ms: 0 }); throw e; }
          return result.then(
            (r) => { send({ k: 'net', phase: 'end', id, status: r.status, ms: Math.round(performance.now() - t0) }); return r; },
            (e) => { send({ k: 'net', phase: 'end', id, error: text(e).slice(0, 500), ms: Math.round(performance.now() - t0) }); throw e; });
        };
      }
      const X = window.XMLHttpRequest && window.XMLHttpRequest.prototype;
      if (X) {
        const open0 = X.open, send0 = X.send;
        X.open = function (method, url) {
          try { this.__rainNet = { method: String(method || 'GET').toUpperCase(), url: absolute(url) }; } catch (e) {}
          return open0.apply(this, arguments);
        };
        X.send = function () {
          const info = this.__rainNet || { method: 'GET', url: '' };
          const id = frameKey + ':' + (++seq), t0 = performance.now();
          let failed = null;
          send({ k: 'net', phase: 'start', id, method: info.method, url: info.url });
          this.addEventListener('error', () => { failed = 'network error'; });
          this.addEventListener('abort', () => { failed = 'aborted'; });
          this.addEventListener('timeout', () => { failed = 'timed out'; });
          this.addEventListener('loadend', () => {
            const m = { k: 'net', phase: 'end', id, ms: Math.round(performance.now() - t0) };
            if (failed) m.error = failed; else m.status = this.status;
            send(m);
          });
          return send0.apply(this, arguments);
        };
      }
    })();
    """#
}

/// One agent connection's test tabs (mac-agent-bridge D28): pages outside the catalog, in a
/// website data store of their own that no other connection and none of the owner's tabs
/// share. Never in the sidebar, never handed over, closed with the connection.
@MainActor
final class AgentTestBench {
    static let maximumTabs = 4
    nonisolated static let defaultSize = NSSize(width: 1280, height: 800)

    enum BenchError: Error { case full, notLocal }

    let connection: UInt64
    let profileID: UUID
    /// The bench's store: fresh, in memory, gone with the bench or a reset.
    private(set) var context: BrowsingContext
    private(set) var tabs: [BrowserTab] = []
    private var sizes: [UUID: NSSize] = [:]
    private var schemes: [UUID: String] = [:]
    let isLocal: (URL?) -> Bool
    /// Room left across the bridge (D28: eight test tabs in all).
    private let hasRoom: () -> Bool
    /// Every tab the bench makes, popups included: the connection counts it as a test tab
    /// from then on, open or closed (D28).
    var onOpened: ((UUID) -> Void)?
    private(set) var lastUse = Date()

    init(connection: UInt64, profileID: UUID, isLocal: @escaping (URL?) -> Bool, hasRoom: @escaping () -> Bool) {
        self.connection = connection
        self.profileID = profileID
        self.isLocal = isLocal
        self.hasRoom = hasRoom
        context = BrowsingContext(mode: .privateBrowsing, profileID: profileID)
    }

    func tab(_ id: UUID) -> BrowserTab? { tabs.first { $0.id == id } }

    /// The host and port of the newest page, for the menu bar.
    var host: String? { tabs.last.flatMap { AgentTestOrigins.loggedHost($0.session.webView?.url ?? $0.session.committedURL) } }

    func touched() { lastUse = Date() }

    /// Opens `url` in a new test tab, lit and laid out at `size`.
    func open(_ url: URL, size: NSSize = defaultSize, colorScheme: String? = nil) throws -> BrowserTab {
        guard isLocal(url) else { throw BenchError.notLocal }
        guard tabs.count < Self.maximumTabs, hasRoom() else { throw BenchError.full }
        let session = BrowserSession(committedURL: url, browsingContext: context, rulesLoader: { _ in [] })
        prepare(session)
        let tab = BrowserTab(session: session)
        tabs.append(tab)
        onOpened?(tab.id)
        sizes[tab.id] = size
        if let colorScheme { schemes[tab.id] = colorScheme }
        session.activate()
        show(tab)
        touched()
        return tab
    }

    /// Lights the tab's page in the rendering window at its size and colour scheme.
    @discardableResult
    func show(_ tab: BrowserTab) -> WKWebView? {
        guard let view = tab.session.webView else { return nil }
        switch schemes[tab.id] {
        case "dark": view.appearance = NSAppearance(named: .darkAqua)
        case "light": view.appearance = NSAppearance(named: .aqua)
        default: view.appearance = nil
        }
        AgentStage.shared.render(view, size: sizes[tab.id] ?? Self.defaultSize, for: connection)
        touched()
        return view
    }

    func setSize(_ size: NSSize?, colorScheme: String?, of tab: BrowserTab) {
        if let size { sizes[tab.id] = size }
        if let colorScheme { schemes[tab.id] = colorScheme }
        show(tab)
    }

    func size(of tab: BrowserTab) -> NSSize { sizes[tab.id] ?? Self.defaultSize }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        sizes[id] = nil
        schemes[id] = nil
        tab.session.onPopup = nil
        tab.session.onScriptPopup = nil
        tab.session.onCloseScriptPopup = nil
        tab.session.onAgentTestLeftLocal = nil
        tab.session.close()
    }

    func closeAll() {
        for tab in tabs { close(tab.id) }
    }

    /// Every tab closed and a fresh store: nothing the pages kept survives (D35).
    func reset() {
        closeAll()
        context = BrowsingContext(mode: .privateBrowsing, profileID: profileID)
    }

    /// A test tab's wiring: an agent's page UI rules, the record and the local rule, no
    /// history; popups stay on the bench or are refused.
    private func prepare(_ session: BrowserSession) {
        session.agentHeld = true
        let isLocal = self.isLocal
        session.agentTest = AgentTestPage(isLocal: isLocal)
        session.suspendHistoryRecording()
        session.onPopup = { [weak self, weak session] url in
            guard let self, let session else { return }
            do {
                _ = try self.open(url, size: self.sizes[session.id] ?? Self.defaultSize, colorScheme: self.schemes[session.id])
                session.noteAgentEvent("popup_opened")
            } catch {
                session.noteAgentEvent(error as? BenchError == .notLocal ? "popup_blocked: not local" : "popup_blocked")
            }
        }
        session.onScriptPopup = { [weak self, weak session] url, configuration in
            guard let self, let session else { return nil }
            return self.adoptScriptPopup(url, configuration: configuration, from: session)
        }
        session.onCloseScriptPopup = { [weak self, weak session] in
            guard let self, let session else { return }
            self.close(session.id)
        }
        session.onAgentTestLeftLocal = { [weak self, weak session] in
            // After WebKit's commit callback returns: never close a web view inside it.
            DispatchQueue.main.async {
                guard let self, let session else { return }
                session.noteAgentEvent("left_local: the tab was closed")
                self.close(session.id)
            }
        }
    }

    private func adoptScriptPopup(_ url: URL, configuration: WKWebViewConfiguration, from source: BrowserSession) -> WKWebView? {
        guard configuration.websiteDataStore === context.websiteDataStore, isLocal(url),
              tabs.count < Self.maximumTabs, hasRoom(), source.admitsScriptPopup() else {
            source.noteAgentEvent(isLocal(url) ? "popup_blocked" : "popup_blocked: not local")
            return nil
        }
        let popup = BrowserSession(browsingContext: context, rulesLoader: { _ in [] })
        prepare(popup)
        let view = popup.adoptPopup(configuration: configuration, opener: source.id, url: url)
        let tab = BrowserTab(session: popup)
        tabs.append(tab)
        onOpened?(tab.id)
        sizes[tab.id] = sizes[source.id] ?? Self.defaultSize
        schemes[tab.id] = schemes[source.id]
        source.trackScriptPopup(popup)
        show(tab)
        source.noteAgentEvent("popup_opened")
        return view
    }
}
