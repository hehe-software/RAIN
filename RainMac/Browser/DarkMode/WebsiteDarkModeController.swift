// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import AppKit
import Observation
import WebKit

/// Owns the isolated-world bridge for one visible runtime, never the hidden host.
@MainActor @Observable
final class WebsiteDarkModeController: NSObject, WKScriptMessageHandlerWithReply {
    private weak var runtime: BrowserRuntime?
    private(set) var state = "off"
    private(set) var url: URL?
    private var installed = false
    private var closed = false
    private struct Frame {
        let id = UUID()
        let document: String
        let info: WKFrameInfo
        let sequence: Int
    }
    private var frames: [UUID: Frame] = [:]
    private var frameSequence = 0
    private var document = UUID().uuidString
    // Bounded history lets page-cache frames prove this runtime issued their old token.
    private var issuedDocuments: [String] = []
    private var committedDocument: String?
    private var committedMainFrameRestored = false
    private var committedURL: URL?
    private var previousDocument: (id: String, url: URL?, requests: Int)?
    private var pendingState: String?
    private var matchedFix: [String: Any]?
    private var committedFix: [String: Any]?
    private var fixCache: [String: (host: String, fix: [String: Any]?)] = [:]
    private var fixes: DarkModeFixes?
    private let fetcher = DarkModeStylesheetFetcher()
    private var appearanceObserver: NSObjectProtocol?
    private var motionObserver: NSObjectProtocol?
    private var updateTask: Task<Void, Never>?
    private var updateGeneration = 0
    private var fixesTask: Task<Void, Never>?
    private var fixesWaiters: [UUID: CheckedContinuation<DarkModeFixes?, Never>] = [:]
    private var javaScriptWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var stylesheetTasks: [UUID: Task<Void, Never>] = [:]
    private var stylesheetReplies: [UUID: (Any?, String?) -> Void] = [:]
    #if DEBUG
    var submitJavaScriptForTesting: ((@escaping @MainActor @Sendable (Result<Any, Error>) -> Void) -> Void)?
    private(set) var javaScriptResumeCountForTesting = 0
    #endif
    var context: BrowsingContext? { runtime?.shieldsOwnerContext }
    var theme: WebsiteDarkTheme {
        theme(for: committedDocument == nil ? matchedFix : committedFix)
    }
    private func theme(for fix: [String: Any]?) -> WebsiteDarkTheme {
        .resolve(fix?["theme"] as? String ?? BrowserAppearanceSettings.shared.websiteDarkTheme)
    }
    private func cacheFix() {
        fixCache = fixCache.filter { $0.key == document || $0.key == committedDocument }
        matchedFix = cachedFix(document: document, url: url)
        if let committedDocument { committedFix = cachedFix(document: committedDocument, url: committedURL) }
    }
    private func cachedFix(document: String, url: URL?) -> [String: Any]? {
        guard let fixes else { return nil }
        let host = url?.host ?? ""
        if let cached = fixCache[document], cached.host == host { return cached.fix }
        let fix = fixes.match(host: host) as? [String: Any]
        fixCache[document] = (host, fix)
        return fix
    }
    var appearanceIsDark: Bool {
        runtime?.webView.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
    var globalIsOn: Bool {
        let mode = BrowserAppearanceSettings.shared.websiteDarkMode
        return mode == .always || (mode == .matchAppearance && appearanceIsDark)
    }
    init(runtime: BrowserRuntime) {
        self.runtime = runtime
        super.init()
        issuedDocuments.append(document)
        SiteDarkMode.shared.register(self)
        appearanceObserver = NotificationCenter.default.addObserver(forName: BrowserAppearanceSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        refresh()
    }
    func close() {
        guard !closed else { return }
        closed = true
        updateGeneration &+= 1
        updateTask?.cancel(); updateTask = nil
        fixesTask?.cancel(); fixesTask = nil
        let loading = Array(fixesWaiters.values)
        fixesWaiters.removeAll()
        for waiter in loading { waiter.resume(returning: nil) }
        for id in Array(javaScriptWaiters.keys) { finishJavaScript(id) }
        for task in stylesheetTasks.values { task.cancel() }
        stylesheetTasks.removeAll()
        let replies = Array(stylesheetReplies.values)
        stylesheetReplies.removeAll()
        for reply in replies { reply(["css": ""], nil) }
        fetcher.close(); frames.removeAll()
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
        if let motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(motionObserver) }
        appearanceObserver = nil; motionObserver = nil
        if let runtime, installed { DarkModeScripts.removeDark(on: runtime.webView.configuration.userContentController, handlerName: DarkModeScripts.handlerName(launchToken: BrowserScripts.launchToken)) }
        installed = false
        runtime = nil
        fixCache.removeAll(); matchedFix = nil; committedFix = nil; fixes = nil
        #if DEBUG
        submitJavaScriptForTesting = nil
        #endif
        SiteDarkMode.shared.unregister(self)
    }
    func beginNavigation(_ url: URL) {
        if previousDocument == nil { previousDocument = (document, self.url, fetcher.requestCount) }
        self.url = url
        document = UUID().uuidString
        issuedDocuments.append(document)
        if issuedDocuments.count > 64 { issuedDocuments.removeFirst(issuedDocuments.count - 64) }
        fetcher.reset()
        pendingState = nil
        cacheFix()
    }
    func committed() {
        committedDocument = document
        committedMainFrameRestored = false
        committedURL = runtime?.webView.url ?? url
        url = committedURL
        cacheFix()
        committedFix = matchedFix
        frames = frames.filter { $0.value.document == document }
        previousDocument = nil
        let mode = resolvedMode(for: committedURL)
        setState(mode == "on" || (mode == "auto" && appearanceIsDark) ? "on" : "off")
        if let pendingState { setState(pendingState) }
        pendingState = nil
    }
    func restoreCommittedDocument() {
        guard !closed, let previousDocument else { return }
        self.previousDocument = nil
        document = previousDocument.id
        url = previousDocument.url
        matchedFix = committedFix
        pendingState = nil
        frames = frames.filter { $0.value.document == document }
        fetcher.reset(count: previousDocument.requests)
        // Keep the displayed state: Off may already have disabled this document.
        refresh()
    }
    private func resolvedMode(for url: URL?) -> String {
        guard let url, ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return "off" }
        switch SiteDarkMode.shared.choice(host: url.host ?? "", context: context) {
        case .on: return "on"
        case .off: return "off"
        case .default:
            switch BrowserAppearanceSettings.shared.websiteDarkMode {
            case .off: return "off"
            case .always: return "on"
            case .matchAppearance: return "auto"
            }
        }
    }
    private func config(committed: Bool = false) -> DarkModeConfig {
        let fix = committed ? committedFix : matchedFix
        let pageURL = committed ? committedURL : url
        // A site set to On is darkened even when it renders dark itself.
        let siteOn = pageURL.map { SiteDarkMode.shared.choice(host: $0.host ?? "", context: context) == .on } ?? false
        return DarkModeConfig(mode: resolvedMode(for: pageURL), theme: theme(for: fix),
            motion: !Motion.reduceMotion, mainFix: fix,
            handler: DarkModeScripts.handlerName(launchToken: BrowserScripts.launchToken),
            document: committed ? (committedDocument ?? document) : document, ignoreNative: siteOn)
    }
    private func source(_ cfg: DarkModeConfig) -> String {
        DarkModeScripts.configSource(cfg, shieldMarker: BrowserScripts.shieldMarker)
    }
    /// Called after Shields rebuild, before allowing a main-frame navigation.
    func prepareScripts() async {
        guard !closed, !Task.isCancelled else { return }
        if SiteDarkMode.shared.needsEngine(context: context) {
            let loaded = await loadFixes()
            guard !closed, !Task.isCancelled else { return }
            fixes = loaded
        }
        cacheFix()
        if installed && !SiteDarkMode.shared.needsEngine(context: context) {
            replaceConfig(config())
            await disableFrames()
            guard !closed, !Task.isCancelled else { return }
            setState("off")
        }
        reconcileInstallation()
        guard installed else { return }
        let cfg = config()
        replaceConfig(cfg)
        updateCanvas()
    }
    private func replaceConfig(_ cfg: DarkModeConfig) {
        guard !closed, let runtime, !runtime.isClosed else { return }
        DarkModeScripts.replaceDarkConfig(on: runtime.webView.configuration.userContentController, source: source(cfg))
    }
    #if DEBUG
    /// Tests name their fixture hosts here; the bundled list knows only real sites.
    static var fixesForTesting: DarkModeFixes?
    #endif
    private func loadFixes() async -> DarkModeFixes? {
        if let fixes { return fixes }
        #if DEBUG
        if let injected = Self.fixesForTesting { fixes = injected; return injected }
        #endif
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !closed, !Task.isCancelled else { continuation.resume(returning: nil); return }
                fixesWaiters[id] = continuation
                guard fixesTask == nil else { return }
                fixesTask = Task { [weak self] in
                    let loaded = await DarkModeFixes.load()
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    self.fixes = loaded
                    self.fixesTask = nil
                    let waiters = Array(self.fixesWaiters.values)
                    self.fixesWaiters.removeAll()
                    for waiter in waiters { waiter.resume(returning: loaded) }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.fixesWaiters.removeValue(forKey: id)?.resume(returning: nil) }
        }
    }
    private func reconcileInstallation() {
        guard let runtime, !closed else { return }
        let needed = SiteDarkMode.shared.needsEngine(context: context)
        let controller = runtime.webView.configuration.userContentController
        if needed && !installed {
            DarkModeScripts.installDark(on: controller, handler: self, handlerName: DarkModeScripts.handlerName(launchToken: BrowserScripts.launchToken)); installed = true
        } else if !needed && installed {
            DarkModeScripts.removeDark(on: controller, handlerName: DarkModeScripts.handlerName(launchToken: BrowserScripts.launchToken)); installed = false
            frames.removeAll(); fetcher.cancelPending()
        }
    }
    func refresh(apply: Bool = true) {
        guard !closed else { return }
        updateGeneration &+= 1
        let generation = updateGeneration
        updateTask?.cancel()
        updateTask = Task { [weak self] in
            guard let self, !self.closed, !Task.isCancelled else { return }
            let needed = SiteDarkMode.shared.needsEngine(context: self.context)
            if needed {
                let loaded = await self.loadFixes()
                guard !self.closed, !Task.isCancelled, generation == self.updateGeneration else { return }
                self.fixes = loaded
            }
            guard !self.closed, !Task.isCancelled, generation == self.updateGeneration else { return }
            self.cacheFix()
            let wasInstalled = self.installed
            // Disable the running document before removing its handler/scripts.
            if wasInstalled && !needed {
                self.replaceConfig(self.config())
                await self.disableFrames()
                guard !Task.isCancelled, generation == self.updateGeneration, !self.closed else { return }
                self.setState("off")
            }
            self.reconcileInstallation()
            guard self.installed else { return }
            let cfg = self.config()
            self.replaceConfig(cfg)
            self.updateCanvas(predictingNavigation: false)
            if !wasInstalled {
                // Existing subframes join on their next load; new documents get both scripts.
                await self.evaluate("if (!(window.__rainDark && window.__rainDark.start)) {\n" + DarkModeScripts.engineSource + "\n}\nwindow.__rainDark.start(cfg);",
                    config: self.config(committed: self.committedDocument != nil))
            } else if apply { await self.updateFrames(self.config(committed: true)) }
            guard !self.closed, !Task.isCancelled, generation == self.updateGeneration else { return }
            SiteDarkMode.shared.noteState()
        }
    }
    private func disableFrames() async {
        // Disable the displayed document first, then every other recorded frame.
        let records = (frames.values.filter { $0.document == committedDocument }
            + frames.values.filter { $0.document != committedDocument }).map { (id: $0.id, document: $0.document) }
        for frame in records {
            guard !closed, !Task.isCancelled else { return }
            var cfg = config(committed: frame.document == committedDocument)
            cfg.mode = "off"
            cfg.document = frame.document
            await evaluate("window.__rainDark && window.__rainDark.update(cfg)", config: cfg, frameID: frame.id)
            guard !closed, !Task.isCancelled else { return }
        }
    }
    private func updateFrames(_ cfg: DarkModeConfig) async {
        guard !closed, let epoch = committedDocument else { return }
        let records = frames.values.filter { $0.document == epoch }.map(\.id)
        for id in records {
            guard !closed, !Task.isCancelled, epoch == committedDocument else { return }
            await evaluate("window.__rainDark && window.__rainDark.update(cfg)", config: cfg, frameID: id)
            guard !closed, !Task.isCancelled, epoch == committedDocument else { return }
        }
    }
    private func evaluate(_ script: String, config: DarkModeConfig, frameID: UUID? = nil) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !closed, !Task.isCancelled else { continuation.resume(); return }
                javaScriptWaiters[id] = continuation
                submitJavaScript(script, config: config, frameID: frameID, id: id)
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.finishJavaScript(id) }
        }
    }
    // Keep WebKit objects in this synchronous scope, never in a suspended task.
    private func submitJavaScript(_ script: String, config: DarkModeConfig, frameID: UUID?, id: UUID) {
        guard !closed, let runtime, !runtime.isClosed else { finishJavaScript(id); return }
        let frame = frameID.flatMap { frames[$0]?.info }
        guard frameID == nil || frame != nil else { finishJavaScript(id); return }
        let completion: @MainActor @Sendable (Result<Any, Error>) -> Void = { [weak self] result in
            guard let self, self.javaScriptWaiters[id] != nil else { return }
            if case .failure = result, let frameID { self.frames.removeValue(forKey: frameID) }
            self.finishJavaScript(id)
        }
        #if DEBUG
        if let submitJavaScriptForTesting { submitJavaScriptForTesting(completion); return }
        #endif
        runtime.webView.callAsyncJavaScript(script, arguments: ["cfg": config.json], in: frame,
                                           in: DarkModeScripts.contentWorld, completionHandler: completion)
    }
    private func finishJavaScript(_ id: UUID) {
        guard let waiter = javaScriptWaiters.removeValue(forKey: id) else { return }
        #if DEBUG
        javaScriptResumeCountForTesting += 1
        #endif
        waiter.resume()
    }
    private func updateCanvas(predictingNavigation: Bool = true) {
        guard let runtime, !closed else { return }
        let mode = resolvedMode(for: predictingNavigation ? url : committedURL)
        let darkens = mode == "on" || (mode == "auto" && appearanceIsDark)
        runtime.webView.underPageBackgroundColor = darkens && (predictingNavigation || state == "on") ? theme(for: predictingNavigation ? matchedFix : committedFix).color : nil
    }
    private func setState(_ state: String) {
        guard !closed else { return }
        self.state = state
        if state != "on" { runtime?.webView.underPageBackgroundColor = nil }
        else { runtime?.webView.underPageBackgroundColor = theme.color }
        SiteDarkMode.shared.noteState()
        NotificationCenter.default.post(name: Self.stateDidChange, object: runtime)
    }
    static let stateDidChange = Notification.Name("rain.websiteDarkMode.stateDidChange")

    private func record(_ frame: WKFrameInfo, document: String) {
        // Frame-info objects are message snapshots, not stable frame identities.
        if frame.isMainFrame { frames = frames.filter { $0.value.document != document || !$0.value.info.isMainFrame } }
        if frames.count >= 1024,
           let oldest = frames.values.filter({ !$0.info.isMainFrame }).min(by: { $0.sequence < $1.sequence }) {
            frames.removeValue(forKey: oldest.id)
        }
        let record = Frame(document: document, info: frame, sequence: frameSequence)
        frameSequence += 1
        frames[record.id] = record
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard !closed, let runtime, !runtime.isClosed,
              message.webView === runtime.webView,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { replyHandler(nil, "stale or malformed"); return }
        if type == "restored" {
            guard message.frameInfo.webView === runtime.webView,
                  let oldToken = body["document"] as? String,
                  let committedDocument,
                  message.frameInfo.isMainFrame
                    ? message.frameInfo.request.url == runtime.committedMainFrameURL
                    : (issuedDocuments.contains(oldToken) || committedMainFrameRestored) else {
                replyHandler(nil, "stale restoration"); return
            }
            if message.frameInfo.isMainFrame { committedMainFrameRestored = true }
            record(message.frameInfo, document: committedDocument)
            replyHandler(["document": committedDocument, "cfg": config(committed: true).json], nil)
            return
        }
        guard let token = body["document"] as? String,
              token == document || token == committedDocument else { replyHandler(nil, "stale document"); return }
        switch type {
        case "hello":
            guard let host = body["host"] as? String,
                  host.lowercased() == (message.frameInfo.request.url?.host ?? "").lowercased() else {
                replyHandler(nil, "invalid host"); return
            }
            record(message.frameInfo, document: token)
            let fix: Any? = message.frameInfo.isMainFrame
                ? (token == committedDocument ? committedFix : matchedFix)
                : fixes?.match(host: host)
            replyHandler(["fix": fix ?? NSNull()], nil)
        case "state":
            guard message.frameInfo.isMainFrame, let state = body["state"] as? String,
                  ["on", "native", "off"].contains(state) else { replyHandler(nil, "invalid state"); return }
            if token == committedDocument { setState(state) }
            else { pendingState = state }
            replyHandler([:], nil)
        case "css":
            // The fetcher's budget belongs to the navigation token; the displayed
            // document keeps live settings, but cannot spend the next page's budget.
            guard token == document else { replyHandler(["css": ""], nil); return }
            // A proxied profile's page loads go through its proxy, but the fetcher's own
            // session can't, so it would show the stylesheet's host the real address. Its
            // cross-origin sheets stay unread, as before the fetcher existed.
            guard runtime.webView.configuration.websiteDataStore.proxyConfigurations.isEmpty else {
                replyHandler(["css": ""], nil); return
            }
            guard let raw = body["url"] as? String, raw.count < 16_384, let url = URL(string: raw), let pageURL = token == committedDocument ? committedURL : self.url else {
                replyHandler(["css": ""], nil); return
            }
            let epoch = token
            let shields = runtime.shields
            let engine = shields.shieldsEnabled ? EngineStore.shared.engine(for: shields.adsLevel) : nil
            // If Shields are enabled but their engine is unavailable, fail closed.
            guard !shields.shieldsEnabled || engine != nil else { replyHandler(["css": ""], nil); return }
            let id = UUID()
            stylesheetReplies[id] = replyHandler
            stylesheetTasks[id] = Task { [weak self, fetcher] in
                guard !Task.isCancelled, self?.closed == false, self?.document == epoch else {
                    self?.finishStylesheet(id, css: "", document: epoch); return
                }
                let css = await fetcher.fetch(url) { target in
                    engine?.shouldBlock(url: target, sourceURL: pageURL, type: .stylesheet) != true
                }
                self?.finishStylesheet(id, css: css, document: epoch)
            }
        default: replyHandler(nil, "unknown message")
        }
    }
    private func finishStylesheet(_ id: UUID, css: String, document: String) {
        stylesheetTasks.removeValue(forKey: id)
        let reply = stylesheetReplies.removeValue(forKey: id)
        reply?(["css": !closed && !Task.isCancelled && self.document == document ? css : ""], nil)
    }
}
