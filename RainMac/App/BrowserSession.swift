// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import OSLog
import Security
import SwiftUI
import WebKit

enum ConnectionSecurity {
    case secure, notSecure, none

    static func state(for url: URL?, isCommitted: Bool, isProvisional: Bool,
                      serverTrust: SecTrust?, hasOnlySecureContent: Bool) -> Self {
        guard isCommitted, !isProvisional else { return .none }
        switch url?.scheme?.lowercased() {
        case "https": return serverTrust != nil && hasOnlySecureContent ? .secure : .notSecure
        case "http": return .notSecure
        default: return .none
        }
    }
}

@MainActor
@Observable
final class BrowserSession {
    /// Why this tab stays out of pictures: overview snapshots and Reading List thumbnails
    /// (mac-session-state-at-rest D6). Each reason has one owner, so one owner's reset never
    /// clears another's: the password page resets its own on every commit. Form profiles add
    /// theirs (their D15).
    enum SensitivityReason: Hashable { case password }
    private(set) var sensitivity: Set<SensitivityReason> = []
    var isSensitive: Bool { !sensitivity.isEmpty }

    func setSensitive(_ sensitive: Bool, for reason: SensitivityReason) {
        guard sensitivity.contains(reason) != sensitive else { return }
        if sensitive { sensitivity.insert(reason) } else { sensitivity.remove(reason) }
    }
    let sidebarMedia = SidebarMediaState()
    private(set) var cameraCaptureState: WKMediaCaptureState = .none
    private(set) var microphoneCaptureState: WKMediaCaptureState = .none
    var captureLabels: [String] {
        var labels: [String] = []
        if cameraCaptureState != .none { labels.append(cameraCaptureState == .active ? "Using camera" : "Camera muted") }
        if microphoneCaptureState != .none { labels.append(microphoneCaptureState == .active ? "Using microphone" : "Microphone muted") }
        return labels
    }
    var captureSymbols: [String] {
        var symbols: [String] = []
        if cameraCaptureState != .none { symbols.append(cameraCaptureState == .active ? "video.fill" : "video.slash.fill") }
        if microphoneCaptureState != .none { symbols.append(microphoneCaptureState == .active ? "mic.fill" : "mic.slash.fill") }
        return symbols
    }
    func setCaptureState(_ state: WKMediaCaptureState) {
        webView?.setCameraCaptureState(state, completionHandler: nil)
        webView?.setMicrophoneCaptureState(state, completionHandler: nil)
    }
    func clearCaptureIndicators() {
        cameraCaptureState = .none
        microphoneCaptureState = .none
        sidebarMedia.onChange?()
    }
    let id: UUID
    let browsingContext: BrowsingContext
    var isPrivate: Bool { browsingContext.mode == .privateBrowsing }
    private(set) var committedURL: URL?
    /// Future workspace snapshots. Not invoked for the metadata passed to `init`.
    var onCommittedURLChange: ((URL?) -> Void)?
    /// Normal-session visit. Navigation id plus committed URL. The coordinator picks the title.
    var onHistoryCommit: ((UUID, URL, BrowserLibraryStore.HistoryVisitContext) -> Void)?
    /// How the first load of a tab opened with an address came, set before it activates: a
    /// history or favorite row opened in a new tab from the address field. Nil for links.
    var firstVisit: BrowserLibraryStore.HistoryVisitContext?
    /// Nonempty page title for the same navigation id and committed URL.
    var onHistoryTitle: ((UUID, URL, String) -> Void)?
    /// `window.open` / `target=_blank` of a committed web URL. The workspace opens a tab.
    /// Nil keeps the displaced load in this tab. External URLs still confirm here.
    var onPopup: ((URL) -> Void)?
    var onScriptPopup: ((URL, WKWebViewConfiguration) -> WKWebView?)?
    var onCloseScriptPopup: (() -> Void)?
    private(set) var openerTabID: UUID?
    private struct PopupReference { weak var session: BrowserSession? }
    private var scriptPopups: [PopupReference] = []

    func admitsScriptPopup() -> Bool {
        scriptPopups.removeAll { $0.session == nil || $0.session?.closed == true }
        return scriptPopups.count < 20
    }

    func trackScriptPopup(_ popup: BrowserSession) {
        scriptPopups.append(PopupReference(session: popup))
    }
    var onOpenImageInNewTab: ((URL) -> Void)?
    private var openedImageURL: URL?
    func openImage(_ url: URL) {
        guard LinkCapture.imageURL(url.absoluteString) != nil else { return }
        openedImageURL = url
        enqueueLoad(url)
    }
    var onOpenLinkInNewTab: ((URL) -> Void)?
    var onOpenLinkInNewWindow: ((URL) -> Void)?
    var onOpenLinkInSplit: ((URL) -> Void)?
    var canOpenLinkInSplit: (() -> Bool)?
    var onOpenLinkPreview: ((URL) -> Void)?
    var onAddLinkToReadingList: ((URL, String) -> Void)?
    /// False for a link preview until Expand. Private sessions still record nothing.
    private(set) var recordsHistory = true
    /// The site a pinned tab or an essential must stay on. Nil for a normal tab.
    /// Read at decision time so a pin or a same-site navigation is seen immediately.
    var pinnedNavigationSite: (() -> URL?)?
    #if DEBUG
    /// Test-only window for pin gesture evidence. Release does not compile this.
    /// Honoured only in the XCTest host; every other launch uses the web view's window.
    var pinnedGestureWindow: (() -> NSWindow?)?
    #endif
    /// A user-initiated main-frame navigation from a pin or an essential to another site.
    /// The workspace opens a normal tab. Nil leaves the navigation in this tab.
    var onOpenOffSite: ((URL) -> Void)?
    /// Bumped on unload, reset, and close. An off-site open still waiting on the queue is dropped.
    private var pinnedOpenGeneration = 0
    private static let gestureLock = NSLock()
    /// Gesture stamp already used to open one tab from this window. Downloads keep their own check.
    private static var admittedGestureStamp: [ObjectIdentifier: TimeInterval] = [:]
    /// Ownership survives unmounting a background tab; hidden hosts never receive it.
    weak var pageDialogWindow: NSWindow?
    var pageDialogVisible = false
    private(set) var runtime: BrowserRuntime?
    /// The tab lives in an agent's session (mac-agent-bridge D5). Its runtime is made for a
    /// page nobody watches, and the page's dialogs, downloads, pickers and outside links are
    /// answered without showing anything (D8). Set before the first activation.
    var agentHeld = false
    /// Set on a test tab (mac-agent-bridge D28) before its runtime is built: its record and
    /// its local rule. Nil on every other tab.
    var agentTest: AgentTestPage?
    /// A test tab whose page left the local origins: the bench closes it (D29's fuse).
    var onAgentTestLeftLocal: (() -> Void)?
    /// What the page did that the agent should hear about, oldest first; each result drains it.
    private(set) var agentEvents: [String] = []

    /// An agent working in this owner's tab (mac-agent-bridge D26): until `until`, while no
    /// window shows the tab, its page UI follows the agent's rules. It never makes the tab
    /// the agent's (`agentHeld` stays false), so nothing rebuilds or reloads it.
    var agentTouch: (registrationID: UUID, until: Date)?

    /// The touch window is open and the owner isn't looking at the tab.
    var agentTouching: Bool {
        guard let touch = agentTouch, touch.until > Date(), !agentHeld else { return false }
        return webView?.window == nil
    }

    /// The agent's rules for page UI: an agent's own tab, or an owner's tab an agent is
    /// working in unseen.
    var followsAgentRules: Bool { agentHeld || agentTouching }

    func noteAgentEvent(_ event: String) {
        guard agentHeld || (agentTouch?.until ?? .distantPast) > Date(), agentEvents.count < 32 else { return }
        agentEvents.append(event)
    }

    func drainAgentEvents() -> [String] {
        defer { agentEvents = [] }
        return agentEvents
    }

    /// A page's `confirm` or `prompt` waiting for the agent (mac-agent-bridge D15).
    struct AgentDialog {
        enum Kind: String { case confirm, prompt }
        let kind: Kind
        let message: String
        let defaultText: String?
        fileprivate let id: UUID
        fileprivate let complete: (Bool, String?) -> Void
    }

    static let agentDialogWait: TimeInterval = 30
    private(set) var agentDialog: AgentDialog?

    /// Holds the dialog for the agent's `answer_dialog`; with no answer in 30 s it is cancelled.
    func holdAgentDialog(_ kind: AgentDialog.Kind, message: String, defaultText: String?,
                         complete: @escaping (Bool, String?) -> Void) {
        agentDialog?.complete(false, nil)
        let id = UUID()
        agentDialog = AgentDialog(kind: kind, message: String(message.prefix(500)), defaultText: defaultText.map { String($0.prefix(500)) },
                                  id: id, complete: complete)
        noteAgentEvent("dialog_pending: \(kind.rawValue)")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.agentDialogWait) { [weak self] in
            guard let self, self.agentDialog?.id == id else { return }
            self.answerAgentDialog(accept: false, text: nil)
            self.noteAgentEvent("dialog_cancelled: \(kind.rawValue)")
        }
    }

    /// False when no dialog is waiting.
    @discardableResult
    func answerAgentDialog(accept: Bool, text: String?) -> Bool {
        guard let dialog = agentDialog else { return false }
        agentDialog = nil
        dialog.complete(accept, accept ? (text ?? dialog.defaultText ?? "") : nil)
        return true
    }

    private(set) var connectionSecurity: ConnectionSecurity = .none
    private(set) var serverTrust: SecTrust?
    /// Set only by didCommit, never restored tab metadata. Retained while a provisional
    /// load can fail back onto this document; provisional observations cannot replace it.
    private struct SecurityDocument {
        let url: URL
        var serverTrust: SecTrust?
        var hasOnlySecureContent: Bool
        /// Shown through a Visit Anyway exception, so never Secure (mac-certificate-warnings).
        var trustedByException = false
    }
    private var securityDocument: SecurityDocument?

    var addressText = ""
    /// Text typed into a blank New Tab's resting field, kept while another tab is shown.
    /// Memory only: never saved, so a private window's draft never reaches disk.
    @ObservationIgnored var addressDraft: String?
    var addressFocused = false
    var addressFocusToken = 0
    var title = "Rain"
    static let faviconDocumentDidChange = Notification.Name("RainFaviconDocumentDidChange")
    private(set) var faviconDocumentGeneration = UUID()
    var progress = 0.0
    /// True from the provisional callback until finish or failure. A failed provisional
    /// load restores the previous document, so failure ends the loading state too.
    private(set) var isPageLoading = false
    /// Retain the token until this load ends so stale callbacks cannot end its successor.
    private var loadingNavigation: WKNavigation?
    var canGoBack = false
    var canGoForward = false
    var loadError: String? {
        didSet { if loadError == nil { failedLoad = nil } }
    }
    /// Tab-owned recovery survives selection/rebinding, until this tab navigates or restores.
    private(set) var failedLoad: PageLoadFailure?
    var isSelectedPagePane = false
    /// When the current failure appeared. The warning's ⌥ keys wait a moment after it, so a
    /// key typed at the page that was there a moment ago can't trust a certificate.
    @ObservationIgnored private(set) var failedLoadSince = Date.distantPast
    /// The warning came on screen in the selected pane (again): its keys wait once more.
    func noteFailedLoadShown() { failedLoadSince = Date() }
    /// The warning's action row. Focus on any of its buttons is the warning's own.
    @ObservationIgnored weak var failedLoadActionRow: NSView?
    @ObservationIgnored weak var failedLoadRetryButton: NSButton?
    @ObservationIgnored private weak var recoveryFocusWindow: NSWindow?

    func focusPage() {
        guard isSelectedPagePane, floatingVideo == nil else { return }
        if failedLoad != nil {
            focusFailedLoadRetry()
        } else if let webView, let window = webView.window {
            window.makeFirstResponder(webView)
        }
    }

    func focusFailedLoadRetry() {
        guard isSelectedPagePane, failedLoad != nil,
              let button = failedLoadRetryButton, let window = button.window else { return }
        if window.makeFirstResponder(button) { recoveryFocusWindow = window }
    }

    private func restoreFocusAfterRecoveryCommit() {
        guard let window = recoveryFocusWindow else { return }
        recoveryFocusWindow = nil
        guard isSelectedPagePane, !addressFocused, let webView, webView.window === window else { return }
        let responder = window.firstResponder
        // A user who has moved to the address bar, sidebar or find bar keeps that focus.
        let onRow = failedLoadActionRow.map { row in (responder as? NSView)?.isDescendant(of: row) == true } ?? false
        guard responder == nil || responder === window || responder === window.contentView
            || responder === failedLoadRetryButton || onRow else { return }
        if webView.isHidden {
            // Cross-fade the container; never animate the web view's own layer,
            // which WebKit manages (fading it broke WebKit's async calls).
            if let container = webView.superview {
                Motion.crossFadeContents(of: container,
                    duration: Motion.crossFades(webView) ? Motion.reduced : Motion.crossFade)
            }
            webView.isHidden = false
        }
        window.makeFirstResponder(webView)
    }
    /// In memory only. Session snapshots continue to use the committed URL.
    private var requestedMainFrameURL: URL?

    var protectionError: String?
    var showingPage = false
    var pageCrashed = false
    /// Tab Activity (mac-tab-activity D5), in memory only: when the tab was last on screen,
    /// when and why Rain put it to sleep, and how often its page process ended.
    private(set) var lastViewed: Date?
    private(set) var slept: TabSleepRecord?
    private(set) var pageStops = 0
    func noteViewed(_ date: Date) { lastViewed = date }
    /// False from the moment a fresh web view is made (a tab waking from sleep, a new page
    /// process after a crash) until its page has drawn: until then the page view keeps the web
    /// view transparent over the card's ground, so it never flashes WebKit's blank white.
    private(set) var pageDrawn = true
    func notePageDrawn() { if !pageDrawn { pageDrawn = true } }
    func noteSlept(_ record: TabSleepRecord) { slept = record }
    /// Find bar for this tab. Cleared when the page navigates.
    var pageFind = PageFind()
    /// Bumps when the document changes. An in-flight find drops its result after that.
    var findEpoch = 0
    /// Set when the space is unloaded. Stays until the next committed page.
    var presentsUnloadedSpace = false
    /// Blocked loads plus cosmetic hits for the current document. In memory only.
    private(set) var blockedOnThisPage = 0
    private(set) var blockedRequestsOnThisPage = 0
    private(set) var hiddenElementsOnThisPage = 0
    /// Media reported for the current document, including subframes. A main-frame navigation clears it.
    private(set) var detectedMedia: [DetectedMedia] = []

    /// Frames whose fields hold text the person typed (`form-edits.js`, mac-tab-sleep D6).
    /// A new main-frame document clears them.
    private(set) var typedFrames: Set<String> = []
    var holdsTypedText: Bool { !typedFrames.isEmpty }

    func noteTypedText(key: String, typed: Bool) {
        guard !closed, runtime != nil else { return }
        if typed {
            guard typedFrames.count < 64 else { return }
            typedFrames.insert(key)
        } else {
            typedFrames.remove(key)
        }
    }
    /// Library used by Add. Nil uses the process model installed after the database opens.
    var playlistModel: PlaylistModel?
    /// Reader probe for the page in this tab. The shell enables Show Reader from this.
    private(set) var readerAvailability = ReaderAvailability()
    /// Percent applied through `pageZoom` for the current site. 100 is actual size.
    private(set) var pageTextPercent = BrowserPageTextSize.standard
    /// Host the current `pageTextPercent` was applied for. Zoom persists only for this host.
    private var zoomDocumentHost: String?
    let reader = BrowserReader()
    private(set) var readerSettings = BrowserReaderSettings()
    /// URL shown in the external-link confirmation. Further requests are ignored until it clears.
    var externalURL: URL? {
        get { pendingExternalURL }
        set {
            if newValue == nil {
                pendingExternalURL = nil
                return
            }
            guard pendingExternalURL == nil else { return }
            pendingExternalURL = newValue
        }
    }

    var webView: WKWebView? { runtime?.webView }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "protection")
    private static let protectionFailure = "Protection rules couldn't load."
    private var pendingExternalURL: URL?
    /// Keeps a submitted address on screen until that navigation commits.
    private var holdAddress = false
    /// Read by the workspace's progress pump so closed sessions stop re-arming.
    private(set) var closed = false
    /// Authorization survives web commits so Back can return to the opened file.
    private(set) var openHTMLDocument: OpenHTMLDocument?
    /// Snapshot eligibility follows the current document, independently of its retained grant.
    private(set) var isShowingHTMLDocument = false
    private var capturedInteractionState: SessionInteractionState?
    // Weak owners cover unloaded sessions too. Enforce the budget at acquisition,
    // including unload captures that happen outside a catalog snapshot.
    private static let interactionStateOwners = NSHashTable<BrowserSession>.weakObjects()

    private func retainInteractionState(_ state: SessionInteractionState) {
        capturedInteractionState = state
        Self.interactionStateOwners.add(self)
        let owners = Self.interactionStateOwners.allObjects.filter { $0.capturedInteractionState != nil }.sorted {
            let lhs = $0.capturedInteractionState!
            let rhs = $1.capturedInteractionState!
            return lhs.touched == rhs.touched ? $0.id.uuidString < $1.id.uuidString : lhs.touched > rhs.touched
        }
        var remaining = SessionInteractionState.maximumTotalBytes
        for owner in owners {
            guard let state = owner.capturedInteractionState else { continue }
            if state.data.count <= remaining {
                remaining -= state.data.count
            } else {
                owner.evictInteractionState()
                remaining = 0
            }
        }
    }
    private var interactionCaptureDisabled = false
    private var interactionStateDirty = true
    private var observedHistoryItems: [ObjectIdentifier] = []
    private var observedHistoryBackCount = 0
    var onInteractionStateChange: (() -> Void)?

    func markInteractionStateDirty() {
        interactionStateDirty = true
        lastInteractionTouch = Date()
        onInteractionStateChange?()
    }

    /// Eviction is not privacy revocation. A later navigation can capture again.
    func evictInteractionState() {
        capturedInteractionState = nil
        interactionStateDirty = false
    }
    private(set) var lastInteractionTouch = Date()

    /// Called only for catalog tabs, never preview or hidden Playlist hosts.
    func captureInteractionState() -> SessionInteractionState? {
        guard !closed, !isPrivate, recordsHistory, !interactionCaptureDisabled,
              !isShowingHTMLDocument, openHTMLDocument == nil,
              let url = committedURL else {
            capturedInteractionState = nil
            return nil
        }
        if interactionStateDirty, let webView {
            // An in-flight navigation must not pair another page's state with this URL.
            guard webView.url == url, !webView.isLoading else {
                return capturedInteractionState?.url == url ? capturedInteractionState : nil
            }
            interactionStateDirty = false
            let items = webView.backForwardList.backList + webView.backForwardList.forwardList
            guard items.allSatisfy({ SessionTab.isCommittedWebURL($0.url) }),
                  let data = webView.interactionState as? Data,
                  !data.isEmpty, data.count <= SessionInteractionState.maximumTabBytes else {
                capturedInteractionState = nil
                return nil
            }
            retainInteractionState(SessionInteractionState(
                data: data, url: url, profileID: browsingContext.profileID, touched: lastInteractionTouch))
        }
        return capturedInteractionState?.url == url ? capturedInteractionState : nil
    }

    func installInteractionState(_ state: SessionInteractionState?) {
        // Every tab a restored session brings back: its first load is a restore, whether or not
        // its page state survived (`mac-address-suggestions` D2).
        if !restoreArmed { firstVisit = .init(kind: .restore) }
        guard !isPrivate, let state, state.url == committedURL,
              !state.data.isEmpty, state.data.count <= SessionInteractionState.maximumTabBytes,
              state.profileID == browsingContext.profileID else { return }
        retainInteractionState(state)
        interactionStateDirty = false
        lastInteractionTouch = state.touched
    }

    /// Rain is about to write a password into this web view's page. The POST that follows stays
    /// in its back/forward list after the person moves on, so that list is never captured again;
    /// a fresh runtime starts an empty list, and capture with it (mac-session-state-at-rest D6).
    func holdInteractionCapture() {
        capturedInteractionState = nil
        interactionCaptureDisabled = true
        // The next save drops the state the sidecar still holds for this tab.
        onInteractionStateChange?()
    }

    /// A live back-forward list can still contain cleared forms. Do not recapture it.
    func clearInteractionState() {
        capturedInteractionState = nil
        interactionCaptureDisabled = true
        runtime?.discardPendingInteractionState()
    }

    private var restoreArmed = false
    /// Media from the committed document, kept while a provisional load can still fail back onto it.
    private var heldDetectedMedia: [DetectedMedia]?
    private var heldMediaFrames: [String: WKFrameInfo]?
    /// Frame that produced each report. Add re-reads that frame before insertion.
    private var mediaFrames: [String: WKFrameInfo] = [:]
    private static let detectedMediaLimit = 32
    private(set) var restoreURL: URL?
    private let rulesLoader: BrowserRuntime.RulesLoader
    private let webViewFactory: BrowserRuntime.WebViewFactory
    private let pageTextDefaults: UserDefaults
    private let readerDefaults: UserDefaults

    init(
        id: UUID = UUID(),
        committedURL: URL? = nil,
        browsingContext: BrowsingContext? = nil,
        onCommittedURLChange: ((URL?) -> Void)? = nil,
        rulesLoader: BrowserRuntime.RulesLoader? = nil,
        webViewFactory: BrowserRuntime.WebViewFactory? = nil,
        pageTextDefaults: UserDefaults = TestHostIsolation.defaults,
        readerDefaults: UserDefaults = TestHostIsolation.defaults
    ) {
        self.id = id
        self.browsingContext = browsingContext ?? BrowsingContext(mode: .normal)
        self.onCommittedURLChange = onCommittedURLChange
        self.rulesLoader = rulesLoader ?? BrowserRuntime.defaultRulesLoader
        self.webViewFactory = webViewFactory ?? BrowserRuntime.defaultWebViewFactory
        self.pageTextDefaults = pageTextDefaults
        self.readerDefaults = readerDefaults
        self.readerSettings = BrowserReaderSettings.load(
            profileID: self.browsingContext.profileID,
            defaults: readerDefaults
        )
        if let committedURL, SessionTab.isCommittedWebURL(committedURL) {
            self.committedURL = committedURL
            self.restoreURL = committedURL
            self.addressText = committedURL.absoluteString
            self.pageTextPercent = storedPageTextPercent(for: committedURL)
            self.zoomDocumentHost = committedURL.host?.lowercased()
        } else {
            self.restoreURL = nil
        }
        reader.onChange = { [weak self] in
            self?.publishReaderAvailability()
        }
        // A player's own Picture in Picture button or menu item floats its video.
        sidebarMedia.onPictureInPicture = { [weak self] key, frame, enter in
            guard let self else { return }
            FloatingVideos.shared.pageRequest(self, key: key, frame: frame, enter: enter)
        }
        LiveBrowserSessions.remember(self)
    }

    deinit {
        let sessionID = id
        MainActor.assumeIsolated {
            ReaderPresenter.shared.hide(sessionID: sessionID)
            LiveBrowserSessions.forget(self)
            // WebKit requires a held dialog's completion before its page goes.
            agentDialog?.complete(false, nil)
            runtime?.close()
            runtime = nil
        }
    }

    /// Synchronous alias for the first paint. Does not wait on rules.
    func boot() {
        activate()
    }

    /// Creates the single runtime on first call and resumes restore metadata once.
    /// Repeated calls keep that runtime. Rules work is owned by the runtime.
    func activate() {
        guard !closed, ensureRuntime() != nil else { return }
        lastInteractionTouch = Date()
        if !restoreArmed {
            restoreArmed = true
            if let restoreURL {
                if let state = capturedInteractionState, !interactionCaptureDisabled {
                    // A restored or woken tab: no visit weight (`mac-address-suggestions` D2).
                    runtime?.requestInteractionRestore(state.data, fallbackURL: restoreURL)
                    firstVisit = nil
                } else {
                    navigate(restoreURL, visit: firstVisit)
                    firstVisit = nil
                }
            } else if let openHTMLDocument {
                loadHTMLDocument(openHTMLDocument)
            } else {
                // A blank tab has nothing to commit, so the unloaded placeholder would stick.
                presentsUnloadedSpace = false
            }
        }
        runtime?.warm()
    }

    /// Schedules another rules attempt on the existing runtime. The failed URL stays pending there.
    func retryProtection() {
        guard !closed, let runtime else { return }
        protectionError = nil
        runtime.retryRules()
    }

    /// Permanent. Drops the runtime before an in-flight rules loader finishes.
    func close() {
        guard !closed else { return }
        closed = true
        FloatingVideos.shared.end(self)
        answerAgentDialog(accept: false, text: nil)
        if let view = webView { AgentStage.shared.unpark(view) }
        loadingNavigation = nil
        reader.onChange = nil
        ReaderPresenter.shared.hide(sessionID: id)
        reader.reset()
        LiveBrowserSessions.forget(self)
        onInteractionStateChange = nil
        capturedInteractionState = nil
        onCommittedURLChange = nil
        onHistoryCommit = nil
        onHistoryTitle = nil
        onPopup = nil
        onScriptPopup = nil
        onCloseScriptPopup = nil
        onOpenImageInNewTab = nil
        openedImageURL = nil
        onOpenLinkInNewTab = nil
        onOpenLinkInNewWindow = nil
        onOpenLinkInSplit = nil
        canOpenLinkInSplit = nil
        onOpenLinkPreview = nil
        onAddLinkToReadingList = nil
        pinnedOpenGeneration &+= 1
        pinnedNavigationSite = nil
        #if DEBUG
        pinnedGestureWindow = nil
        #endif
        onOpenOffSite = nil
        pendingExternalURL = nil
        // WebHost removes the web view when the page card mounts another session.
        // Detaching it here, while that host still owns the view, keeps the runtime alive.
        detectedMedia = []
        heldDetectedMedia = nil
        mediaFrames = [:]
        heldMediaFrames = nil
        runtime?.close()
        runtime = nil
        typedFrames.removeAll()
        clearCaptureIndicators()
        connectionSecurity = .none
        serverTrust = nil
        securityDocument = nil
        openHTMLDocument = nil
        loadError = nil
        requestedMainFrameURL = nil
    }

    /// Pinned-row reset form of `unload(resumingAt:)`: additionally discards the browsed
    /// address — the tab's current address becomes `url`, armed for exactly one load, and
    /// nothing about the address it had navigated to survives activation, unpinning or a
    /// cross-profile move. (Unloading a whole space keeps and resumes the current
    /// address; that flow calls `unload(resumingAt:)` directly.)
    func unloadToAddress(_ url: URL) {
        unload(resumingAt: url)
        capturedInteractionState = nil
        committedURL = nil
        addressText = url.absoluteString
        let host = AddressResolver.hostForDisplay(url)
        title = host.isEmpty ? url.absoluteString : host
    }

    /// Metadata-only change of the current address, as at init: not a navigation commit,
    /// so `onCommittedURLChange` is not invoked. Used when an unloaded pinned row's pinned
    /// address becomes the tab's plain current address (unpin before the reload).
    func replaceCommittedURL(_ url: URL?) {
        guard !closed else { return }
        committedURL = url
        clearCaptureIndicators()
        connectionSecurity = .none
        serverTrust = nil
        securityDocument = nil
    }

    /// Unloads the runtime but keeps the session usable and keeps the metadata (committed
    /// URL, title, address text). The next activation loads `resumeURL` exactly once;
    /// later activations only warm the runtime. Unlike `close()` this is not permanent.
    func unload(resumingAt resumeURL: URL?) {
        // WebKit requires every dialog completion to be called before its page goes.
        answerAgentDialog(accept: false, text: nil)
        guard !closed else { return }
        FloatingVideos.shared.end(self)
        _ = captureInteractionState()
        pinnedOpenGeneration &+= 1
        ReaderPresenter.shared.hide(sessionID: id)
        reader.reset()
        runtime?.close()
        runtime = nil
        typedFrames.removeAll()
        clearCaptureIndicators()
        connectionSecurity = .none
        serverTrust = nil
        securityDocument = nil
        openHTMLDocument = nil
        detectedMedia = []
        heldDetectedMedia = nil
        mediaFrames = [:]
        heldMediaFrames = nil
        restoreArmed = false
        restoreURL = resumeURL
        // A slept tab's wake is a restore, with or without its page state (D2).
        firstVisit = .init(kind: .restore)
        holdAddress = false
        clearPageFind()
        pendingExternalURL = nil
        protectionError = nil
        loadError = nil
        requestedMainFrameURL = nil
        progress = 0
        loadingNavigation = nil
        isPageLoading = false
        canGoBack = false
        canGoForward = false
        showingPage = false
        pageCrashed = false
    }

    /// The tab shows no page and no recovery view (protection, crash, failure, unloaded):
    /// the start page, or the resting address field (`mac-card-chrome` D4).
    var showsBlankNewTab: Bool {
        !closed && !showingPage && !(presentsUnloadedSpace) && !pageCrashed
            && failedLoad == nil && protectionError == nil
    }

    /// A blank New Tab with no address at all: not one opened with a link or restored with
    /// an address, and not one loading its first page. Only this one holds a resting field.
    var isEmptyNewTab: Bool {
        showsBlankNewTab && committedURL == nil && !isPageLoading
    }

    func requestAddressFocus() {
        addressFocusToken += 1
    }

    /// `visit` says how a row chosen in the address field counts (`CommandBarModel.visitContext`).
    /// Without it the address text itself was typed: a search counts as a link visit and
    /// learns nothing, an address is a typed visit that learns from that text.
    func submitAddress(visit: BrowserLibraryStore.HistoryVisitContext? = nil) {
        let typed = addressText
        addressFocused = false
        guard let url = AddressResolver.resolve(typed, engine: .current) else { return }
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearch = url == SearchEngine.current.queryURL(trimmed)
        addressText = url.absoluteString
        holdAddress = true
        navigate(url, typedAddress: true,
                 visit: visit ?? (isSearch ? .init(kind: .link) : .init(kind: .typed, pick: trimmed)))
    }

    func cancelAddressEdit() {
        addressFocused = false
        holdAddress = false
        if let failedLoad {
            addressText = failedLoad.url.absoluteString
            holdAddress = true
        } else if let url = webView?.url, Self.isDisplayablePage(url) {
            addressText = url.absoluteString
        } else {
            addressText = ""
        }
    }

    func reload(ignoringCache: Bool = false) {
        guard canReload else { return }
        if let failedLoad {
            navigate(failedLoad.url, cachePolicy: ignoringCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy,
                     visit: .init(kind: .retry))
            return
        }
        loadError = nil
        pageCrashed = false
        runtime?.discardPendingInteractionState()
        runtime?.discardPopupRetry()
        runtime?.discardDownloadTrust()
        if ignoringCache { webView?.reloadFromOrigin() }
        else { webView?.reload() }
    }

    /// Visit Anyway (mac-certificate-warnings): trusts the certificate the failed load showed,
    /// for its host and port in this tab's store until Rain quits, then loads the page again.
    /// Never in a tab that follows agent rules.
    func visitDespiteCertificate() {
        guard !closed, !followsAgentRules, let certificate = failedLoad?.certificate else { return }
        CertificateExceptions.allow(certificate.trust, host: certificate.host, port: certificate.port,
                                    in: browsingContext)
        reload()
    }

    /// Always Visit (mac-certificate-remember): as Visit Anyway, and kept across quits for this
    /// host and port in the tab's profile. Never in an agent tab or a private window, and not
    /// offered while the Library is closed. If the write itself fails, the page still opens,
    /// trusted until Rain quits as with Visit Anyway (spec: "Always Visit").
    func alwaysVisitDespiteCertificate() {
        guard canAlwaysVisitDespiteCertificate, let certificate = failedLoad?.certificate else { return }
        if !CertificateExceptions.remember(certificate.trust, host: certificate.host, port: certificate.port,
                                           in: browsingContext) {
            CertificateExceptions.allow(certificate.trust, host: certificate.host, port: certificate.port,
                                        in: browsingContext)
        }
        reload()
    }

    var canVisitDespiteCertificate: Bool { !closed && !followsAgentRules && failedLoad?.certificate != nil }
    var canAlwaysVisitDespiteCertificate: Bool {
        canVisitDespiteCertificate && browsingContext.mode == .normal && CertificateExceptions.canRemember
    }

    /// The failed load's certificate isn't the one remembered for its host and port.
    var failedCertificateChanged: Bool {
        guard let certificate = failedLoad?.certificate else { return false }
        return CertificateExceptions.differsFromRemembered(certificate.trust, host: certificate.host, port: certificate.port,
                                                           in: browsingContext)
    }

    func stop() {
        runtime?.discardPendingInteractionState()
        runtime?.cancelPendingMainFramePolicy()
        webView?.stopLoading()
    }

    func goBack() {
        guard canGoBack else { return }
        loadError = nil
        pageCrashed = false
        runtime?.discardPendingInteractionState()
        runtime?.discardPopupRetry()
        runtime?.discardDownloadTrust()
        webView?.goBack()
    }

    func goForward() {
        guard canGoForward else { return }
        loadError = nil
        pageCrashed = false
        runtime?.discardPendingInteractionState()
        runtime?.discardPopupRetry()
        runtime?.discardDownloadTrust()
        webView?.goForward()
    }

    var backHistory: [WKBackForwardListItem] {
        Array((webView?.backForwardList.backList ?? []).reversed().prefix(20))
    }

    var forwardHistory: [WKBackForwardListItem] {
        Array((webView?.backForwardList.forwardList ?? []).prefix(20))
    }

    func go(to item: WKBackForwardListItem) {
        guard let webView,
              (webView.backForwardList.backList + webView.backForwardList.forwardList).contains(where: { $0 === item }) else { return }
        loadError = nil
        pageCrashed = false
        requestedMainFrameURL = item.url
        runtime?.discardPendingInteractionState()
        runtime?.discardPopupRetry()
        runtime?.discardDownloadTrust()
        webView.go(to: item)
    }

    var canReload: Bool {
        (showingPage || pageCrashed || failedLoad != nil) && protectionError == nil && webView != nil
    }

    var canAdjustPageZoom: Bool {
        guard !closed, webView != nil, protectionError == nil else { return false }
        guard runtime?.isMainFrameProvisional != true else { return false }
        guard let url = webView?.url ?? committedURL, Self.isWebContent(url), let host = displayedZoomHost(url) else {
            return false
        }
        if let zoomDocumentHost, zoomDocumentHost != host { return false }
        return true
    }

    var canZoomIn: Bool { canAdjustPageZoom && pageTextPercent < BrowserPageTextSize.maximum }
    var canZoomOut: Bool { canAdjustPageZoom && pageTextPercent > BrowserPageTextSize.minimum }

    func zoomIn() { setPageTextPercent(pageTextPercent + BrowserPageTextSize.step) }
    func zoomOut() { setPageTextPercent(pageTextPercent - BrowserPageTextSize.step) }
    func actualSize() { setPageTextPercent(BrowserPageTextSize.standard) }

    /// Applies `percent` to the document now on screen and stores it for that document's host.
    /// A provisional navigation keeps the previous site's stored value unchanged.
    func setPageTextPercent(_ percent: Int) {
        guard canAdjustPageZoom, let host = displayedZoomHost(webView?.url ?? committedURL) else { return }
        let clamped = BrowserPageTextSize.clamp(percent)
        pageTextPercent = clamped
        zoomDocumentHost = host
        webView?.pageZoom = BrowserPageTextSize.zoom(for: clamped)
        guard !isPrivate else { return }
        BrowserPageTextSize.save(clamped, profileID: browsingContext.profileID, host: host, defaults: pageTextDefaults)
    }

    /// Puts the stored zoom on the web view. A private window stays at 100% for each new document and does not read the stored percent.
    func applyStoredPageZoom(for url: URL?) {
        guard !closed else { return }
        let percent = storedPageTextPercent(for: url)
        pageTextPercent = percent
        let host = url?.host?.lowercased()
        zoomDocumentHost = (host?.isEmpty == false) ? host : nil
        webView?.pageZoom = BrowserPageTextSize.zoom(for: percent)
    }

    /// Content rules the Reader web view installs before it renders. Missing rules suppress remote images.
    func readerContentRules() -> ReaderContentRules {
        runtime?.readerContentRules() ?? .blockingUnavailable
    }

    private func displayedZoomHost(_ url: URL?) -> String? {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    /// Private windows neither read nor write per-site text size. The in-memory zoom from `setPageTextPercent` lasts until the next document.
    private func storedPageTextPercent(for url: URL?) -> Int {
        guard !isPrivate, agentTest == nil else { return BrowserPageTextSize.standard }
        return BrowserPageTextSize.displayPercent(
            url: url,
            profileID: browsingContext.profileID,
            defaults: pageTextDefaults
        )
    }

    /// A page has exactly one presentation owner, including during pane retirement.
    weak var pageCardHost: PageCardViewController?
    /// Set while this tab's video floats in its own panel (mac-floating-videos). Only
    /// `FloatingVideos` sets it; the tab's card shows a placeholder meanwhile.
    var floatingVideo: FloatingVideo?

    func showReader() {
        // Reader reads the page, which a floating video has hidden: the video returns first.
        FloatingVideos.shared.returnVideo(self)
        guard !closed, !reader.isPreparing, reader.article == nil, let webView else { return }
        guard runtime?.isMainFrameProvisional != true else { return }
        let document = reader.documentGeneration
        if let retained = ReaderPresenter.shared.retainedArticle(for: self) {
            reader.restore(retained, document: document)
            return
        }
        Task { [weak self] in
            #if DEBUG
            if let delay = self?.reader.beforeShowForTesting {
                await delay()
            }
            #endif
            guard let self else { return }
            await self.reader.show(webView, document: document) { [weak self] in
                self?.runtime?.isMainFrameProvisional == true
            }
        }
    }

    func hideReader() {
        guard !closed else { return }
        reader.hide()
    }

    /// A link inside the Reader opens here, in the tab that showed the article.
    func openFromReader(_ url: URL) {
        guard !closed else { return }
        hideReader()
        navigate(url)
    }

    func updateReaderSettings(_ settings: BrowserReaderSettings) {
        guard !closed else { return }
        let stored = settings.clamped()
        readerSettings = stored
        if !isPrivate {
            stored.save(profileID: browsingContext.profileID, defaults: readerDefaults)
        }
        ReaderPresenter.shared.applySettings(stored, sessionID: id)
    }

    func resetReaderForNavigation() {
        guard !closed else { return }
        reader.reset()
    }

    /// A Playlist item playing on this blank New Tab (`mac-new-tab-page` D9). Memory only: it is
    /// never written to the session file, so a relaunch shows the page. The tab's sidebar row
    /// shows its title while the tab holds it.
    var startPagePlayingItem: PlaylistItem?

    /// This tab's New Tab player is playing now (D9): its sidebar row shows the playing mark,
    /// which mutes Rain's player rather than a page's media.
    var startPagePlaysNow: Bool {
        guard let item = startPagePlayingItem, !showingPage, StartPagePlaybackOwner.shared.sessionID == id,
              let service = PlaylistPlaybackCenter.service else { return false }
        return service.current?.playlistItemID == item.id && !service.isPrimaryPaused
    }

    /// Set when the New Tab page opens a Reading List item in Reader (`mac-new-tab-page` D11):
    /// the next readerable page opens in Reader once, then the flag clears.
    var opensReaderWhenReady = false

    func probeReader() {
        guard !closed, let webView, let url = webView.url else { return }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        guard runtime?.isMainFrameProvisional != true else { return }
        Task { [weak self] in
            await self?.reader.probe(webView)
            guard let self else { return }
            ReadingListCapture.pageReady(self, profileID: self.browsingContext.profileID)
            guard self.opensReaderWhenReady else { return }
            self.opensReaderWhenReady = false
            if self.reader.isAvailable { self.showReader() }
        }
    }

    private func publishReaderAvailability() {
        guard !closed else { return }
        let message = reader.error
        if message != nil { reader.error = nil }
        if let article = reader.article {
            ReaderPresenter.shared.present(session: self, article: article)
        } else {
            ReaderPresenter.shared.hide(sessionID: id)
        }
        let next = ReaderAvailability(
            isReaderable: reader.isAvailable,
            isShowing: reader.article != nil,
            isPreparing: reader.isPreparing
        )
        if next != readerAvailability { readerAvailability = next }
        if let message { presentReaderFailure(message) }
    }

    private func presentReaderFailure(_: String) {
        guard let window = webView?.window ?? NSApp.keyWindow else { return }
        let alert = NSAlert()
        alert.messageText = "Reader isn't available for this page"
        alert.informativeText = ""
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    func sync(from webView: WKWebView) {
        guard !closed else { return }
        let changedCapture = cameraCaptureState != webView.cameraCaptureState || microphoneCaptureState != webView.microphoneCaptureState
        cameraCaptureState = webView.cameraCaptureState
        microphoneCaptureState = webView.microphoneCaptureState
        if changedCapture { sidebarMedia.onChange?() }
        progress = webView.estimatedProgress
        // Availability stays true across B -> C. Compare the actual list too so
        // its changes invalidate the cached bytes and schedule normal publication.
        let list = webView.backForwardList
        let historyItems = (list.backList + [list.currentItem].compactMap { $0 } + list.forwardList)
            .map { ObjectIdentifier($0) }
        let historyChanged = canGoBack != webView.canGoBack || canGoForward != webView.canGoForward
            || observedHistoryItems != historyItems || observedHistoryBackCount != list.backList.count
        observedHistoryItems = historyItems
        observedHistoryBackCount = list.backList.count
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if historyChanged { markInteractionStateDirty() }
        let previousMediaTitle = title
        let trimmedTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host = AddressResolver.hostForDisplay(webView.url)
        if !trimmedTitle.isEmpty {
            title = trimmedTitle
        } else if !host.isEmpty {
            title = host
        } else if !showingPage {
            title = "Rain"
        }
        if previousMediaTitle != title { sidebarMedia.onChange?() }
        guard !addressFocused, !holdAddress, let url = webView.url, Self.isDisplayablePage(url) else { return }
        addressText = url.absoluteString
    }

    /// Only commits and security-property observations call this. URL/title/progress
    /// KVO must not reclassify a document after fragment or History API navigation.
    func updateConnectionSecurity(from webView: WKWebView) {
        guard !closed else { return }
        if runtime?.isMainFrameProvisional != true, var document = securityDocument {
            document.serverTrust = document.url.scheme?.lowercased() == "https"
                ? webView.serverTrust : nil
            document.trustedByException = document.serverTrust.map {
                CertificateExceptions.allows($0, host: document.url.host() ?? "", port: document.url.port,
                                             in: browsingContext)
            } ?? false
            document.hasOnlySecureContent = webView.hasOnlySecureContent
            securityDocument = document
        }
        restoreCommittedConnectionSecurity()
    }

    /// Runtime calls this only after restoring the surviving document and clearing its
    /// matching provisional navigation. Do not read transient WebKit security inputs here.
    func restoreCommittedConnectionSecurity() {
        guard !closed else { return }
        let provisional = runtime?.isMainFrameProvisional == true
        connectionSecurity = ConnectionSecurity.state(
            for: securityDocument?.url, isCommitted: securityDocument != nil,
            isProvisional: provisional,
            serverTrust: securityDocument?.trustedByException == true ? nil : securityDocument?.serverTrust,
            hasOnlySecureContent: securityDocument?.hasOnlySecureContent ?? false
        )
        serverTrust = provisional ? nil : securityDocument?.serverTrust
    }

    /// Only the loading KVO owns this update. Title, URL and progress notifications
    /// can arrive after a terminal delegate callback while WebKit still says loading.
    func noteLoadingChanged(_ loading: Bool) {
        guard !closed else { return }
        let settled = isPageLoading && !loading
        isPageLoading = loading
        // WebKit may settle isLoading after the terminal delegate callback.
        if settled || (!loading && interactionStateDirty) { markInteractionStateDirty() }
    }

    func beginProvisional(navigation: WKNavigation? = nil) {
        guard !closed else { return }
        // Any main-frame load replaces the page a floating video belongs to (V1 decisions).
        FloatingVideos.shared.returnVideo(self)
        faviconDocumentGeneration = UUID()
        connectionSecurity = .none
        serverTrust = nil
        loadingNavigation = navigation
        markInteractionStateDirty()
        if requestedMainFrameURL == nil { requestedMainFrameURL = webView?.url }
        loadError = nil
        pageCrashed = false
        isPageLoading = true
        clearPageFind()
    }

    func noteCommitted() {
        markInteractionStateDirty()
        guard !closed else { return }
        typedFrames.removeAll()
        faviconDocumentGeneration = UUID()
        defer { NotificationCenter.default.post(name: Self.faviconDocumentDidChange, object: self) }
        defer { restoreFocusAfterRecoveryCommit() }
        requestedMainFrameURL = nil
        loadError = nil
        // A commit that arrives after unload belongs to the runtime that just closed.
        // Clearing the placeholder then would put the start page under the unloaded rows.
        if runtime != nil {
            presentsUnloadedSpace = false
        }
        holdAddress = false
        if let webView {
            recordCommitted(webView.url)
            securityDocument = webView.url.map {
                SecurityDocument(url: $0, serverTrust: nil, hasOnlySecureContent: false)
            }
            updateConnectionSecurity(from: webView)
            sync(from: webView)
        }
    }

    /// Last non-live direct stream on this document, then a direct stream in a child frame,
    /// then a page-only report. A child frame keeps its own page URL. It is not rewritten
    /// as the parent, and a report whose page is not its frame never arrives here.
    var playlistCandidate: DetectedMedia? {
        guard let page = committedURL else { return nil }
        let eligible = detectedMedia.filter { !$0.isLive }
        let main = eligible.filter { PlaylistPageKey.matches($0.pageSrc, page) }
        let child = eligible.filter { !PlaylistPageKey.matches($0.pageSrc, page) }
        if let direct = main.last(where: { $0.src != nil }) { return direct }
        if let direct = child.last(where: { $0.src != nil }) { return direct }
        if let pageOnly = main.last(where: { $0.src == nil }) { return pageOnly }
        return child.last { $0.src == nil }
    }

    /// Private windows do not add. A confirmed add would still persist the item, so Add stays disabled.
    /// The element is read again in the isolated world. An unverified or live element is not probed.
    /// After the probe, detection state is read again. Live media is not inserted.
    /// Unsupported media and a missing library return `.unavailable` and write nothing.
    func addDetectedMediaToPlaylist() async -> PlaylistAddResult {
        guard !isPrivate else { return .unavailable }
        guard let media = playlistCandidate else { return .unavailable }
        guard let webView else { return .unavailable }
        let identity = Self.mediaIdentity(media)
        let verdict = await PlaylistLiveness.inspect(
            webView: webView,
            media: media,
            frame: mediaFrames[identity]
        )
        guard verdict.verified, !verdict.live else { return .unavailable }
        guard let model = playlistModel ?? PlaylistCenter.model else { return .unavailable }
        var checked = media
        checked.isLive = false
        return await model.add(checked, browserProfileID: browsingContext.profileID) { [weak self] in
            self?.detectedMedia.contains { Self.mediaIdentity($0) == identity && $0.isLive } ?? true
        }
    }

    func noteDetectedMedia(_ media: DetectedMedia, frame: WKFrameInfo? = nil) {
        guard !closed else { return }
        let identity = Self.mediaIdentity(media)
        detectedMedia.removeAll { Self.mediaIdentity($0) == identity }
        detectedMedia.append(media)
        if let frame {
            mediaFrames[identity] = frame
        }
        if detectedMedia.count > Self.detectedMediaLimit {
            let overflow = detectedMedia.count - Self.detectedMediaLimit
            for dropped in detectedMedia.prefix(overflow) {
                let key = Self.mediaIdentity(dropped)
                if !detectedMedia.dropFirst(overflow).contains(where: { Self.mediaIdentity($0) == key }) {
                    mediaFrames[key] = nil
                }
            }
            detectedMedia.removeFirst(overflow)
        }
    }

    /// Clears reports for a new main-frame document. The first call in a provisional chain
    /// keeps the committed document's reports so a failed load can put them back.
    func holdAndResetDetectedMedia() {
        guard !closed else { return }
        if heldDetectedMedia == nil {
            heldDetectedMedia = detectedMedia
            heldMediaFrames = mediaFrames
        }
        detectedMedia = []
        mediaFrames = [:]
    }

    /// The new document committed. Drop the previous document's reports.
    func keepDetectedMediaReset() {
        heldDetectedMedia = nil
        heldMediaFrames = nil
    }

    /// The provisional load failed. The committed document is still showing.
    func undoDetectedMediaReset() {
        guard !closed else { return }
        if let heldDetectedMedia {
            detectedMedia = heldDetectedMedia
            mediaFrames = heldMediaFrames ?? [:]
        }
        self.heldDetectedMedia = nil
        self.heldMediaFrames = nil
    }

    private static func mediaIdentity(_ media: DetectedMedia) -> String {
        if let src = media.src?.absoluteString {
            return "src\n" + src
        }
        return "page\n" + media.pageSrc.absoluteString
    }

    func noteBlockedOnThisPage(_ count: Int) {
        guard !closed else { return }
        blockedOnThisPage = count
        blockedRequestsOnThisPage = 0
        hiddenElementsOnThisPage = 0
    }

    func noteBlockedOnThisPage(requests: Int, cosmetics: Int) {
        guard !closed else { return }
        blockedRequestsOnThisPage = requests
        hiddenElementsOnThisPage = cosmetics
        blockedOnThisPage = ShieldArithmetic.saturatingAdd(requests, cosmetics)
    }

    /// `reportsFilterRefresh` is false for an unselected tab in a multi-window group.
    /// A web view with no window, including unit tests, still reports.
    func noteFinished(navigation: WKNavigation? = nil, reportsFilterRefresh: Bool = true) {
        guard !closed else { return }
        // Every main-frame finish must schedule a fresh session publication, even
        // when the loading/UI navigation token has already been retired.
        markInteractionStateDirty()
        guard navigation === loadingNavigation else { return }
        faviconDocumentGeneration = UUID()
        defer { NotificationCenter.default.post(name: Self.faviconDocumentDidChange, object: self) }
        loadingNavigation = nil
        holdAddress = false
        loadError = nil
        pageCrashed = false
        if let webView { sync(from: webView) }
        isPageLoading = false
        if reportsFilterRefresh {
            BrowserFilterCoordinator.shared.noteSelectedPageDidFinish()
        }
    }

    /// Runtime-only. Init, activation, and `noteCommitted()` do not call this.
    func emitHistoryVisit(for url: URL?, context: BrowserLibraryStore.HistoryVisitContext = .init()) -> UUID? {
        guard !closed, !isPrivate, recordsHistory, let url, SessionTab.isCommittedWebURL(url) else { return nil }
        let navigationID = UUID()
        onHistoryCommit?(navigationID, url, context)
        return navigationID
    }

    /// Runtime-only. Title is the finished page title, never a host fallback.
    func emitHistoryTitle(navigationID: UUID, url: URL, title: String) {
        guard !closed, !isPrivate, recordsHistory, SessionTab.isCommittedWebURL(url) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onHistoryTitle?(navigationID, url, trimmed)
    }

    func noteRequestedLoad(_ url: URL) {
        markInteractionStateDirty()
        requestedMainFrameURL = url
    }

    func noteFailure(_ error: Error, navigation: WKNavigation? = nil, provisional: Bool = false) {
        guard !closed, navigation === loadingNavigation else { return }
        loadingNavigation = nil
        isPageLoading = false
        let ns = error as NSError
        if (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
            || (ns.domain == "WebKitErrorDomain" && ns.code == 102) {
            return
        }
        loadError = ns.localizedDescription
        if provisional, let url = requestedMainFrameURL
            ?? (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? webView?.url {
            failedLoad = PageLoadFailure(url: url, error: ns)
            failedLoadSince = Date()
            addressText = url.absoluteString
            holdAddress = true
        }
        progress = 0
    }

    func noteTerminated() {
        guard !closed else { return }
        FloatingVideos.shared.returnVideo(self)
        faviconDocumentGeneration = UUID()
        securityDocument = nil
        clearCaptureIndicators()
        connectionSecurity = .none
        serverTrust = nil
        pageCrashed = true
        pageStops += 1
        pageDrawn = false
        loadError = "This page stopped responding"
        progress = 0
        loadingNavigation = nil
        isPageLoading = false
    }

    /// Policy for a navigation that has not yet been allowed into the view.
    func policy(for action: WKNavigationAction) -> NavigationPolicy {
        guard !closed, let url = action.request.url else { return .cancel }
        if action.targetFrame == nil {
            return displaced(url)
        }
        return policy(
            for: url,
            mainFrame: action.targetFrame?.isMainFrame != false,
            navigationType: action.navigationType,
            httpMethod: action.request.httpMethod
        )
    }

    /// Main-frame and subframe decision. A pinned tab or an essential opens a new tab only for
    /// a user-activated GET to another site, then cancels the load here. The open waits until
    /// after this returns, so the web view's policy handler runs first. Unsolicited navigations
    /// and POSTs stay. With no site anchor or no opener, the navigation stays.
    func policy(
        for url: URL,
        mainFrame isMainFrame: Bool,
        navigationType: WKNavigationType,
        httpMethod: String? = nil
    ) -> NavigationPolicy {
        guard !closed else { return .cancel }
        if isMainFrame, url == openedImageURL { return .allow }
        if let document = openHTMLDocument, url.isFileURL,
           url.host == document.url.host, url.path == document.url.path { return .allow }
        if !isMainFrame {
            return Self.isWebContent(url) || Self.isSrcdocFrame(url) ? .allow : .cancel
        }
        if let diverted = divertPinnedNavigation(to: url, navigationType: navigationType, httpMethod: httpMethod) {
            return diverted
        }
        return mainFrame(url)
    }

    /// Cancels a user-activated GET to another site. Nil when this tab should load it.
    /// One fresh gesture admits one open. Unload, reset, and close drop an open still queued.
    func divertPinnedNavigation(
        to url: URL,
        navigationType: WKNavigationType,
        httpMethod: String? = nil
    ) -> NavigationPolicy? {
        guard !closed, SessionTab.isCommittedWebURL(url) else { return nil }
        guard let anchor = pinnedNavigationSite?() else { return nil }
        let window = pinnedAdmissionWindow()
        let stamp = Self.freshGestureStamp(in: window)
        let trigger = Self.pinnedTrigger(
            navigationType: navigationType,
            httpMethod: httpMethod,
            hasFreshGesture: stamp != nil
        )
        guard PinnedNavigationRule.decide(current: anchor, destination: url, trigger: trigger) == .openInNewTab else {
            return nil
        }
        guard let open = onOpenOffSite else { return nil }
        if let window, let stamp {
            Self.consumeGesture(stamp, in: window)
        }
        let generation = pinnedOpenGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed, self.pinnedOpenGeneration == generation else { return }
            open(url)
        }
        return .cancel
    }

    /// POST is always `.post`. A link or form GET is `.userActivated` only with a fresh gesture.
    /// Back-forward, reload, and `.other` (script, timer, meta refresh) are `.unsolicited`.
    static func pinnedTrigger(
        navigationType: WKNavigationType,
        httpMethod: String?,
        hasFreshGesture: Bool
    ) -> PinnedNavigationTrigger {
        if httpMethod?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "POST" {
            return .post
        }
        switch navigationType {
        case .linkActivated, .formSubmitted, .formResubmitted:
            return hasFreshGesture ? .userActivated : .unsolicited
        case .backForward, .reload, .other:
            return .unsolicited
        @unknown default:
            return .unsolicited
        }
    }

    /// The window whose gesture can admit one off-site tab. Production is always the web view's window.
    private func pinnedAdmissionWindow() -> NSWindow? {
        #if DEBUG
        if TestHostIsolation.isXCTestHost, let substitute = pinnedGestureWindow?() {
            return substitute
        }
        #endif
        return webView?.window
    }

    private static func freshGestureStamp(in window: NSWindow?) -> TimeInterval? {
        guard let window, let stamp = PinnedActivation.stamp(in: window) else { return nil }
        gestureLock.lock()
        let used = admittedGestureStamp[ObjectIdentifier(window)]
        gestureLock.unlock()
        guard used != stamp else { return nil }
        return stamp
    }

    private static func consumeGesture(_ stamp: TimeInterval, in window: NSWindow) {
        gestureLock.lock()
        admittedGestureStamp[ObjectIdentifier(window)] = stamp
        gestureLock.unlock()
    }

    /// `target=_blank` and `window.open`. A committed web URL asks `onPopup` to open a tab
    /// in the same space. About blanks and a missing hook stay in this tab. External URLs confirm.
    @discardableResult
    func openPopup(_ action: WKNavigationAction, configuration: WKWebViewConfiguration? = nil) -> WKWebView? {
        guard !closed, let url = action.request.url else { return nil }
        // An agent's script click in the owner's tab never opens a tab or window (D26).
        if agentTouching {
            noteAgentEvent("popup_blocked")
            return nil
        }
        switch displaced(url) {
        case let .load(destination):
            if let onPopup, SessionTab.isCommittedWebURL(destination) {
                // An agent's tab records no history but keeps its opener, as sign-in popups need.
                if recordsHistory || agentHeld, let configuration, let onScriptPopup {
                    return onScriptPopup(destination, configuration)
                }
                onPopup(destination)
            } else {
                navigate(destination)
            }
        case let .confirmExternal(destination):
            if followsAgentRules {
                // Never left behind as an alert for the owner (mac-agent-bridge D8).
                noteAgentEvent("external_blocked: \(destination.scheme ?? "")")
            } else {
                externalURL = destination
            }
        case .allow, .cancel:
            break
        }
        return nil
    }

    /// WebKit owns the initial navigation; activation must not load a restore URL.
    func adoptPopup(configuration: WKWebViewConfiguration, opener: UUID, url: URL) -> WKWebView {
        precondition(runtime == nil && !closed)
        openerTabID = opener
        restoreArmed = true
        showingPage = true
        addressText = url.absoluteString
        holdAddress = true
        loadError = nil
        pageCrashed = false
        isPageLoading = true
        interactionCaptureDisabled = false
        interactionStateDirty = true
        let created = BrowserRuntime(session: self, rulesLoader: rulesLoader, webViewFactory: webViewFactory,
                                     popupConfiguration: configuration)
        runtime = created
        (created.webView as? RainWebView)?.linkDelegate = self
        created.warm()
        return created.webView
    }

    func closeScriptPopup() {
        guard openerTabID != nil else { return }
        onCloseScriptPopup?()
    }

    /// An idle session with this one's id, committed URL, rules loader, and web view factory,
    /// placed in `context`. Used when a caller-built session has to share the catalog's store.
    func replacingContext(_ context: BrowsingContext) -> BrowserSession {
        BrowserSession(
            id: id,
            committedURL: committedURL,
            browsingContext: context,
            rulesLoader: rulesLoader,
            webViewFactory: webViewFactory
        )
    }

    func enqueueLoad(_ url: URL) {
        navigate(url)
    }

    /// Saves `url` without navigating. The link context menu calls this once the shell installs it.
    func downloadLinkedFile(at url: URL, asksForDestination: Bool = false) {
        runtime?.downloadLinkedFile(at: url, asksForDestination: asksForDestination)
    }

    /// A preview in this page's browsing context. History stays off until Expand.
    func makePreviewSession() -> BrowserSession {
        let preview = BrowserSession(
            browsingContext: browsingContext,
            rulesLoader: rulesLoader,
            webViewFactory: webViewFactory
        )
        // A preview identifies itself as the session it opened from (Identify As).
        preview.userAgentOverride = userAgentOverride
        preview.suspendHistoryRecording()
        return preview
    }

    func suspendHistoryRecording() {
        recordsHistory = false
    }

    /// Later commits record. The preview's own commit, including one still in flight, does not.
    func beginHistoryRecording() {
        recordsHistory = true
        runtime?.suppressUnclaimedHistoryCommit()
    }

    func clearProtectionError() {
        guard !closed else { return }
        protectionError = nil
    }

    func noteProtectionFailure(_ error: Error) {
        guard !closed else { return }
        if error is CancellationError { return }
        Self.log.error("protection rules failed: \(String(describing: error), privacy: .public)")
        protectionError = Self.protectionFailure
    }

    private var isWorkspaceTab = false

    func enableTabInspection() {
        isWorkspaceTab = true
        if let webView { BrowserDevelopSettings.shared.registerTab(webView) }
    }

    /// The user agent this tab sends instead of Rain's own (Identify As, per session).
    var userAgentOverride: String? {
        didSet {
            guard userAgentOverride != oldValue, let runtime else { return }
            runtime.webView.customUserAgent = userAgentOverride
        }
    }

    private func ensureRuntime() -> BrowserRuntime? {
        guard !closed else { return nil }
        if let runtime { return runtime }
        // A fresh runtime has no live list containing the cleared history/forms.
        if interactionCaptureDisabled {
            interactionCaptureDisabled = false
            interactionStateDirty = true
        }
        let created = BrowserRuntime(session: self, rulesLoader: rulesLoader, webViewFactory: webViewFactory)
        runtime = created
        slept = nil
        pageDrawn = false
        if let userAgentOverride { created.webView.customUserAgent = userAgentOverride }
        if isWorkspaceTab { BrowserDevelopSettings.shared.registerTab(created.webView) }
        if let rain = created.webView as? RainWebView {
            rain.linkDelegate = self
        }
        return created
    }

    private func displaced(_ url: URL) -> NavigationPolicy {
        if Self.isWebContent(url) { return .load(url) }
        if Self.opensOutside(url) { return .confirmExternal(url) }
        return .cancel
    }

    private func mainFrame(_ url: URL) -> NavigationPolicy {
        if Self.isWebContent(url) {
            return runtime?.protectionReady == true ? .allow : .load(url)
        }
        if Self.opensOutside(url) { return .confirmExternal(url) }
        return .cancel
    }

    func openConfirmedExternal(_ url: URL) {
        NSWorkspace.shared.open(url)
        externalURL = nil
    }

    func clearPageFind() {
        findEpoch &+= 1
        let empty = PageFind()
        guard pageFind != empty else { return }
        pageFind = empty
    }

    func retainHTMLDocumentAuthorization(_ document: OpenHTMLDocument) {
        guard !closed else { return }
        openHTMLDocument = document
    }

    func loadHTMLDocument(_ document: OpenHTMLDocument) {
        guard !closed, let runtime = ensureRuntime() else { return }
        retainHTMLDocumentAuthorization(document)
        isShowingHTMLDocument = true
        clearCaptureIndicators()
        connectionSecurity = .none
        serverTrust = nil
        securityDocument = nil
        committedURL = nil
        restoreURL = nil
        onCommittedURLChange?(nil)
        restoreArmed = true
        addressText = document.url.absoluteString
        loadError = nil
        showingPage = true
        runtime.requestLoad(document.url)
    }

    private func navigate(_ url: URL, typedAddress: Bool = false,
                          cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
                          visit: BrowserLibraryStore.HistoryVisitContext? = nil) {
        guard !closed else { return }
        guard let runtime = ensureRuntime() else { return }
        clearPageFind()
        restoreArmed = true
        if !addressFocused {
            addressText = url.absoluteString
            holdAddress = true
        }
        loadError = nil
        pageCrashed = false
        runtime.requestLoad(url, typedAddress: typedAddress, cachePolicy: cachePolicy, visit: visit)
    }

    private func recordCommitted(_ url: URL?) {
        guard let url else { return }
        // Only the main-frame commit changes persistence eligibility. Keep the grant
        // until close/unload so history navigation can still return to its file.
        let isOpenedHTMLDocument = url.isFileURL && openHTMLDocument.map {
            url.host == $0.url.host && url.path == $0.url.path
        } == true
        guard isOpenedHTMLDocument || SessionTab.isCommittedWebURL(url) else { return }
        let wasShowingHTMLDocument = isShowingHTMLDocument
        isShowingHTMLDocument = isOpenedHTMLDocument
        let webURL = SessionTab.isCommittedWebURL(url) ? url : nil
        guard webURL != committedURL || wasShowingHTMLDocument != isShowingHTMLDocument else { return }
        committedURL = webURL
        onCommittedURLChange?(webURL)
    }

    private static func isDisplayablePage(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    static func isWebContent(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" { return true }
        return scheme == "about" && url.absoluteString.lowercased().hasPrefix("about:blank")
    }

    /// The address WebKit gives a frame built from its `srcdoc` attribute. Only a subframe can
    /// have it, and its content comes from the page that holds it.
    static func isSrcdocFrame(_ url: URL) -> Bool {
        url.absoluteString.lowercased() == "about:srcdoc"
    }

    /// Schemes that would leave the browser. `javascript`/`data`/`blob` stay cancelled.
    static func opensOutside(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        if isWebContent(url) { return false }
        let inert: Set<String> = ["javascript", "data", "blob", "about", "file"]
        return !inert.contains(scheme)
    }
}

/// Pin and essential activation. Recorded apart from `DownloadUserGesture`, which still
/// trusts a mouse-down for downloads. A pin trusts `leftMouseUp`, `otherMouseUp`, and `keyDown`.
/// The stamp is not consumed here; one open consumes it in `BrowserSession`.
enum PinnedActivation {
    private static let lock = NSLock()
    private static var installed = false
    private static var monitor: Any?
    private static var stamps: [ObjectIdentifier: TimeInterval] = [:]

    /// Local monitor for events `NSApp` delivers. `NSWindow.sendEvent` stays owned by
    /// `DownloadUserGesture`, so this does not wrap that swizzle.
    /// Call this from `BrowserRuntime` once a web view exists. Installing during session
    /// init breaks cookies in a nonpersistent store.
    static func install() {
        lock.lock()
        let already = installed
        installed = true
        lock.unlock()
        guard !already else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseUp, .otherMouseUp, .keyDown]
        ) { event in
            note(event, deliveredTo: event.window)
            return event
        }
    }

    /// The window's current pin gesture, if it is still inside one second. Does not consume it.
    static func stamp(in window: NSWindow?) -> TimeInterval? {
        guard let window else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let stamp = stamps[ObjectIdentifier(window)]
        lock.unlock()
        guard let stamp, now - stamp <= DownloadUserGesture.recentInterval else { return nil }
        return stamp
    }

    /// `leftMouseUp`, `otherMouseUp`, or `keyDown` delivered to `window`. Mouse-down is ignored.
    static func note(_ event: NSEvent, deliveredTo window: NSWindow?) {
        guard let window, qualifies(event) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let key = ObjectIdentifier(window)
        lock.lock()
        stamps[key] = now
        stamps = stamps.filter { now - $0.value <= DownloadUserGesture.recentInterval }
        lock.unlock()
    }

    private static func qualifies(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseUp, .otherMouseUp, .keyDown:
            return true
        default:
            return false
        }
    }
}

enum NavigationPolicy {
    case allow
    case cancel
    case load(URL)
    case confirmExternal(URL)
}

/// Presentation of a provisional main-frame failure. Only an untrusted certificate that WebKit
/// reported with its trust can be passed, with Visit Anyway (mac-certificate-warnings).
struct PageLoadFailure {
    /// The certificate a site showed, on the host that showed it (after redirects).
    struct Certificate {
        let trust: SecTrust
        let host: String
        let port: Int?
        let code: Int
    }

    let url: URL
    let title: String
    let certificate: Certificate?

    /// The host, with its port when the port isn't the scheme's default.
    var authority: String { Self.authority(host: url.host(), port: url.port, scheme: url.scheme) }

    var message: String {
        guard let certificate else { return "Rain can't open \(authority)." }
        let site = Self.authority(host: certificate.host, port: certificate.port, scheme: "https")
        let reason = switch certificate.code {
        case NSURLErrorServerCertificateHasBadDate: "its certificate is out of date"
        case NSURLErrorServerCertificateNotYetValid: "its certificate isn't valid yet"
        default: "this Mac doesn't trust its certificate"
        }
        return "Rain can't confirm that this is \(site): \(reason). "
            + "Someone could be pretending to be the site to see what you send, such as passwords."
    }

    private static let certificateCodes: Set<Int> = [
        NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
    ]

    init(url: URL, error: NSError) {
        self.url = url
        if error.domain == NSURLErrorDomain, Self.certificateCodes.contains(error.code),
           let value = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
           CFGetTypeID(value as CFTypeRef) == SecTrustGetTypeID(),
           let failing = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
           failing.scheme?.lowercased() == "https", let host = failing.host(), !host.isEmpty {
            certificate = Certificate(trust: value as! SecTrust, host: host, port: failing.port, code: error.code)
            title = "This connection isn't private"
            return
        }
        certificate = nil
        guard error.domain == NSURLErrorDomain else {
            title = "Can't open this page"
            return
        }
        switch error.code {
        case NSURLErrorNotConnectedToInternet:
            title = "You're not connected to the internet"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            title = "Can't find the server"
        case NSURLErrorTimedOut:
            title = "The connection timed out"
        case NSURLErrorNetworkConnectionLost:
            title = "The connection was lost"
        case NSURLErrorCannotConnectToHost:
            title = "Can't connect to the server"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired, NSURLErrorAppTransportSecurityRequiresSecureConnection:
            title = "Can't establish a secure connection"
        default:
            title = "Can't open this page"
        }
    }

    private static func authority(host: String?, port: Int?, scheme: String?) -> String {
        guard let host, !host.isEmpty else { return "this page" }
        let label = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let defaultPort = scheme?.lowercased() == "https" ? 443 : 80
        guard let port, port != defaultPort else { return label }
        return "\(label):\(port)"
    }
}
