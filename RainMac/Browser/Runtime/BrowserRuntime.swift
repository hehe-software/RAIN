// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// One tab's web view, navigation delegates, and content-rule attachment.
/// Closing is permanent for this instance. A SwiftUI remount does not close it.
@MainActor
final class BrowserRuntime: NSObject, WKNavigationDelegate, WKUIDelegate, LiveContentRulesApplying {
    typealias RulesLoader = @MainActor (_ retrying: Bool) async throws -> [WKContentRuleList]
    typealias WebViewFactory = @MainActor (WKWebViewConfiguration) -> WKWebView

    static let defaultRulesLoader: RulesLoader = { retrying in
        if retrying {
            return try await ProtectionGate.shared.retry()
        }
        return try await ProtectionGate.shared.load()
    }

    static let defaultWebViewFactory: WebViewFactory = { configuration in
        RainWebView(frame: .zero, configuration: configuration)
    }

    /// Every web view starts here. The test host never activates, so a detached or
    /// occluded page would suspend under WebKit's default and drop loads and timers.
    /// Production leaves the scheduling policy untouched.
    /// The agent answers this page's dialogs: an agent's tab nobody is looking at. One the
    /// owner shows in a window gets the owner's dialogs (mac-agent-bridge D15).
    private var agentAnswersDialogs: Bool {
        guard let session, session.agentHeld else { return false }
        guard let window = webViewBox?.window else { return true }
        return AgentStage.shared.isStage(window)
    }

    /// Why an agent's tab must not follow this navigation, as the event the agent is told,
    /// or nil to go on: downloads, and any address but the web's own (mac-agent-bridge D8).
    static func agentRefusal(for action: WKNavigationAction) -> String? {
        if action.shouldPerformDownload { return "download_blocked" }
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return nil }
        if ["http", "https", "about", "blob", "data"].contains(scheme) { return nil }
        return "external_blocked: \(scheme)"
    }

    /// Same registrable domain (or the same host, for addresses without one).
    static func sameSite(_ a: URL?, _ b: URL?) -> Bool {
        guard let left = a?.host?.lowercased(), let right = b?.host?.lowercased() else { return false }
        return PublicSuffix.registrableDomain(host: left) == PublicSuffix.registrableDomain(host: right)
    }

    static func makeWebViewConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        applyBrowserIdentity(to: configuration)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        #if DEBUG
        if TestHostIsolation.isXCTestHost {
            configuration.preferences.inactiveSchedulingPolicy = .none
        }
        #endif
        return configuration
    }

    private static func applyBrowserIdentity(to configuration: WKWebViewConfiguration) {
        let macOSMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let safariMajor = macOSMajor >= 26 ? macOSMajor : macOSMajor + 3
        configuration.applicationNameForUserAgent = "Version/\(safariMajor).0 Safari/605.1.15"
        #if DEBUG
        QABrowserIdentity.apply(to: configuration)
        #endif
    }

    /// Nil after `close()`. A script-message handler can retain this runtime until WebKit
    /// finishes removing it. Dropping the view here breaks that cycle so a named data store
    /// is not left in use.
    private var webViewBox: WKWebView?
    var webView: WKWebView {
        guard let webViewBox else {
            preconditionFailure("web view used after the runtime closed")
        }
        return webViewBox
    }
    private(set) var websiteDarkMode: WebsiteDarkModeController?
    private(set) var passwordPage: PasswordPageController?

    lazy var pageDialogs = PageDialogs(
        window: { [weak self] in
            guard let self, !self.hiddenRecovery else { return nil }
            return self.session?.pageDialogWindow ?? self.webViewBox?.window
        },
        shown: { [weak self] in
            guard let self else { return false }
            return self.session?.pageDialogWindow != nil
                ? self.session?.pageDialogVisible == true
                : self.webViewBox?.window != nil
        }
    )

    lazy var mediaPermissions = MediaCapturePermissions(
        dialogs: pageDialogs,
        profileID: session?.browsingContext.profileID ?? recoveryProfileID ?? BrowserProfile.personalID,
        isPrivate: session?.isPrivate ?? true
    )

    let rulesLoader: RulesLoader
    private(set) var protectionReady = false
    private(set) var isClosed = false
    /// Live rule swaps after the first attach. Does not include the initial attach.
    private(set) var contentRuleReplacementCount = 0
    /// Bumped on close so an in-flight rules fetch cannot apply after this instance ends.
    private(set) var lifetime = 0

    private weak var session: BrowserSession?
    /// Playlist recovery: the recovered item's origin profile, so its Shields apply while
    /// the hidden host loads with that profile's store. Nil on a session tab.
    private let recoveryProfileID: UUID?
    private var cachedRecoveryContext: BrowsingContext?
    /// The context Shields resolution and profile-scoped reloads see: the session's on a
    /// tab, the recovered item's profile in the hidden host. Recovery whose profile is
    /// gone arrives as Personal, the same fallback `SiteShields.resolved` has for nil.
    var shieldsOwnerContext: BrowsingContext? {
        if let session { return session.browsingContext }
        guard let recoveryProfileID else { return nil }
        if let cachedRecoveryContext { return cachedRecoveryContext }
        let context = BrowsingContext(mode: .normal, profileID: recoveryProfileID)
        cachedRecoveryContext = context
        return context
    }
    /// One owned rules task. Warm and navigation join it. Retry cancels and replaces it.
    private var rulesWork: Task<Void, Never>?
    /// Bumped when a new rules attempt starts and again on close.
    private var rulesGeneration = 0
    /// The suspended WebKit callback is owned here, independently of the shared rules fetch.
    private final class PopupPolicyAnswer {
        private var completion: ((Bool) -> Void)?
        init(_ completion: @escaping (Bool) -> Void) { self.completion = completion }
        func answer(_ ready: Bool) {
            let callback = completion
            completion = nil
            callback?(ready)
        }
    }
    #if DEBUG
    /// Counts WebKit's actual new-window callbacks, including rejected requests.
    private(set) var popupCreationRequestCount = 0
    var pendingPopupPolicyCount: Int { popupPolicyAnswers.count }
    #endif
    private var popupPolicyAnswers: [UUID: PopupPolicyAnswer] = [:]
    /// WebKit's main-frame decision, held while the next document's scripts install. It is
    /// answered once: by that install, or `.cancel` by a Stop that lands first.
    private final class HeldMainFramePolicy {
        let preferences: WKWebpagePreferences
        private var handler: ((WKNavigationActionPolicy, WKWebpagePreferences) -> Void)?
        init(preferences: WKWebpagePreferences,
             _ handler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
            self.preferences = preferences
            self.handler = handler
        }
        var isAnswered: Bool { handler == nil }
        func answer(_ policy: WKNavigationActionPolicy, _ preferences: WKWebpagePreferences) {
            let callback = handler
            handler = nil
            callback?(policy, preferences)
        }
    }
    private var heldMainFramePolicies: [HeldMainFramePolicy] = []
    /// The generation of the main-frame navigation Rain held and allowed that WebKit hasn't yet
    /// reported started (bound) or committed. Only this one is Stop's to undo. A server redirect's
    /// hop stays here until it commits, though it binds on the redirect: WebKit may have moved the
    /// hop to another web process, where a Stop gets no failure callback.
    private var unstartedMainFrameGeneration: UInt?
    #if DEBUG
    /// Test seams (connect-with-rain-ios 3.49): the first runs before Rain answers a held
    /// main-frame decision, the second right after it answers one `.allow`.
    static var heldPolicyGateForTesting: (@MainActor () async -> Void)?
    static var didAllowHeldPolicyForTesting: (@MainActor () -> Void)?
    /// Runs right after a server redirect's hop binds to the navigation in flight.
    static var didBindRedirectForTesting: (@MainActor () -> Void)?
    #endif
    private var popupRetryURL: URL?
    private var interactionRestoreFallback: URL?
    private var interactionRestoreNavigation: WKNavigation?
    private var pendingInteractionState: Data?
    private var pendingLoad: URL?
    private var pendingCachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy
    private var rulesFailed = false
    /// Lists currently installed on this view, in generation order.
    private var attachedLists: [WKContentRuleList] = []
    /// A refresh that arrived before the first attach. Installed before the pending navigation.
    private var queuedReplacement: [WKContentRuleList]?
    private var observations: [NSKeyValueObservation] = []
    /// Current provisional navigation. Nil callbacks are their own generation and never match a real `WKNavigation`.
    private var historyIdentity: HistoryIdentity = .none
    /// How the next requested load came (`mac-address-suggestions` D2): set by `requestLoad`,
    /// moved to `nextMainFrameVisit` when it loads, decided at main-frame policy time into
    /// `provisionalVisit`, and bound to the navigation when it starts.
    private var pendingLoadVisit: BrowserLibraryStore.HistoryVisitContext?
    private var nextMainFrameVisit: (url: URL, context: BrowserLibraryStore.HistoryVisitContext)?
    /// What the main-frame decision in progress took from `nextMainFrameVisit`.
    private var decidingVisit: BrowserLibraryStore.HistoryVisitContext?
    private var provisionalVisit: BrowserLibraryStore.HistoryVisitContext?
    private var historyVisitContext: BrowserLibraryStore.HistoryVisitContext?
    private var historyVisitClaimed = false
    /// Retained after finish for bounded late title KVO. A new provisional navigation pauses publication;
    /// its commit replaces the visit. Failure, termination, and close invalidate it.
    private var historyVisit: HistoryVisit?
    private var historyTitleBeforeNavigation: String?
    private var historyURLBeforeNavigation: URL?
    private struct HistoryVisit {
        let id: UUID
        let url: URL
        let identity: HistoryIdentity
        var previousTitle: String?
        var publishedTitle: String?
        var kvoPublishesRemaining = 3
        var finishedAt: Date?
    }
    /// The preview navigation still in flight when recording turns on. Only that commit is dropped.
    private var suppressedHistoryNavigation: ObjectIdentifier?
    #if DEBUG
    private var mediaRecorder: MediaObservation.Recorder?
    #endif

    /// Resolved for the current main-frame host. Defaults until the first allowed navigation.
    private(set) var shields: SiteShieldSettings = .defaults(for: "")
    private(set) var isBlockingEnabled = true
    /// Scalar display values survive teardown without retaining document identities or URLs.
    private struct ClosedBlockCounts {
        let requests: Int
        let cosmetics: Int
        let scriptlets: Int
        let observedLoads: Int
    }
    private var closedBlockCounts: ClosedBlockCounts?

    var blockedRequestCount: Int { closedBlockCounts?.requests ?? currentMainDocumentForTesting?.blockedQueryCount ?? 0 }
    var cosmeticHits: Int { closedBlockCounts?.cosmetics ?? currentMainDocumentForTesting?.cosmeticHits ?? 0 }
    var blockedRequestEpoch: UInt {
        if isMainFrameProvisional || adoptionBarrier != nil { return pendingIdentity?.epoch ?? 0 }
        return currentMainDocumentForTesting?.epoch ?? 0
    }
    var documentID: UInt {
        if isMainFrameProvisional || adoptionBarrier != nil { return pendingIdentity?.documentID ?? 0 }
        return currentMainDocumentForTesting?.documentID ?? 0
    }
    var injectedScriptletCount: Int {
        if let closedBlockCounts { return closedBlockCounts.scriptlets }
        guard let main = currentMainDocumentForTesting else { return 0 }
        return ShieldArithmetic.saturatingAdd(main.mainFrameScriptlets, main.subframeScriptlets)
    }
    var blockedOnThisPage: Int {
        Self.pageBlockTotal(requests: blockedRequestCount, cosmetics: cosmeticHits)
    }
    var observedBlockedLoadCount: Int { closedBlockCounts?.observedLoads ?? currentMainDocumentForTesting?.blockedLoadURLs.count ?? 0 }

    static func pageBlockTotal(requests: Int, cosmetics: Int) -> Int {
        ShieldArithmetic.saturatingAdd(requests, cosmetics)
    }
    /// Set for a main-frame load until it commits or fails. A fragment change leaves it false.
    private(set) var isMainFrameProvisional = false
    private var provisionalMainFrameURL: URL?
    /// Last committed main-frame URL. Fragment checks use this when WebKit has already
    /// updated `webView.url` to the new fragment before policy runs.
    private(set) var committedMainFrameURL: URL?
    var hasCommittedWebPage: Bool {
        committedMainFrameURL.map(SessionTab.isCommittedWebURL) == true
    }
    /// Page chrome includes local documents, while persistence and site actions
    /// continue to use the narrower web-page predicate above. Rain's native start
    /// page and about:blank are ineligible.
    var hasCommittedDocument: Bool {
        guard let url = committedMainFrameURL else { return false }
        return SessionTab.isCommittedWebURL(url) || url.isFileURL
    }
    /// False for a private tab. The in-memory count still updates.
    private let persistsBlockCounts: Bool
    /// Captured at creation. A released session does not make a private tab log.
    private let createdPrivate: Bool
    /// Built for an agent's tab: `.none` scheduling, no AutoFill (mac-agent-bridge D5).
    /// False once the agent hands the tab to the owner (D21).
    private(set) var agentConfigured: Bool
    /// The agent handed this live page to the owner: the document it left still has the
    /// guards, and the creation-time settings stay until the tab next sleeps (D21).
    private(set) var handedFromAgent = false
    /// Recovery host. No session, no history, no UI. Rules must be attached before the first load.
    private let hiddenRecovery: Bool
    private var registry = DocumentRegistry()
    private var pendingIdentity: (epoch: UInt, documentID: UInt)?
    private var waitingChildren: [HelloWaiter] = []
    private var barrierWaiters: [HelloWaiter] = []
    private var adoptionBarrier: (generation: UInt, timer: Task<Void, Never>)?
    private var rulesSuspensionPending = false
    private let handlers = BrowserMessageHandlers()
    /// Lists to put back when Shields are on. Kept while a per-site row has Shields off.
    private var enabledRuleLists: [WKContentRuleList] = []
    private var rulesSuspended = false
    /// Committed protection, kept while a provisional main-frame load is in flight.
    private var committedProtection: ProtectionSnapshot?
    private var provisionalArmed = false
    private var provisionalNavigationID: ObjectIdentifier?
    /// A response Rain answered `.download`, until WebKit hands over the transfer (mac-download-start).
    /// A navigation decision answered once, by whichever path gets there first.
    private final class HeldDecision {
        private var answer: (() -> Void)?
        init(_ answer: @escaping () -> Void) { self.answer = answer }
        func settle() {
            let answer = answer
            self.answer = nil
            answer?()
        }
    }

    private final class ResponseConversion {
        let url: URL
        let isMainFrame: Bool
        /// The main-frame generation the response belonged to, when it was armed.
        let generation: UInt?
        let protection: DownloadProtection
        /// The request was a GET, so fetching the address again asks for the same file.
        let refetchable: Bool
        var delivered = false
        var fellBack = false
        /// Stop pressed before WebKit handed it over: Rain doesn't fetch it itself.
        var abandoned = false
        init(url: URL, isMainFrame: Bool, generation: UInt?, protection: DownloadProtection, refetchable: Bool) {
            self.url = url
            self.isMainFrame = isMainFrame
            self.generation = generation
            self.protection = protection
            self.refetchable = refetchable
        }
    }
    // Weak response keys avoid retaining completed or cancelled download policies.
    private let responseConversions = NSMapTable<WKNavigationResponse, ResponseConversion>.weakToStrongObjects()
    /// HTTP methods of recent navigation actions in any frame, redirect hops included, by
    /// address: a response knows whether fetching its address again asks for the same file.
    private var recentRequestMethods: [(key: String, method: String)] = []
    /// Addresses Rain fetched itself after their conversion stalled. A late conversion for one
    /// WebKit no longer matches to its response is still cancelled (one click, one file).
    private var fellBackAddresses: Set<String> = []
    #if DEBUG
    /// Test seam (mac-download-start): conversions WebKit delivers are held, as if parked,
    /// until `releaseHeldConversionsForTesting`.
    static var holdResponseConversionsForTesting = false
    private var heldConversions: [(WKNavigationResponse, WKDownload)] = []
    #endif
    private var provisionalGeneration: UInt = 0
    private var boundGeneration: UInt = 0
    /// The main-frame navigation WebKit last reported started, and the main-frame decisions that
    /// went on (`continueDecidePolicy`, the hidden host's) since it started or a redirect hop bound:
    /// a server redirect's hop binds to that navigation only when its own decision is the one since.
    /// A decision parked across a start (a link preview's hold, a popup waiting for its rules)
    /// counts when it goes on, so it can't lend the hop its generation.
    private var startedNavigationID: ObjectIdentifier?
    private var mainFrameDecisionsSinceStart = 0
    private var expectMainFrameBind = false
    private var scriptInstallTicket: UInt = 0
    /// The committed document was built before an engine existed. Publication reloads it.
    /// Cleared only when a protected document commits, so a failed reload is tried again.
    private var documentBuiltWithoutEngine = false
    /// Generation whose scripts should clear recovery when that document commits.
    private var recoveryClearGeneration: UInt = 0
    private var reloadWhenEngineReady = false
    private var engineReadyToken: UUID?
    /// The pending `requestLoad` is an address the user typed and submitted.
    /// Session restore, a pinned-tab reset, reopening a closed tab, and every other programmatic load leave this false.
    private var pendingLoadTrustsDownload = false
    /// Consumed by the next main-frame action or response for that typed address.
    private var userStartedNextMainFrame = false
    /// The main-frame navigation in flight was a typed address, or a link activation
    /// while this window had a real click, Return, or Space within the last second.
    private var mainFrameDownloadTrusted = false

    private let usesPopupConfiguration: Bool

    init(session: BrowserSession, rulesLoader: @escaping RulesLoader, webViewFactory: @escaping WebViewFactory,
         popupConfiguration: WKWebViewConfiguration? = nil) {
        let configuration = popupConfiguration ?? Self.makeWebViewConfiguration()
        usesPopupConfiguration = popupConfiguration != nil
        if popupConfiguration != nil {
            Self.applyBrowserIdentity(to: configuration)
            // The opener's handlers must never be shared with the new runtime.
            configuration.userContentController = WKUserContentController()
            assert(configuration.websiteDataStore === session.browsingContext.websiteDataStore)
        } else {
            configuration.websiteDataStore = session.browsingContext.websiteDataStore
        }
        configuration.mediaTypesRequiringUserActionForPlayback = BrowserAutoplaySettings.shared.allowSound ? [] : .audio
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        configuration.preferences.isElementFullscreenEnabled = true
        #if DEBUG
        if MediaTestMode.isEnabled {
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.userContentController.addUserScript(MediaTestMode.userScript)
        }
        let recorder: MediaObservation.Recorder? = session.isPrivate ? nil : MediaObservation.makeIfEnabled()
        recorder?.install(into: configuration)
        #endif
        if session.agentHeld {
            // Nobody watches an agent's page: keep its timers alive while hidden, play nothing
            // by itself and never take the screen (mac-agent-bridge D5). An agent's click is a
            // real gesture, so the page APIs that a gesture unlocks and that would put system
            // UI in front of the owner are stubbed in the page (D15, best effort).
            configuration.preferences.inactiveSchedulingPolicy = .none
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.preferences.isElementFullscreenEnabled = false
            configuration.allowsAirPlayForMediaPlayback = false
            configuration.userContentController.addUserScript(WKUserScript(
                source: AgentPageScripts.guards, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
            ))
        }
        let created = webViewFactory(configuration)
        created.allowsBackForwardNavigationGestures = true
        if session.agentHeld {
            created.setAllMediaPlaybackSuspended(true, completionHandler: nil)
            // Shown in the owner's window, the page is the owner's to hear and answer: media
            // play, and a dialog held for the agent is cancelled. Hidden again, media pause.
            (created as? RainWebView)?.onWindowChange = { [weak session, weak created] window in
                guard let session, let created, session.agentHeld else { return }
                let watched = window != nil && !AgentStage.shared.isStage(window)
                created.setAllMediaPlaybackSuspended(!watched, completionHandler: nil)
                if watched, session.answerAgentDialog(accept: false, text: nil) {
                    session.noteAgentEvent("dialog_cancelled: the owner opened the tab")
                }
            }
        }
        self.session = session
        self.recoveryProfileID = nil
        self.rulesLoader = rulesLoader
        self.webViewBox = created
        self.createdPrivate = session.isPrivate
        self.agentConfigured = session.agentHeld
        self.persistsBlockCounts = !session.isPrivate
        self.hiddenRecovery = false
        #if DEBUG
        self.mediaRecorder = recorder
        #endif
        super.init()
        DownloadUserGesture.install()
        PinnedActivation.install()
        created.navigationDelegate = self
        created.uiDelegate = self
        handlers.page = self
        handlers.mediaPage = self
        engineReadyToken = EngineStore.shared.addReadyListener { [weak self] in
            self?.engineBecameReady()
        }
        SiteShields.register(self)
        BrowserScripts.install(on: created.configuration.userContentController, handlers: handlers)
        // No AutoFill, save offers or suggestions in an agent's tab (mac-agent-bridge D5).
        if !session.agentHeld {
            installPasswordPage(on: created, session: session, scripts: false)
            Self.endTouchWhenShown(created, session: session)
        }
        websiteDarkMode = WebsiteDarkModeController(runtime: self)
        if let passwordPage {
            BrowserScripts.installPasswords(on: created.configuration.userContentController, handler: passwordPage)
        }
        BrowserScripts.installFormEdits(on: created.configuration.userContentController, handler: FormEditsHandler(session: session))
        if let test = session.agentTest {
            // What the page logs, throws and fetches, from every frame (mac-agent-bridge D33).
            let controller = created.configuration.userContentController
            controller.add(test, contentWorld: .page, name: AgentTestPage.handlerName)
            controller.addUserScript(WKUserScript(source: AgentTestPage.shim, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
            websiteDarkMode?.close()
            websiteDarkMode = nil
        }
        LiveContentRules.shared.add(self)
        #if DEBUG
        recorder?.attach(created)
        #endif
        watch(created)
    }

    /// Offscreen recovery. History, session state, and UI stay disconnected.
    /// Shields handlers are live. The MediaSource stub stays across script rebuilds.
    /// `profileID` is the recovered item's origin profile: Shields resolve against its
    /// rows, and only that profile's Shields changes reload this host.
    init(hidden dataStore: WKWebsiteDataStore, profileID: UUID, rulesLoader: @escaping RulesLoader, webViewFactory: @escaping WebViewFactory) {
        let configuration = Self.makeWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.preferences.isElementFullscreenEnabled = false
        let created = webViewFactory(configuration)
        created.allowsBackForwardNavigationGestures = false
        self.session = nil
        self.recoveryProfileID = profileID
        self.rulesLoader = rulesLoader
        self.webViewBox = created
        self.createdPrivate = true
        self.agentConfigured = false
        self.persistsBlockCounts = false
        self.hiddenRecovery = true
        self.usesPopupConfiguration = false
        #if DEBUG
        self.mediaRecorder = nil
        #endif
        super.init()
        created.navigationDelegate = self
        created.uiDelegate = self
        handlers.page = self
        handlers.mediaPage = self
        engineReadyToken = EngineStore.shared.addReadyListener { [weak self] in
            self?.engineBecameReady()
        }
        SiteShields.register(self)
        BrowserScripts.install(on: created.configuration.userContentController, handlers: handlers)
        BrowserScripts.installResolverStub(on: created.configuration.userContentController)
        LiveContentRules.shared.add(self)
        watch(created)
    }

    /// Idempotent. Cancels this runtime's rules task only. Shared protection install keeps running.
    func close() {
        guard !isClosed else { return }
        // Capture before clearing the registry or answering pending callbacks. A closed
        // runtime must retain its final counts even when late engine work resumes.
        closedBlockCounts = ClosedBlockCounts(
            requests: blockedRequestCount,
            cosmetics: cosmeticHits,
            scriptlets: injectedScriptletCount,
            observedLoads: observedBlockedLoadCount
        )
        isClosed = true
        websiteDarkMode?.close()
        websiteDarkMode = nil
        passwordPage?.close()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "rainPasswords", contentWorld: BrowserScripts.passwordsWorld)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: FormEditsHandler.name, contentWorld: BrowserScripts.formEditsWorld)
        passwordPage = nil
        cancelPopupPolicies()
        popupRetryURL = nil
        cancelHeldMainFramePolicies()
        unstartedMainFrameGeneration = nil
        #if DEBUG
        heldConversions.forEach { $0.1.cancel(nil) }
        heldConversions.removeAll()
        #endif
        pageDialogs.close()
        webView.setCameraCaptureState(.none, completionHandler: nil)
        webView.setMicrophoneCaptureState(.none, completionHandler: nil)
        session?.clearCaptureIndicators()
        failHellos("closed")
        disarmBarrier()
        handlers.request.failPending("closed")
        registry.removeAll()
        session?.sidebarMedia.reset()
        handlers.gate.cancelWaits()
        clearProvisionalNavigation()
        committedProtection = nil
        provisionalArmed = false
        committedMainFrameURL = nil
        if let engineReadyToken {
            EngineStore.shared.removeReadyListener(engineReadyToken)
            self.engineReadyToken = nil
        }
        SiteShields.unregister(self)
        BrowserScripts.removeHandlers(from: webView.configuration.userContentController)
        LiveContentRules.shared.remove(self)
        lifetime += 1
        rulesGeneration += 1
        resetHistoryNavigation()
        rulesWork?.cancel()
        rulesWork = nil
        pendingLoad = nil
        pendingLoadTrustsDownload = false
        userStartedNextMainFrame = false
        mainFrameDownloadTrusted = false
        for observation in observations {
            observation.invalidate()
        }
        observations.removeAll()
        #if DEBUG
        mediaRecorder?.teardown()
        mediaRecorder = nil
        #endif
        disconnectWebView()
    }

    private func cancelPopupPolicies() {
        let answers = Array(popupPolicyAnswers.values)
        popupPolicyAnswers.removeAll()
        for answer in answers { answer.answer(false) }
    }

    /// A newer navigation supersedes both the retry URL and WebKit's held request.
    func discardPopupRetry() {
        popupRetryURL = nil
        cancelPopupPolicies()
    }

    /// The owner showing their tab ends an agent's touch window on it (D26): what the owner
    /// does there afterwards is theirs, even once they switch away.
    private static func endTouchWhenShown(_ view: WKWebView, session: BrowserSession) {
        (view as? RainWebView)?.onWindowChange = { [weak session] window in
            guard let window, !AgentStage.shared.isStage(window) else { return }
            session?.agentTouch = nil
        }
    }

    private func installPasswordPage(on created: WKWebView, session: BrowserSession, scripts: Bool) {
        let passwords = PasswordPageController(webView: created, isPrivate: session.isPrivate)
        passwordPage = passwords
        passwords.onSensitivity = { [weak session] sensitive in session?.setSensitive(sensitive, for: .password) }
        passwords.onSecretWrite = { [weak session] in session?.holdInteractionCapture() }
        passwords.onIndicator = { [weak self, weak passwords] in
            guard let self, let passwords, let owner = self.webViewBox?.window?.windowController as? BrowserWindowController else { return }
            owner.refreshPasswordIndicator(controller: passwords)
        }
        passwords.onPrompt = { [weak self, weak passwords] model in
            guard let self, let passwords, self.session?.agentTouching != true,
                  let owner = self.webViewBox?.window?.windowController as? BrowserWindowController else { return }
            owner.presentPasswordPrompt(model, controller: passwords)
        }
        passwords.onSuggestions = { [weak self, weak passwords] in
            guard let self, let passwords, self.session?.agentTouching != true,
                  let owner = self.webViewBox?.window?.windowController as? BrowserWindowController else { return }
            owner.presentPasswordSuggestions(controller: passwords)
        }
        passwords.onSaved = { [weak self] in
            (self?.webViewBox?.window?.windowController as? BrowserWindowController)?.presentPasswordSaved()
        }
        if scripts { BrowserScripts.installPasswords(on: created.configuration.userContentController, handler: passwords) }
    }

    /// The agent handed this tab to the owner (mac-agent-bridge D21). The live page stays,
    /// with whatever the agent left in it; what an agent's tab lacks comes back as far as a
    /// running page allows: media play, the guards leave every later document, and
    /// password AutoFill is on from the next one.
    func handToOwner() {
        guard agentConfigured, !isClosed, let session, let view = webViewBox else { return }
        agentConfigured = false
        handedFromAgent = true
        Self.endTouchWhenShown(view, session: session)
        view.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        let controller = view.configuration.userContentController
        let kept = controller.userScripts.filter { $0.source != AgentPageScripts.guards }
        if kept.count != controller.userScripts.count {
            controller.removeAllUserScripts()
            kept.forEach(controller.addUserScript)
        }
        if passwordPage == nil, !session.isPrivate {
            installPasswordPage(on: view, session: session, scripts: true)
            // The page the agent left gets AutoFill too: the script a new document runs at
            // its end, run once now in the main frame (its frames get it when they reload).
            view.evaluateJavaScript(BrowserScripts.rawSource(named: "login-forms"), in: nil, in: BrowserScripts.passwordsWorld, completionHandler: nil)
        }
    }

    /// Public teardown. Dropping the last reference deallocates the web view, which closes its page.
    /// Callers already wait for that release before removing a named data store.
    private func disconnectWebView() {
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        if let rain = webView as? RainWebView {
            rain.releaseLinkHandler()
        }
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.removeAllScriptMessageHandlers()
        webViewBox = nil
    }

    /// Test seam. Drops the session so a completion can run after the session is gone.
    func detachSessionForTesting() {
        session = nil
    }

    /// Starts the single warm fetch when this runtime has not fetched yet.
    /// An in-flight warm is left alone so a following navigation can join it.
    func warm() {
        beginRules(retrying: false)
    }

    /// Fetches again with `retrying: true`, then loads the URL that failed to start.
    func retryRules() {
        guard !isClosed else { return }
        protectionReady = false
        rulesFailed = false
        beginRules(retrying: true)
    }

    /// `typedAddress` is true only for an address the user typed and submitted.
    /// Reload, restore, and other programmatic loads pass false and do not authorize a download.
    func requestLoad(_ url: URL, typedAddress: Bool = false,
                     cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
                     interactionState: Data? = nil,
                     visit: BrowserLibraryStore.HistoryVisitContext? = nil) {
        guard !isClosed else { return }
        pendingLoadVisit = visit
        pendingInteractionState = interactionState
        interactionRestoreNavigation = nil
        interactionRestoreFallback = nil
        discardPopupRetry()
        session?.noteRequestedLoad(url)
        pendingLoad = url
        pendingCachePolicy = cachePolicy
        pendingLoadTrustsDownload = typedAddress
        webView.stopLoading()
        if protectionReady {
            loadPending()
            return
        }
        // A failed warm stays failed until retryRules. Do not hit the network again.
        guard !rulesFailed else { return }
        beginRules(retrying: false)
    }

    func requestInteractionRestore(_ data: Data, fallbackURL: URL) {
        requestLoad(fallbackURL, interactionState: data, visit: .init(kind: .restore))
    }

    func discardPendingInteractionState() {
        // Stop/Clear can arrive while protection rules still hold the restore URL.
        if pendingInteractionState != nil { pendingLoad = nil }
        pendingInteractionState = nil
        interactionRestoreNavigation = nil
        interactionRestoreFallback = nil
    }

    /// Waits for a non-empty rule baseline, then navigates. A throw or an empty list does not load.
    @discardableResult
    func loadWhenProtected(_ url: URL) async -> Bool {
        guard hiddenRecovery, !isClosed else { return false }
        guard Self.isHiddenWebURL(url) else { return false }
        pendingLoad = url
        pendingCachePolicy = .useProtocolCachePolicy
        if !protectionReady {
            guard !rulesFailed else {
                pendingLoad = nil
                return false
            }
            beginRules(retrying: false)
            await rulesWork?.value
        }
        guard !isClosed, protectionReady, !enabledRuleLists.isEmpty else {
            pendingLoad = nil
            rulesFailed = true
            protectionReady = false
            return false
        }
        if pendingLoad != nil {
            loadPending()
        }
        return true
    }

    static func fetch(_ loader: @escaping RulesLoader, retrying: Bool) async -> Result<[WKContentRuleList], Error> {
        do {
            return .success(try await loader(retrying))
        } catch {
            return .failure(error)
        }
    }

    /// Schedules the one owned task. The loader closure is captured up front so the task
    /// does not retain this runtime, and it is invoked only if this task is still active
    /// on its first turn. Close and retry cancel that task; they do not cancel a shared install.
    private func beginRules(retrying: Bool) {
        guard !isClosed, !protectionReady else { return }
        if !retrying {
            if rulesFailed { return }
            if rulesWork != nil { return }
        }
        rulesGeneration += 1
        let generation = rulesGeneration
        let loader = rulesLoader
        rulesWork?.cancel()
        rulesWork = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let outcome = await Self.fetch(loader, retrying: retrying)
            guard !Task.isCancelled, let self, !self.isClosed, self.rulesGeneration == generation else { return }
            self.apply(outcome, generation: generation)
        }
    }

    private func apply(_ outcome: Result<[WKContentRuleList], Error>, generation: Int) {
        guard !isClosed, rulesGeneration == generation else { return }
        rulesWork = nil
        switch outcome {
        case .failure(let error):
            if error is CancellationError { return }
            rulesFailed = true
            protectionReady = false
            if hiddenRecovery {
                pendingLoad = nil
                return
            }
            // A rejected popup request cannot be resumed by WebKit. Retry uses its URL
            // as GET, including after POST; never replay a submitted body automatically.
            if let popupRetryURL { pendingLoad = popupRetryURL }
            popupRetryURL = nil
            cancelPopupPolicies()
            session?.noteProtectionFailure(error)
            session?.showingPage = false
        case .success(let rules):
            guard !isClosed, rulesGeneration == generation else { return }
            if hiddenRecovery, completeGeneration(fallback: rules).isEmpty {
                rulesFailed = true
                protectionReady = false
                pendingLoad = nil
                return
            }
            popupRetryURL = nil
            attach(rules)
            rulesFailed = false
            session?.clearProtectionError()
            guard !isClosed, rulesGeneration == generation else { return }
            loadPending()
        }
    }

    private func loadPending() {
        guard !isClosed, protectionReady, let url = pendingLoad else { return }
        pendingLoad = nil
        let cachePolicy = pendingCachePolicy
        pendingCachePolicy = .useProtocolCachePolicy
        let typedAddress = pendingLoadTrustsDownload
        pendingLoadTrustsDownload = false
        nextMainFrameVisit = pendingLoadVisit.map { (url: url, context: $0) }
        pendingLoadVisit = nil
        userStartedNextMainFrame = typedAddress
        if !typedAddress {
            mainFrameDownloadTrusted = false
        }
        session?.showingPage = true
        if let data = pendingInteractionState {
            pendingInteractionState = nil
            applyStoredShields(for: url)
            installResolved(enabledRuleLists, recordReplacement: false)
            interactionRestoreFallback = url
            webView.interactionState = data
            // WebKit silently ignores unrecognized bytes. The public list is populated
            // synchronously on acceptance; no timers or unbounded waits are required.
            if webView.backForwardList.currentItem?.url == url {
                session?.sync(from: webView)
                return
            }
            interactionRestoreNavigation = nil
            interactionRestoreFallback = nil
            webView.stopLoading()
        }
        if let document = session?.openHTMLDocument, url == document.url {
            webView.loadFileURL(url, allowingReadAccessTo: url)
        } else {
            webView.load(URLRequest(url: url, cachePolicy: cachePolicy))
        }
    }

    private func attach(_ rules: [WKContentRuleList]) {
        let chosen = queuedReplacement ?? LiveContentRules.shared.publishedLists ?? rules
        queuedReplacement = nil
        installResolved(completeGeneration(fallback: chosen), recordReplacement: false)
        protectionReady = true
    }

    /// Swaps lists on a page that is already loading or showing. Does not stop that load.
    /// A tab that is still fetching its first rules keeps the generation and installs it before navigating.
    /// The page selects standard or aggressive from its own settings. It does not install `lists` as a global subset.
    func replaceContentRules(_ lists: [WKContentRuleList]) {
        guard !isClosed else { return }
        let generation = completeGeneration(fallback: lists)
        if !protectionReady {
            queuedReplacement = generation
            return
        }
        installResolved(generation, recordReplacement: true)
    }

    /// Store lists win when the store has a generation. An empty store keeps the lists this call was given.
    private func completeGeneration(fallback: [WKContentRuleList]) -> [WKContentRuleList] {
        let stored = RuleListStore.shared.lists
        return stored.isEmpty ? fallback : stored
    }

    /// Remembers the generation, then installs the lists this site's settings select.
    /// Shields off keeps the generation and leaves the page without content rules.
    private func installResolved(_ lists: [WKContentRuleList], recordReplacement: Bool) {
        enabledRuleLists = lists
        if !shields.shieldsEnabled {
            suspendContentRules()
            if recordReplacement {
                contentRuleReplacementCount += 1
            }
            return
        }
        rulesSuspended = false
        applyInstalledLists(listsWhileShieldsOn(), recordReplacement: recordReplacement)
    }

    /// Adds identifiers the page does not have yet, then removes identifiers the new generation dropped.
    /// Lookup returns a new object for an identifier already on the page. Removing that previous
    /// object drops the identifier, so an unchanged list stays attached.
    private func applyInstalledLists(_ lists: [WKContentRuleList], recordReplacement: Bool) {
        let controller = webView.configuration.userContentController
        let incomingIDs = Set(lists.map(\.identifier))
        var attachedByID: [String: WKContentRuleList] = [:]
        for list in attachedLists {
            attachedByID[list.identifier] = list
        }
        for list in lists where attachedByID[list.identifier] == nil {
            controller.add(list)
            attachedByID[list.identifier] = list
        }
        for list in attachedLists where !incomingIDs.contains(list.identifier) {
            controller.remove(list)
        }
        attachedLists = lists.map { attachedByID[$0.identifier] ?? $0 }
        if recordReplacement {
            contentRuleReplacementCount += 1
        }
    }

    /// Drops the page's lists without forgetting them. Does not call `RuleListStore.apply`,
    /// which would remove every list and re-add from a store tests often leave empty.
    private func suspendContentRules() {
        rulesSuspended = true
        guard !attachedLists.isEmpty else { return }
        webView.configuration.userContentController.removeAllContentRuleLists()
        attachedLists = []
    }

    /// Puts the remembered lists back when their identifiers are not already attached.
    private func restoreContentRulesIfNeeded() {
        rulesSuspended = false
        let lists = listsWhileShieldsOn()
        guard lists.map(\.identifier) != attachedLists.map(\.identifier) else { return }
        applyInstalledLists(lists, recordReplacement: false)
    }

    /// Per-site ads level uses the shared store's standard and aggressive split when that store
    /// has lists. An empty store keeps the lists this runtime was given.
    private func listsWhileShieldsOn() -> [WKContentRuleList] {
        let store = RuleListStore.shared
        guard !store.lists.isEmpty else { return enabledRuleLists }
        if shields.adsLevel == .aggressive {
            let combined = store.standardLists + store.aggressiveLists
            return combined.isEmpty ? enabledRuleLists : combined
        }
        return store.standardLists.isEmpty ? enabledRuleLists : store.standardLists
    }

    /// The lists this tab would apply for the current site. Shields off needs none.
    /// Shields on with an empty list means the rules could not be attached.
    func readerContentRules() -> ReaderContentRules {
        guard shields.shieldsEnabled else {
            return ReaderContentRules(lists: [], requiresRules: false)
        }
        return ReaderContentRules(lists: listsWhileShieldsOn(), requiresRules: true)
    }

    private func watch(_ webView: WKWebView) {
        observations = [
            observe(webView, \.estimatedProgress),
            webView.observe(\.isLoading, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isClosed else { return }
                    self.session?.noteLoadingChanged(webView.isLoading)
                }
            },
            observe(webView, \.cameraCaptureState),
            observe(webView, \.microphoneCaptureState),
            webView.observe(\.title, options: [.old, .new]) { [weak self] webView, change in
                MainActor.assumeIsolated {
                    guard let self, !self.isClosed else { return }
                    self.session?.sync(from: webView)
                    self.publishHistoryTitle(titleChanged: change.oldValue != change.newValue)
                }
            },
            observe(webView, \.url),
            observeSecurity(webView, \.hasOnlySecureContent),
            observeSecurity(webView, \.serverTrust),
            observe(webView, \.canGoBack),
            observe(webView, \.canGoForward),
        ]
    }

    private func observeSecurity<Value>(
        _ webView: WKWebView,
        _ keyPath: KeyPath<WKWebView, Value>
    ) -> NSKeyValueObservation {
        webView.observe(keyPath, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                self.session?.updateConnectionSecurity(from: webView)
            }
        }
    }

    private func observe<Value>(
        _ webView: WKWebView,
        _ keyPath: KeyPath<WKWebView, Value>
    ) -> NSKeyValueObservation {
        let publish: @Sendable (WKWebView, NSKeyValueObservedChange<Value>) -> Void = { [weak self] webView, _ in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                self.session?.sync(from: webView)
            }
        }
        return webView.observe(keyPath, options: [.new], changeHandler: publish)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        noteRequestMethod(navigationAction.request)
        if hiddenRecovery {
            decideHiddenPolicy(
                webView,
                navigationAction: navigationAction,
                preferences: preferences,
                decisionHandler: decisionHandler
            )
            return
        }
        // A requested load's kind belongs to the next main-frame decision only, and only for
        // its own address: a cancelled or same-document decision can't pass it on to a later
        // link (`mac-address-suggestions` D2).
        if navigationAction.targetFrame?.isMainFrame == true {
            decidingVisit = nextMainFrameVisit.flatMap { requested in
                navigationAction.request.url.map(BrowserLibraryController.historyURLKey)
                    == BrowserLibraryController.historyURLKey(requested.url) ? requested.context : nil
            }
            nextMainFrameVisit = nil
        }
        guard !isClosed else {
            decisionHandler(.cancel, preferences)
            return
        }
        if session?.followsAgentRules == true, let event = Self.agentRefusal(for: navigationAction) {
            session?.noteAgentEvent(event)
            decisionHandler(.cancel, preferences)
            return
        }
        // A test tab's page never leaves the owner's local origins, redirects included (D29).
        if let test = session?.agentTest, navigationAction.targetFrame?.isMainFrame != false,
           let destination = navigationAction.request.url, destination.scheme?.lowercased() != "about", !test.isLocal(destination) {
            session?.noteAgentEvent("navigation_blocked: \(AgentTestOrigins.loggedHost(destination) ?? "")")
            test.noteDocumentFailure(destination, reason: "not local")
            decisionHandler(.cancel, preferences)
            return
        }
        // An agent working in the owner's tab keeps it on the same site (D26).
        if let session, session.agentTouching, navigationAction.targetFrame?.isMainFrame == true,
           let destination = navigationAction.request.url, !Self.sameSite(destination, session.committedURL ?? webView.url) {
            session.noteAgentEvent("navigation_blocked: \(AgentRules.loggedHost(destination) ?? "")")
            decisionHandler(.cancel, preferences)
            return
        }
        if navigationAction.navigationType == .backForward, navigationAction.targetFrame?.isMainFrame == true {
            passwordPage?.preparingForHistoryNavigation()
        }
        switch navigationAction.navigationType {
        case .reload, .backForward:
            userStartedNextMainFrame = false
            mainFrameDownloadTrusted = false
        default:
            break
        }
        if let rain = webView as? RainWebView {
            switch rain.previewNavigationClaim(for: navigationAction) {
            case .cancel:
                if rain.consumePreviewSuppression(for: navigationAction) {
                    decisionHandler(.cancel, preferences)
                    return
                }
            case .hold:
                rain.holdPreviewNavigationClaim(for: navigationAction) { [weak self] cancel in
                    MainActor.assumeIsolated {
                        guard let self, !self.isClosed else {
                            decisionHandler(.cancel, preferences)
                            return
                        }
                        if cancel {
                            decisionHandler(.cancel, preferences)
                            return
                        }
                        self.continueDecidePolicy(
                            webView,
                            navigationAction: navigationAction,
                            preferences: preferences,
                            decisionHandler: decisionHandler
                        )
                    }
                }
                return
            case .allow:
                break
            }
        }
        continueDecidePolicy(
            webView,
            navigationAction: navigationAction,
            preferences: preferences,
            decisionHandler: decisionHandler
        )
    }

    private func continueDecidePolicy(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        guard !isClosed, let session else {
            decisionHandler(.cancel, preferences)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            mainFrameDecisionsSinceStart &+= 1
            discardPopupRetry()
            // A WebKit navigation also supersedes a queued programmatic load.
            pendingLoad = nil
            pendingLoadTrustsDownload = false
        }
        // Preserve WebKit's original popup request (including POST and opener) while
        // the normal rules task warms. Never cancel and manually reload that request.
        if usesPopupConfiguration, !protectionReady, navigationAction.targetFrame?.isMainFrame == true {
            if rulesFailed {
                pendingLoad = navigationAction.request.url
                pendingCachePolicy = navigationAction.request.cachePolicy
                decisionHandler(.cancel, preferences)
                return
            }
            popupRetryURL = navigationAction.request.url
            let id = UUID()
            let answer = PopupPolicyAnswer { [weak self, weak webView] ready in
                guard ready, let self, !self.isClosed, let webView else {
                    decisionHandler(.cancel, preferences)
                    return
                }
                self.continueDecidePolicy(webView, navigationAction: navigationAction,
                                          preferences: preferences, decisionHandler: decisionHandler)
            }
            popupPolicyAnswers[id] = answer
            warm()
            let work = rulesWork
            Task { @MainActor [weak self] in
                await work?.value
                guard let self else { answer.answer(false); return }
                self.popupPolicyAnswers.removeValue(forKey: id)
                answer.answer(!self.isClosed && self.protectionReady)
            }
            return
        }
        noteMainFrameDownloadIntent(navigationAction)
        if navigationAction.shouldPerformDownload {
            decideDownload(for: navigationAction, preferences: preferences, decisionHandler: decisionHandler)
            return
        }
        // New-window actions must reach WKUIDelegate. Cancelling and loading their
        // URL here would bypass createWebViewWith and discard the opener entirely.
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           SessionTab.isCommittedWebURL(url) {
            if let diverted = session.divertPinnedNavigation(to: url, navigationType: navigationAction.navigationType,
                                                             httpMethod: navigationAction.request.httpMethod) {
                finishPolicy(diverted, preferences: preferences, decisionHandler: decisionHandler)
            } else {
                decisionHandler(.allow, preferences)
            }
            return
        }
        let decision = session.policy(for: navigationAction)
        if case .allow = decision {
            (webView as? RainWebView)?.dropPendingLinkRecord(for: navigationAction)
        }
        if case .allow = decision, let url = navigationAction.request.url {
            if navigationAction.targetFrame?.isMainFrame == true {
                let currentURL = webView.url
                let navigationType = navigationAction.navigationType
                let method = navigationAction.request.httpMethod
                if isSameDocumentFragment(
                    to: url,
                    currentURL: currentURL,
                    navigationType: navigationType,
                    method: method
                ) {
                    committedMainFrameURL = url
                    preferences.allowsContentJavaScript = !shields.blockScripts
                } else {
                    beginProvisionalMainFrame(url: url, navigationType: navigationAction.navigationType)
                    let held = holdMainFramePolicy(preferences, decisionHandler)
                    Task { @MainActor in
                        if !self.isClosed, !held.isAnswered {
                            await self.installScriptsForCurrentDocument(url: url, displayedDocumentRunsScripts: true)
                        }
                        #if DEBUG
                        if let gate = Self.heldPolicyGateForTesting { await gate() }
                        #endif
                        guard self.release(held) else { return }
                        guard !self.isClosed else {
                            held.answer(.cancel, preferences)
                            return
                        }
                        preferences.allowsContentJavaScript = !self.shields.blockScripts
                        self.finishPolicy(decision, preferences: preferences, decisionHandler: held.answer)
                        #if DEBUG
                        Self.didAllowHeldPolicyForTesting?()
                        #endif
                    }
                    return
                }
            } else if navigationAction.targetFrame != nil {
                prepareSubframe(url: url, preferences: preferences)
            }
        }
        finishPolicy(decision, preferences: preferences, decisionHandler: decisionHandler)
    }

    /// Http(s) only. Each main frame, including a redirect onto another host, resolves that host's Shields.
    private func decideHiddenPolicy(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        guard !isClosed, let url = navigationAction.request.url, Self.isHiddenWebURL(url) else {
            decisionHandler(.cancel, preferences)
            return
        }
        guard navigationAction.targetFrame != nil else {
            decisionHandler(.cancel, preferences)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            mainFrameDecisionsSinceStart &+= 1
            if isSameDocumentFragment(
                to: url,
                currentURL: webView.url,
                navigationType: navigationAction.navigationType,
                method: navigationAction.request.httpMethod
            ) {
                committedMainFrameURL = url
                preferences.allowsContentJavaScript = !shields.blockScripts
                decisionHandler(.allow, preferences)
                return
            }
            beginProvisionalMainFrame(url: url, navigationType: navigationAction.navigationType)
            let held = holdMainFramePolicy(preferences, decisionHandler)
            Task { @MainActor in
                if !self.isClosed, !held.isAnswered {
                    await self.installScriptsForCurrentDocument(url: url, displayedDocumentRunsScripts: true)
                }
                guard self.release(held) else { return }
                guard !self.isClosed else {
                    held.answer(.cancel, preferences)
                    return
                }
                preferences.allowsContentJavaScript = !self.shields.blockScripts
                held.answer(.allow, preferences)
            }
            return
        }
        prepareSubframe(url: url, preferences: preferences)
        decisionHandler(.allow, preferences)
    }

    private static func isHiddenWebURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    private func finishPolicy(
        _ decision: NavigationPolicy,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        guard let session, !isClosed else {
            decisionHandler(.cancel, preferences)
            return
        }
        switch decision {
        case .allow:
            decisionHandler(.allow, preferences)
        case .cancel:
            decisionHandler(.cancel, preferences)
        case .load(let url):
            decisionHandler(.cancel, preferences)
            session.enqueueLoad(url)
        case .confirmExternal(let url):
            decisionHandler(.cancel, preferences)
            if session.followsAgentRules {
                session.noteAgentEvent("external_blocked: \(url.scheme ?? "")")
            } else {
                session.externalURL = url
            }
        }
    }

    /// A `download` link (any frame). WebKit parks a `.download` answer until its Safe Browsing
    /// lookup completes; the lookup usually fails in the App Sandbox, and the WebKit seen on
    /// 2026-12-09 (21624.5.1.11.3) never released an answer after that. So Rain cancels the navigation and, once Shields and
    /// the Allow question agree, starts the transfer on the same request: `startDownload` is not
    /// a navigation and waits on nothing (mac-download-start). The file name then comes from the
    /// server or the address; the attribute's name isn't readable through public API.
    /// WebKit keeps a page's `blob:` address alive only while its decision is open (pages often
    /// revoke theirs right after `click()`), so a page-built file's decision is answered once the
    /// transfer has its response, with a backstop.
    private func decideDownload(
        for navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let held = HeldDecision { decisionHandler(.cancel, preferences) }
        let request = navigationAction.request
        guard let url = request.url,
              BrowserSession.isWebContent(url) || DownloadCoordinator.isPageBuilt(url) else {
            held.settle()
            return
        }
        if !DownloadCoordinator.isPageBuilt(url) {
            held.settle()
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame == true
        let trusted = isMainFrame && mainFrameDownloadTrusted
        // A download that replaced a main-frame decision before its navigation started ends
        // that navigation once the transfer starts. Bound navigations and subframes keep theirs.
        let generation = isMainFrame && provisionalArmed && expectMainFrameBind ? provisionalGeneration : nil
        let pageBuilt = DownloadCoordinator.isPageBuilt(url)
        // A file the page built is that page's: its site is asked, and its Shields apply.
        let owner = pageBuilt ? pageBuiltOwner(url) : url
        let protection = currentProtection(for: owner)
        let origin = webView.url
        Task { @MainActor in
            guard !self.isClosed else {
                held.settle()
                return
            }
            // No network request: Rain's blocking rules have nothing to wait for.
            let shield: DownloadShieldDecision = pageBuilt
                ? .allow : await self.shieldDecision(for: url, protection: protection)
            switch shield {
            case .block:
                held.settle()
                return
            case .unavailable:
                held.settle()
                DownloadCoordinator.shared.refuse(
                    url: url,
                    isPrivate: self.createdPrivate,
                    originURL: origin,
                    protection: protection,
                    reason: DownloadShieldGate.notReadyMessage
                )
                return
            case .allow:
                break
            }
            let permitted: Bool
            if trusted {
                permitted = true
            } else {
                permitted = await DownloadCoordinator.shared.allowDownload(
                    from: DownloadCoordinator.siteLabel(for: owner),
                    webView: self.webView,
                    isPrivate: self.createdPrivate
                )
            }
            guard permitted, !self.isClosed else {
                held.settle()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + DownloadCoordinator.pageBuiltDecisionBackstop) {
                held.settle()
            }
            self.webView.startDownload(using: request) { [weak self] download in
                guard let self, !self.isClosed else {
                    download.cancel(nil)
                    held.settle()
                    return
                }
                if let generation, self.expectMainFrameBind, self.provisionalNavigationID == nil {
                    self.endDownloadNavigation(generation: generation)
                }
                DownloadCoordinator.shared.receive(
                    download,
                    isPrivate: self.createdPrivate,
                    originURL: origin ?? (pageBuilt && owner.host != nil ? owner : nil),
                    fallbackURL: url,
                    protection: protection,
                    onResponse: held.settle
                )
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard !isClosed else {
            decisionHandler(.cancel)
            return
        }
        if navigationResponse.isForMainFrame, rulesSuspensionPending, !Self.wantsDownload(navigationResponse) {
            suspendContentRules()
            rulesSuspensionPending = false
        }
        if navigationResponse.isForMainFrame, let test = session?.agentTest {
            guard test.isLocal(navigationResponse.response.url) else {
                session?.noteAgentEvent("navigation_blocked: \(AgentTestOrigins.loggedHost(navigationResponse.response.url) ?? "")")
                test.noteDocumentFailure(navigationResponse.response.url, reason: "not local")
                decisionHandler(.cancel)
                return
            }
            test.noteDocument(navigationResponse.response.url, status: (navigationResponse.response as? HTTPURLResponse)?.statusCode)
        }
        // An agent never opens a site the owner passed with Visit Anyway, not even over a
        // connection WebKit reuses without asking about its certificate (mac-certificate-warnings).
        if session?.followsAgentRules == true, let url = navigationResponse.response.url,
           url.scheme?.lowercased() == "https", let context = shieldsOwnerContext,
           CertificateExceptions.hasAny(host: url.host() ?? "", port: url.port, in: context) {
            session?.noteAgentEvent("certificate_refused")
            decisionHandler(.cancel)
            return
        }
        if session?.followsAgentRules == true, Self.wantsDownload(navigationResponse) {
            // Cancelled before the coordinator can ask anything (mac-agent-bridge D8).
            session?.noteAgentEvent("download_blocked")
            decisionHandler(.cancel)
            return
        }
        guard Self.wantsDownload(navigationResponse),
              let url = navigationResponse.response.url,
              BrowserSession.isWebContent(url) else {
            decisionHandler(.allow)
            return
        }
        let generation = provisionalGeneration
        let trusted = trustMainFrameResponse(navigationResponse)
        let protection = currentProtection(for: url)
        let refetchable = requestMethod(for: url)?.uppercased() == "GET"
        Task { @MainActor in
            guard !self.isClosed else {
                decisionHandler(.cancel)
                return
            }
            switch await self.shieldDecision(for: url, protection: protection) {
            case .block:
                decisionHandler(.cancel)
            case .unavailable:
                DownloadCoordinator.shared.refuse(
                    url: url,
                    isPrivate: self.createdPrivate,
                    originURL: self.webView.url,
                    protection: protection,
                    reason: DownloadShieldGate.notReadyMessage
                )
                decisionHandler(.cancel)
            case .allow:
                let permitted: Bool
                if trusted {
                    permitted = true
                } else {
                    permitted = await DownloadCoordinator.shared.allowDownload(
                        from: DownloadCoordinator.siteLabel(for: url),
                        webView: self.webView,
                        isPrivate: self.createdPrivate
                    )
                }
                guard !self.isClosed else {
                    decisionHandler(.cancel)
                    return
                }
                guard generation == self.provisionalGeneration else {
                    decisionHandler(.cancel)
                    return
                }
                guard permitted else {
                    decisionHandler(.cancel)
                    return
                }
                self.armConversion(navigationResponse, url: url, generation: generation,
                                   protection: protection, refetchable: refetchable)
                decisionHandler(.download)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        #if DEBUG
        if Self.holdResponseConversionsForTesting {
            heldConversions.append((navigationResponse, download))
            return
        }
        #endif
        receiveConversion(navigationResponse, download)
    }

    private func receiveConversion(_ navigationResponse: WKNavigationResponse, _ download: WKDownload) {
        let conversion = responseConversions.object(forKey: navigationResponse)
        responseConversions.removeObject(forKey: navigationResponse)
        let fellBackUnmatched = conversion == nil
            && navigationResponse.response.url.map { fellBackAddresses.remove(Self.addressKey($0)) != nil } == true
        // Rain already fetched this file after the conversion stalled; one click saves one file.
        guard !isClosed, conversion?.fellBack != true, !fellBackUnmatched else {
            download.cancel(nil)
            return
        }
        conversion?.delivered = true
        if let generation = conversion?.generation { endDownloadNavigation(generation: generation) }
        DownloadCoordinator.shared.receive(
            download,
            isPrivate: createdPrivate,
            originURL: webView.url,
            fallbackURL: navigationResponse.response.url,
            protection: conversion?.protection
                ?? currentProtection(for: navigationResponse.response.url ?? webView.url ?? downloadURLFallback)
        )
    }

    /// WebKit parks a response's `.download` behind its Safe Browsing lookup too, and a failed
    /// lookup never releases it. A conversion that hasn't arrived in time is treated as parked.
    private func armConversion(
        _ navigationResponse: WKNavigationResponse,
        url: URL,
        generation: UInt,
        protection: DownloadProtection,
        refetchable: Bool
    ) {
        let isMainFrame = navigationResponse.isForMainFrame
        let conversion = ResponseConversion(
            url: url,
            isMainFrame: isMainFrame,
            generation: isMainFrame && provisionalArmed ? generation : nil,
            protection: protection,
            refetchable: refetchable
        )
        responseConversions.setObject(conversion, forKey: navigationResponse)
        let delay = DownloadCoordinator.parkedConversionTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                self?.conversionParked(conversion)
            }
        }
    }

    /// Ends the stuck navigation and fetches the file again, or shows that it didn't start.
    private func conversionParked(_ conversion: ResponseConversion) {
        guard !isClosed, !conversion.delivered, !conversion.fellBack, !conversion.abandoned else { return }
        conversion.fellBack = true
        fellBackAddresses.insert(Self.addressKey(conversion.url))
        if conversion.isMainFrame, let generation = conversion.generation,
           provisionalArmed, generation == provisionalGeneration {
            endDownloadNavigation(generation: generation)
            webView.stopLoading()
        }
        let origin = webView.url
        guard conversion.refetchable else {
            DownloadCoordinator.shared.refuse(
                url: conversion.url,
                isPrivate: createdPrivate,
                originURL: origin,
                protection: conversion.protection,
                reason: DownloadCoordinator.notStartedMessage,
                refetchable: false
            )
            return
        }
        webView.startDownload(using: URLRequest(url: conversion.url)) { [weak self] download in
            guard let self, !self.isClosed else {
                download.cancel(nil)
                return
            }
            DownloadCoordinator.shared.receive(
                download,
                isPrivate: self.createdPrivate,
                originURL: origin,
                fallbackURL: conversion.url,
                protection: conversion.protection
            )
        }
    }

    #if DEBUG
    var heldConversionCountForTesting: Int { heldConversions.count }

    /// Hands over the conversions the seam held, as a parked decision WebKit releases late would.
    func releaseHeldConversionsForTesting() {
        let held = heldConversions
        heldConversions.removeAll()
        for (response, download) in held {
            receiveConversion(response, download)
        }
    }
    #endif

    private static func addressKey(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }

    private func noteRequestMethod(_ request: URLRequest) {
        guard let url = request.url else { return }
        let key = Self.addressKey(url)
        recentRequestMethods.removeAll { $0.key == key }
        recentRequestMethods.append((key, request.httpMethod ?? "GET"))
        if recentRequestMethods.count > 32 {
            recentRequestMethods.removeFirst()
        }
    }

    /// The method of the latest action for this address; nil when Rain never saw one.
    private func requestMethod(for url: URL) -> String? {
        let key = Self.addressKey(url)
        return recentRequestMethods.last { $0.key == key }?.method
    }

    /// After Stop, a conversion WebKit hasn't handed over is left to WebKit: Rain doesn't fetch it.
    private func abandonConversions() {
        let conversions = responseConversions.objectEnumerator()?.allObjects as? [ResponseConversion] ?? []
        conversions.forEach { $0.abandoned = true }
    }

    /// The page that made a `blob:` or `data:` file: a blob's own origin (a frame's blob names
    /// that frame's site), else the tab's page. Never a page-built address.
    private func pageBuiltOwner(_ url: URL) -> URL {
        if url.scheme?.lowercased() == "blob",
           let inner = URL(string: String(url.absoluteString.dropFirst("blob:".count))),
           BrowserSession.isWebContent(inner), inner.host != nil {
            return inner
        }
        let page = policyBasis(for: url)
        return DownloadCoordinator.isPageBuilt(page) ? downloadURLFallback : page
    }

    /// Link context menu entry. The window shell calls this once that menu exists.
    func downloadLinkedFile(at url: URL, asksForDestination: Bool = false) {
        guard !isClosed, (BrowserSession.isWebContent(url) || LinkCapture.imageURL(url.absoluteString) != nil) else { return }
        DownloadCoordinator.shared.downloadLinkedFile(
            url,
            in: webView,
            isPrivate: createdPrivate,
            originURL: webView.url ?? committedMainFrameURL,
            protection: currentProtection(for: url),
            asksForDestination: asksForDestination
        )
    }

    /// A typed address may download without asking.
    /// A main-frame link activation counts only when this window received a real
    /// left-mouse or Return/Space event within the last second. `element.click()` is
    /// reported as `.linkActivated` and does not count on its own.
    /// A subframe action leaves the flag for the main frame that owns it.
    /// Reload and back-forward never count, even when a typed flag was still set.
    private func noteMainFrameDownloadIntent(_ navigationAction: WKNavigationAction) {
        guard navigationAction.targetFrame?.isMainFrame == true else { return }
        let typed = userStartedNextMainFrame
        userStartedNextMainFrame = false
        switch navigationAction.navigationType {
        case .linkActivated:
            mainFrameDownloadTrusted = DownloadUserGesture.isRecent(in: webView.window)
        case .reload, .backForward:
            mainFrameDownloadTrusted = false
        default:
            mainFrameDownloadTrusted = typed
        }
    }

    /// The response is the reliable main-frame signal when the action had no target frame.
    private func trustMainFrameResponse(_ navigationResponse: WKNavigationResponse) -> Bool {
        guard navigationResponse.isForMainFrame else { return false }
        if userStartedNextMainFrame {
            userStartedNextMainFrame = false
            mainFrameDownloadTrusted = true
        }
        return mainFrameDownloadTrusted
    }

    private func shieldDecision(for url: URL, protection: DownloadProtection) async -> DownloadShieldDecision {
        await DownloadShieldGate.decide(
            url: url,
            sourceURL: policyBasis(for: url),
            settings: protection.settings,
            blockingEnabled: protection.blockingEnabled
        )
    }

    /// Shields for the page that started the transfer. A private overlay stays on this context.
    private func currentProtection(for url: URL) -> DownloadProtection {
        let basis = policyBasis(for: url)
        let context = shieldsOwnerContext
        let settings = resolvedShields(for: basis)
        return DownloadProtection(
            context: context,
            settings: settings,
            blockingEnabled: isBlockingEnabled && settings.shieldsEnabled
        )
    }

    private func policyBasis(for url: URL) -> URL {
        if let page = webView.url ?? committedMainFrameURL,
           BrowserSession.isWebContent(page),
           page.host != nil {
            return page
        }
        return url
    }

    private var downloadURLFallback: URL {
        URL(string: "about:blank")!
    }

    /// A response WebKit cannot show, or one the server marked as an attachment, becomes a download.
    private static func wantsDownload(_ navigationResponse: WKNavigationResponse) -> Bool {
        if !navigationResponse.canShowMIMEType { return true }
        guard let http = navigationResponse.response as? HTTPURLResponse,
              let header = http.value(forHTTPHeaderField: "Content-Disposition") else {
            return false
        }
        let token = header.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return token == "attachment"
    }

    /// The previous document stays. A download does not commit a new page.
    private func endDownloadNavigation(generation: UInt) {
        guard provisionalArmed, generation == provisionalGeneration else { return }
        rulesSuspensionPending = false
        if provisionalArmed, committedProtection != nil {
            restoreCommittedProtection()
        }
        provisionalArmed = false
        provisionalNavigationID = nil
        expectMainFrameBind = false
        clearProvisionalNavigation()
        session?.restoreCommittedConnectionSecurity()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !isClosed else { return }
        pageDialogs.processTerminated()
        mediaPermissions.navigationStarted()
        // interactionState starts navigation without returning a WKNavigation. Restore
        // is armed only on a fresh runtime; bind its first provisional callback once.
        if interactionRestoreFallback != nil, let navigation {
            if interactionRestoreNavigation == nil {
                interactionRestoreNavigation = navigation
            } else if interactionRestoreNavigation !== navigation {
                discardPendingInteractionState()
            }
        }
        beginHistoryNavigation(navigation)
        if provisionalArmed, expectMainFrameBind, let navigation {
            provisionalNavigationID = ObjectIdentifier(navigation)
            boundGeneration = provisionalGeneration
            expectMainFrameBind = false
            unstartedMainFrameGeneration = nil
        }
        startedNavigationID = navigation.map(ObjectIdentifier.init)
        mainFrameDecisionsSinceStart = 0
        session?.beginProvisional(navigation: navigation)
        #if DEBUG
        mediaRecorder?.noteProvisional(webView)
        #endif
    }

    /// A server redirect keeps the navigation WebKit started and gets no second start: WebKit asks
    /// the main-frame decision for the hop, waits for Rain's answer, then reports the redirect on
    /// the same `WKNavigation`. The hop's decision armed a new generation, which binds here to that
    /// navigation, so the hop's commit, finish or failure settles it. Only when the hop's decision
    /// is the one main-frame decision since the navigation started or its last hop bound: with
    /// another in between (a click, a script), the armed generation may be that one's.
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard !isClosed, provisionalArmed, expectMainFrameBind, mainFrameDecisionsSinceStart == 1,
              let navigation, ObjectIdentifier(navigation) == startedNavigationID else { return }
        provisionalNavigationID = startedNavigationID
        boundGeneration = provisionalGeneration
        expectMainFrameBind = false
        mainFrameDecisionsSinceStart = 0
        // The chain keeps the visit kind its first hop started with.
        provisionalVisit = nil
        #if DEBUG
        Self.didBindRedirectForTesting?()
        #endif
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard !isClosed, !hiddenRecovery else { decisionHandler(.deny); return }
        if session?.followsAgentRules == true {
            session?.noteAgentEvent("permission_denied")
            decisionHandler(.deny)
            return
        }
        let devices: [MediaCaptureDevice]
        switch type {
        case .camera: devices = [.camera]
        case .microphone: devices = [.microphone]
        case .cameraAndMicrophone: devices = [.camera, .microphone]
        @unknown default: decisionHandler(.deny); return
        }
        // WebKit supplies the page origin and the initiating frame separately.
        // Never derive a security identity from page JavaScript or display text.
        mediaPermissions.request(origin: MediaCaptureOrigin(frame.securityOrigin),
            topLevel: MediaCaptureOrigin(origin), devices: devices, answer: decisionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        if agentAnswersDialogs || session?.agentTouching == true {
            session?.noteAgentEvent("dialog: alert")
            completionHandler()
            return
        }
        pageDialogs.submit(pageDialogs.request(kind: .alert, message: message, frame: frame, mainURL: webView.url)) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        // Raised by an `evaluate`, which can't answer it: cancelled at once (D31).
        if let session, session.agentTest?.evaluating ?? 0 > 0 {
            session.noteAgentEvent("dialog_cancelled: confirm during evaluate")
            completionHandler(false)
            return
        }
        if agentAnswersDialogs, let session {
            session.holdAgentDialog(.confirm, message: message, defaultText: nil) { accepted, _ in completionHandler(accepted) }
            return
        }
        // An owner's tab an agent works in: no answer_dialog there, so it is cancelled (D26).
        if let session, session.agentTouching {
            session.noteAgentEvent("dialog_cancelled: confirm")
            completionHandler(false)
            return
        }
        pageDialogs.submit(pageDialogs.request(kind: .confirm, message: message, frame: frame, mainURL: webView.url)) { completionHandler($0.accepted) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        if let session, session.agentTest?.evaluating ?? 0 > 0 {
            session.noteAgentEvent("dialog_cancelled: prompt during evaluate")
            completionHandler(nil)
            return
        }
        if agentAnswersDialogs, let session {
            session.holdAgentDialog(.prompt, message: prompt, defaultText: defaultText) { accepted, text in
                completionHandler(accepted ? text : nil)
            }
            return
        }
        if let session, session.agentTouching {
            session.noteAgentEvent("dialog_cancelled: prompt")
            completionHandler(nil)
            return
        }
        pageDialogs.submit(pageDialogs.request(kind: .prompt, message: prompt, defaultText: defaultText, frame: frame, mainURL: webView.url)) {
            completionHandler($0.accepted ? ($0.text ?? "") : nil)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        if agentAnswersDialogs || session?.agentTouching == true {
            session?.noteAgentEvent("file_chooser_blocked")
            completionHandler(nil)
            return
        }
        var request = pageDialogs.request(kind: .upload, message: "", frame: frame, mainURL: webView.url)
        request.allowsMultipleSelection = parameters.allowsMultipleSelection
        request.allowsDirectories = parameters.allowsDirectories
        pageDialogs.submit(request) { completionHandler($0.urls) }
    }

    /// The isolated world that waits for a fresh page's first frames. No page can see it.
    private static let firstPaintWorld = WKContentWorld.world(name: "rain.firstPaint")
    /// The current wait for a fresh web view's first paint; a later one replaces it, and a
    /// page process ending cancels it.
    private var firstPaintWait: UUID?
    #if DEBUG
    /// What showed the fresh page: "frames" (its first frames drew) or "fallback" (the timer).
    private(set) var firstPaintPathForTesting: String?
    #endif

    /// After the first commit in a fresh web view, two animation frames mean the page has
    /// drawn once; then the page view may show it. A page whose frames never come (a busy
    /// page, a document with no script context) shows after a short wait instead.
    private func noteDrawnAfterFirstPaint(_ webView: WKWebView) {
        guard let session, !session.pageDrawn else { return }
        let wait = UUID()
        firstPaintWait = wait
        // Only for this wait, on this runtime while it is the session's: a timer left by an old
        // web view or from before a crash must not show the new one early.
        let drawn: @MainActor (String) -> Void = { [weak self] path in
            guard let self, !self.isClosed, self.firstPaintWait == wait, self.session?.runtime === self else { return }
            self.firstPaintWait = nil
            #if DEBUG
            self.firstPaintPathForTesting = path
            #endif
            self.session?.notePageDrawn()
        }
        // A script that fails (no script context, a process ending) leaves it to the timer.
        webView.callAsyncJavaScript("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))",
                                    arguments: [:], in: nil, in: Self.firstPaintWorld) { result in
            if case .success = result { drawn("frames") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { drawn("fallback") }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !isClosed else { return }
        // A redirect's decision arms again but gets no second didStart: once a document commits,
        // Stop leaves it alone.
        unstartedMainFrameGeneration = nil
        (webView as? RainWebView)?.linkDocumentDidCommit()
        interactionRestoreNavigation = nil
        interactionRestoreFallback = nil
        websiteDarkMode?.committed()
        passwordPage?.committed()
        pageDialogs.committed()
        if matchesMainProvisional(navigation) {
            userStartedNextMainFrame = false
            mainFrameDownloadTrusted = false
            commitProtectedDocumentIfNeeded()
            committedProtection = nil
            session?.keepDetectedMediaReset()
            provisionalArmed = false
            provisionalNavigationID = nil
            clearProvisionalNavigation()
            committedMainFrameURL = webView.url
            armBarrier()
            scheduleEngineReloadIfNeeded()
            session?.applyStoredPageZoom(for: webView.url)
            session?.agentTest?.noteNavigation(webView.url)
        } else if !provisionalArmed {
            userStartedNextMainFrame = false
            mainFrameDownloadTrusted = false
            clearProvisionalNavigation()
            committedMainFrameURL = webView.url
            armBarrier()
        }
        // The fuse, on every main-frame commit and apart from the policy's bookkeeping: the
        // policy checks make it unreachable (D29). `about:blank` is no site, and stays.
        if let test = session?.agentTest, let url = webView.url, url.scheme?.lowercased() != "about", !test.isLocal(url) {
            session?.onAgentTestLeftLocal?()
        }
        if shields.shieldsEnabled, shields.cookies == .all {
            purgeCookies(for: shields.host)
        }
        session?.sidebarMedia.reset()
        session?.noteCommitted()
        noteDrawnAfterFirstPaint(webView)
        recordHistoryCommit(navigation)
        #if DEBUG
        mediaRecorder?.noteCommitted(webView)
        #endif
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isClosed else { return }
        if matchesMainProvisional(navigation) {
            committedProtection = nil
            provisionalArmed = false
            provisionalNavigationID = nil
            clearProvisionalNavigation()
        } else if !provisionalArmed {
            clearProvisionalNavigation()
        }
        session?.noteFinished(navigation: navigation, reportsFilterRefresh: selectedTabShouldRefreshFilters())
        if !isMainFrameProvisional {
            session?.probeReader()
        }
        if matchesHistoryIdentity(navigation) {
            if historyVisit?.identity == historyIdentity, historyVisit?.finishedAt == nil {
                historyVisit?.finishedAt = Date()
            }
            publishHistoryTitle()
        }
        #if DEBUG
        mediaRecorder?.noteFinished(webView)
        #endif
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !isClosed else { return }
        finishProvisionalFailure(navigation)
        session?.noteFailure(error, navigation: navigation)
        invalidateHistoryNavigation(navigation)
        #if DEBUG
        mediaRecorder?.noteFailure(webView, error: error)
        #endif
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !isClosed else { return }
        if let test = session?.agentTest, matchesMainProvisional(navigation) {
            let ns = error as NSError
            let cancelled = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) || (ns.domain == "WebKitErrorDomain" && ns.code == 102)
            if !cancelled { test.noteDocumentFailure(ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? webView.url, reason: ns.localizedDescription) }
        }
        finishProvisionalFailure(navigation)
        session?.noteFailure(error, navigation: navigation, provisional: true)
        invalidateHistoryNavigation(navigation)
        if let navigation, navigation === interactionRestoreNavigation {
            let fallback = interactionRestoreFallback
            discardPendingInteractionState()
            let ns = error as NSError
            let cancelled = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
                || (ns.domain == "WebKitErrorDomain" && ns.code == 102)
            if !cancelled, let fallback { requestLoad(fallback, visit: .init(kind: .restore)) }
        }
        #if DEBUG
        mediaRecorder?.noteFailure(webView, error: error)
        #endif
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isClosed else { return }
        unstartedMainFrameGeneration = nil
        firstPaintWait = nil
        passwordPage?.processTerminated()
        pageDialogs.processTerminated()
        resetHistoryNavigation()
        failHellos("closed")
        disarmBarrier()
        handlers.request.failPending("closed")
        queryGate.invalidateWaits()
        registry.removeRecords(keepingCurrent: true)
        rulesSuspensionPending = false
        committedProtection = nil
        provisionalArmed = false
        provisionalNavigationID = nil
        clearProvisionalNavigation()
        session?.sidebarMedia.reset()
        session?.noteTerminated()
        #if DEBUG
        mediaRecorder?.noteTerminated(webView)
        #endif
    }

    /// Pauses the committed visit's titles until the next commit. Nil starts invalidate tracking.
    private func beginHistoryNavigation(_ navigation: WKNavigation?) {
        guard let navigation else {
            resetHistoryNavigation()
            return
        }
        let identifier = ObjectIdentifier(navigation)
        if suppressedHistoryNavigation != identifier {
            suppressedHistoryNavigation = nil
        }
        historyTitleBeforeNavigation = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        historyURLBeforeNavigation = session?.committedURL
        historyVisitClaimed = false
        historyIdentity = .object(identifier)
        // Server redirects keep it; a restore WebKit starts without a policy call takes the
        // requested load's own kind.
        historyVisitContext = provisionalVisit ?? nextMainFrameVisit?.context ?? .init(kind: .other)
        provisionalVisit = nil
        nextMainFrameVisit = nil
    }

    nonisolated static func visitContext(for navigationType: WKNavigationType) -> BrowserLibraryStore.HistoryVisitContext {
        switch navigationType {
        case .reload: .init(kind: .reload)
        case .backForward: .init(kind: .backForward)
        case .linkActivated, .formSubmitted, .formResubmitted: .init(kind: .link)
        default: .init(kind: .other)
        }
    }

    /// Recording just turned on. Only a navigation that is still in flight is the preview's own load.
    /// Expand after a failure has no navigation left, so the next visit is recorded.
    func suppressUnclaimedHistoryCommit() {
        guard !historyVisitClaimed, case .object(let identifier) = historyIdentity else { return }
        suppressedHistoryNavigation = identifier
    }

    private func recordHistoryCommit(_ navigation: WKNavigation?) {
        guard matchesHistoryIdentity(navigation), !historyVisitClaimed else { return }
        historyVisitClaimed = true
        historyVisit = nil
        if case .object(let identifier) = historyIdentity, suppressedHistoryNavigation == identifier {
            suppressedHistoryNavigation = nil
            return
        }
        guard let url = webView.url,
              let navigationID = session?.emitHistoryVisit(for: url, context: historyVisitContext ?? .init(kind: .other)) else { return }
        let isSamePage = historyURLBeforeNavigation.map {
            BrowserLibraryController.historyURLKey($0) == BrowserLibraryController.historyURLKey(url)
        } ?? false
        historyVisit = HistoryVisit(
            id: navigationID, url: url, identity: historyIdentity,
            previousTitle: isSamePage ? nil : historyTitleBeforeNavigation
        )
    }

    /// Both finish and title KVO use the committed visit. Never borrow the unchanged title
    /// from the previous URL, and never let late callbacks attach a title to a successor.
    private func publishHistoryTitle(titleChanged: Bool = false) {
        guard historyVisitClaimed, var visit = historyVisit, visit.identity == historyIdentity,
              let url = webView.url,
              BrowserLibraryController.historyURLKey(url) == BrowserLibraryController.historyURLKey(visit.url)
        else { return }
        // A real title change on this committed document establishes freshness, even
        // when two pages intentionally use the same title. Finish alone cannot do that.
        if titleChanged {
            if let finishedAt = visit.finishedAt, Date().timeIntervalSince(finishedAt) > 30 {
                historyVisit = nil
                return
            }
            guard visit.kvoPublishesRemaining > 0 else {
                if visit.finishedAt != nil { historyVisit = nil }
                return
            }
            visit.previousTitle = nil
        }
        let title = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shouldPublish = !title.isEmpty && title != visit.previousTitle && title != visit.publishedTitle
        if shouldPublish {
            visit.publishedTitle = title
            if titleChanged { visit.kvoPublishesRemaining -= 1 }
        }
        // Keep an exhausted pre-finish visit just long enough for the finish publish.
        historyVisit = visit.kvoPublishesRemaining == 0 && visit.finishedAt != nil ? nil : visit
        guard shouldPublish else { return }
        session?.emitHistoryTitle(navigationID: visit.id, url: visit.url, title: title)
    }

    private func invalidateHistoryNavigation(_ navigation: WKNavigation?) {
        guard matchesHistoryIdentity(navigation) else { return }
        resetHistoryNavigation()
    }

    private func resetHistoryNavigation() {
        historyIdentity = .none
        historyVisitContext = nil
        historyVisit = nil
        historyTitleBeforeNavigation = nil
        historyURLBeforeNavigation = nil
        historyVisitClaimed = false
        suppressedHistoryNavigation = nil
    }

    private func matchesHistoryIdentity(_ navigation: WKNavigation?) -> Bool {
        guard let navigation, case .object(let identifier) = historyIdentity else { return false }
        return ObjectIdentifier(navigation) == identifier
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        #if DEBUG
        popupCreationRequestCount += 1
        #endif
        guard !isClosed else { return nil }
        return session?.openPopup(navigationAction, configuration: configuration)
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard !isClosed, webView === webViewBox else { return }
        session?.closeScriptPopup()
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let once = PageDialogAnswerOnce<(URLSession.AuthChallengeDisposition, URLCredential?)> {
            completionHandler($0.0, $0.1)
        }
        let space = challenge.protectionSpace
        // A certificate the person allowed with Visit Anyway, matched on this challenge's own
        // host, port and leaf (mac-certificate-warnings); everything else is the system's call.
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            if !isClosed, let session, !session.followsAgentRules, let trust = space.serverTrust,
               let context = shieldsOwnerContext,
               CertificateExceptions.allows(trust, host: space.host, port: space.port, in: context) {
                once.answer((.useCredential, URLCredential(trust: trust)))
            } else {
                once.answer((.performDefaultHandling, nil))
            }
            return
        }
        guard !isClosed, session != nil,
              space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic ||
                space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest else {
            once.answer((.performDefaultHandling, nil))
            return
        }
        if session?.followsAgentRules == true {
            session?.noteAgentEvent("auth_required")
            once.answer((.performDefaultHandling, nil))
            return
        }
        let host = space.host
        let label = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let defaultPort = space.receivesCredentialSecurely ? 443 : 80
        let authority = label + (space.port == 0 || space.port == defaultPort ? "" : ":\(space.port)")
        var messages = ["\"\(space.realm ?? "")\""]
        if !space.receivesCredentialSecurely { messages.append("Your password will be sent unencrypted.") }
        if let mainHost = (provisionalMainFrameURL ?? webView.url)?.host,
           mainHost.lowercased() != host.lowercased() {
            messages.append("This sign-in request comes from an embedded resource at \(host).")
        }
        if challenge.previousFailureCount > 0 { messages.append("The user name or password was incorrect.") }
        let request = PageDialogRequest(kind: .credentials, title: "Log in to \(authority)",
                                        message: messages.joined(separator: "\n\n"),
                                        defaultText: challenge.previousFailureCount > 0 ? challenge.proposedCredential?.user : nil,
                                        origin: nil, offersSuppression: false)
        pageDialogs.submit(request) { response in
            guard response.accepted else { once.answer((.performDefaultHandling, nil)); return }
            once.answer((.useCredential, URLCredential(user: response.text ?? "", password: response.password ?? "",
                                                     persistence: .forSession)))
        }
    }

    /// Reloads this tab when its main frame is on `key`'s registrable domain.
    /// A private context reloads only tabs in that epoch; a normal context reloads every
    /// normal tab of the same profile, no matter which window it sits in.
    func reloadMatchingShieldHost(_ key: String, context: BrowsingContext? = nil) {
        guard !isClosed else { return }
        if let context {
            let own = shieldsOwnerContext
            if context.mode == .privateBrowsing {
                guard own === context else { return }
            } else {
                guard own?.mode == .normal, own?.profileID == context.profileID else { return }
            }
        }
        guard let current = webView.url ?? provisionalMainFrameURL else { return }
        guard Self.registrableHost(for: current) == key else { return }
        discardDownloadTrust()
        webView.reload()
    }

    /// A fragment change keeps this document, its scripts, and its block epoch.
    /// A reload, including one `setShields` starts, resolves settings and rebuilds protection.
    /// Identity moves before the method returns, so a superseded navigation cannot restore the old document.
    private func beginProvisionalMainFrame(url: URL, navigationType: WKNavigationType) {
        // A requested load's own kind wins; otherwise WebKit's navigation type decides.
        provisionalVisit = decidingVisit ?? Self.visitContext(for: navigationType)
        decidingVisit = nil
        session?.noteRequestedLoad(url)
        queryGate.invalidateWaits()
        failHellos("stale", barrierOnly: true)
        disarmBarrier()
        handlers.request.failPending("stale")
        session?.holdAndResetDetectedMedia()
        if !provisionalArmed {
            committedProtection = captureProtection()
            provisionalArmed = true
        }
        provisionalGeneration &+= 1
        if provisionalGeneration == 0 { provisionalGeneration = 1 }
        provisionalNavigationID = nil
        expectMainFrameBind = true
        isMainFrameProvisional = true
        provisionalMainFrameURL = url
        resetBlockedRequests()
        applyStoredShields(for: url)
        if shields.shieldsEnabled {
            restoreContentRulesIfNeeded()
            rulesSuspensionPending = false
        } else if navigationType == .backForward {
            suspendContentRules()
            rulesSuspensionPending = false
        } else {
            rulesSuspensionPending = true
        }
        if shields.shieldsEnabled, shields.cookies == .all {
            purgeCookies(for: shields.host)
        }
        session?.resetReaderForNavigation()
        session?.applyStoredPageZoom(for: url)
        websiteDarkMode?.beginNavigation(url)
    }

    private func installScriptsForCurrentDocument(url: URL, displayedDocumentRunsScripts: Bool) async {
        scriptInstallTicket &+= 1
        let ticket = scriptInstallTicket
        let generation = provisionalGeneration
        let json: String
        let scriptletSource: String
        let mainFrameOrigin: String
        var clearsRecoveryOnCommit = false
        if shields.shieldsEnabled, EngineStore.shared.engine(for: shields.adsLevel) == nil {
            // Launch: hold this main-frame navigation briefly for the engine rather than build
            // the document without scriptlets. Past the bound, recovery reloads as before.
            await EngineStore.shared.waitForEngine(shields.adsLevel, timeout: .seconds(4))
            guard ticket == scriptInstallTicket, !isClosed else { return }
        }
        if shields.shieldsEnabled {
            if let engine = EngineStore.shared.engine(for: shields.adsLevel) {
                if let payload = await cosmeticPayload(for: url, engine: engine) {
                    guard ticket == scriptInstallTicket, !isClosed else { return }
                    clearsRecoveryOnCommit = displayedDocumentRunsScripts
                    json = payload.jsonLiteral(host: shields.host, recordsDiagnostics: recordsDiagnostics)
                    scriptletSource = payload.injectedScript
                    mainFrameOrigin = Self.mainFrameOrigin(for: url)
                } else {
                    guard ticket == scriptInstallTicket, !isClosed else { return }
                    documentBuiltWithoutEngine = true
                    let payload = decorate(.empty)
                    json = payload.jsonLiteral(host: shields.host, recordsDiagnostics: recordsDiagnostics)
                    scriptletSource = ""
                    mainFrameOrigin = Self.mainFrameOrigin(for: url)
                }
            } else {
                documentBuiltWithoutEngine = true
                let payload = decorate(.empty)
                json = payload.jsonLiteral(host: shields.host, recordsDiagnostics: recordsDiagnostics)
                scriptletSource = ""
                mainFrameOrigin = Self.mainFrameOrigin(for: url)
            }
        } else {
            if displayedDocumentRunsScripts {
                clearsRecoveryOnCommit = true
            }
            json = "null"
            scriptletSource = ""
            mainFrameOrigin = ""
        }
        guard ticket == scriptInstallTicket, !isClosed else { return }
        if clearsRecoveryOnCommit {
            recoveryClearGeneration = generation
        }
        BrowserScripts.rebuild(
            on: webView.configuration.userContentController,
            cosmeticPayloadJSON: json,
            scriptletSource: scriptletSource,
            mainFrameOrigin: mainFrameOrigin,
            blockEpoch: blockedRequestEpoch,
            documentID: documentID
        )
        await websiteDarkMode?.prepareScripts()
    }

    /// Waits for a query slot. A full gate does not install an empty payload.
    /// `nil` means the gate closed before a slot was free; the caller keeps recovery set.
    private func cosmeticPayload(for url: URL, engine: AdblockEngine) async -> CosmeticPayload? {
        guard await queryGate.acquire() else { return nil }
        defer { queryGate.end() }
        let hideFirstParty = shields.adsLevel == .aggressive
        let built = await ShieldQueryGate.offMain {
            CosmeticPayload.build(for: url, engine: engine, hideFirstPartyContent: hideFirstParty)
        }
        return decorate(built)
    }

    private func prepareSubframe(url: URL, preferences: WKWebpagePreferences) {
        preferences.allowsContentJavaScript = !shields.blockScripts
    }

    /// This site's Shields: a test tab runs the owner's app as it is, with none
    /// (mac-agent-bridge D34).
    private func resolvedShields(for url: URL) -> SiteShieldSettings {
        let resolved = SiteShields.resolved(for: url, context: shieldsOwnerContext)
        guard session?.agentTest != nil else { return resolved }
        var off = SiteShieldSettings.defaults(for: resolved.host)
        off.shieldsEnabled = false
        return off
    }

    private func applyStoredShields(for url: URL) {
        let resolved = resolvedShields(for: url)
        shields = resolved
        isBlockingEnabled = resolved.shieldsEnabled
    }

    private func decorate(_ payload: CosmeticPayload) -> CosmeticPayload {
        var payload = payload
        payload.fingerprinting = shields.fingerprinting.rawValue
        payload.cookies = shields.cookies.rawValue
        payload.farbling = FarblingSession.args(for: shields.host)
        return payload
    }

    private func resetBlockedRequests() {
        pendingIdentity = registry.mint()
        session?.noteBlockedOnThisPage(requests: 0, cosmetics: 0)
    }

    private func publishBlockCount() {
        guard !isClosed else { return }
        session?.noteBlockedOnThisPage(requests: blockedRequestCount, cosmetics: cosmeticHits)
        if let line = ShieldLogDecision(isPrivate: !recordsDiagnostics).line(
            "page network=\(blockedRequestCount) cosmetic=\(cosmeticHits)"
        ) {
            FilterLog.log("browser-shields", line)
        }
    }

    private func purgeCookies(for host: String) {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        store.getAllCookies { cookies in
            for cookie in cookies where PublicSuffix.cookie(cookie, belongsTo: host) {
                store.delete(cookie)
            }
        }
    }

    private func clearProvisionalNavigation() {
        isMainFrameProvisional = false
        provisionalMainFrameURL = nil
    }

    private func matchesMainProvisional(_ navigation: WKNavigation?) -> Bool {
        guard provisionalArmed, boundGeneration == provisionalGeneration, let navigation else { return false }
        guard let bound = provisionalNavigationID else { return false }
        return ObjectIdentifier(navigation) == bound
    }

    /// A matching provisional failure puts the committed document's rules, settings, and epoch back.
    private func finishProvisionalFailure(_ navigation: WKNavigation?) {
        guard shouldRestore(navigation) else {
            if !provisionalArmed {
                clearProvisionalNavigation()
                // A navigation Stop already undid can still report its start, which clears the
                // lock state; the committed document's comes back with its failure.
                session?.restoreCommittedConnectionSecurity()
            }
            return
        }
        returnToCommittedDocument()
    }

    /// The committed document stays: its rules, settings, epoch, security, zoom and Reader come
    /// back, and a document built before the engine existed reloads with it.
    private func returnToCommittedDocument() {
        unstartedMainFrameGeneration = nil
        restoreCommittedProtection()
        clearProvisionalNavigation()
        session?.restoreCommittedConnectionSecurity()
        session?.applyStoredPageZoom(for: committedMainFrameURL ?? webView.url)
        session?.probeReader()
        guard documentBuiltWithoutEngine, EngineStore.shared.engine(for: shields.adsLevel) != nil else { return }
        reloadWhenEngineReady = false
        DispatchQueue.main.async { [weak self] in
            self?.reloadForEngine()
        }
    }

    private func holdMainFramePolicy(
        _ preferences: WKWebpagePreferences,
        _ decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) -> HeldMainFramePolicy {
        let held = HeldMainFramePolicy(preferences: preferences, decisionHandler)
        heldMainFramePolicies.append(held)
        unstartedMainFrameGeneration = provisionalGeneration
        return held
    }

    private func cancelHeldMainFramePolicies() {
        let held = heldMainFramePolicies
        heldMainFramePolicies.removeAll()
        for policy in held {
            policy.answer(.cancel, policy.preferences)
        }
    }

    /// Takes `held` off the list. False when a Stop has already answered it.
    private func release(_ held: HeldMainFramePolicy) -> Bool {
        heldMainFramePolicies.removeAll { $0 === held }
        return !held.isAnswered
    }

    /// Stop (`BrowserSession.stop`), before WebKit's `stopLoading()` (connect-with-rain-ios 3.49).
    /// - WebKit doesn't cancel a decision Rain still holds or has parked (a popup waiting for its
    ///   rules), and the late `.allow` would start the navigation after Stop: these are answered
    ///   `.cancel` now.
    /// - A navigation Rain allowed that WebKit hasn't reported started gets no failure callback
    ///   after Stop when it was moving to another web process, so nothing would put the committed
    ///   document back. For that one the committed document returns here, as after a failed
    ///   provisional load, and its script install and visit kind are dropped.
    func cancelPendingMainFramePolicy() {
        cancelHeldMainFramePolicies()
        abandonConversions()
        discardPopupRetry()
        guard provisionalArmed, let unstarted = unstartedMainFrameGeneration,
              unstarted == provisionalGeneration else { return }
        scriptInstallTicket &+= 1
        provisionalVisit = nil
        returnToCommittedDocument()
    }

    private func shouldRestore(_ navigation: WKNavigation?) -> Bool {
        guard provisionalArmed, committedProtection != nil, let navigation else { return false }
        guard boundGeneration == provisionalGeneration, let bound = provisionalNavigationID else { return false }
        return ObjectIdentifier(navigation) == bound
    }

    private func captureProtection() -> ProtectionSnapshot {
        ProtectionSnapshot(
            shields: shields,
            isBlockingEnabled: isBlockingEnabled,
            rulesSuspended: rulesSuspended,
            committedURL: committedMainFrameURL,
            documentBuiltWithoutEngine: documentBuiltWithoutEngine
        )
    }

    private func restoreCommittedProtection() {
        rulesSuspensionPending = false
        queryGate.invalidateWaits()
        failHellos("stale", barrierOnly: true)
        disarmBarrier()
        handlers.request.failPending("stale")
        guard let snap = committedProtection else { return }
        websiteDarkMode?.restoreCommittedDocument()
        session?.undoDetectedMediaReset()
        shields = snap.shields
        isBlockingEnabled = snap.isBlockingEnabled
        committedMainFrameURL = snap.committedURL
        documentBuiltWithoutEngine = snap.documentBuiltWithoutEngine
        recoveryClearGeneration = 0
        committedProtection = nil
        provisionalArmed = false
        provisionalNavigationID = nil
        expectMainFrameBind = false
        if snap.isBlockingEnabled, !snap.rulesSuspended {
            rulesSuspended = false
            applyInstalledLists(listsWhileShieldsOn(), recordReplacement: false)
        } else {
            suspendContentRules()
        }
        publishBlockCount()
        guard let url = snap.committedURL else { return }
        if documentBuiltWithoutEngine, EngineStore.shared.engine(for: shields.adsLevel) != nil {
            return
        }
        let runsScripts = false
        Task { @MainActor in
            await self.installScriptsForCurrentDocument(url: url, displayedDocumentRunsScripts: runsScripts)
        }
    }

    private func engineBecameReady() {
        guard !isClosed else { return }
        guard EngineStore.shared.engine(for: shields.adsLevel) != nil else { return }
        handlers.request.resumeUnready()
        guard documentBuiltWithoutEngine else { return }
        if isMainFrameProvisional {
            reloadWhenEngineReady = true
            return
        }
        reloadForEngine()
    }

    private func scheduleEngineReloadIfNeeded() {
        guard reloadWhenEngineReady else { return }
        guard EngineStore.shared.engine(for: shields.adsLevel) != nil else { return }
        reloadWhenEngineReady = false
        DispatchQueue.main.async { [weak self] in
            self?.reloadForEngine()
        }
    }

    /// Recovery stays set until the reloaded document commits. A failure before commit retries.
    private func reloadForEngine() {
        guard !isClosed else { return }
        guard EngineStore.shared.engine(for: shields.adsLevel) != nil else { return }
        guard documentBuiltWithoutEngine else { return }
        if isMainFrameProvisional {
            reloadWhenEngineReady = true
            return
        }
        discardDownloadTrust()
        webView.reload()
    }

    /// A reload or any other programmatic navigation is not download consent.
    func discardDownloadTrust() {
        userStartedNextMainFrame = false
        mainFrameDownloadTrusted = false
    }

    private func commitProtectedDocumentIfNeeded() {
        guard recoveryClearGeneration != 0, recoveryClearGeneration == provisionalGeneration else { return }
        documentBuiltWithoutEngine = false
        recoveryClearGeneration = 0
    }

    private func isSameDocumentFragment(
        to url: URL,
        currentURL: URL?,
        navigationType: WKNavigationType,
        method: String?
    ) -> Bool {
        guard DocumentNavigation.isFragmentEligible(navigationType, method: method) else { return false }
        if Self.isFragmentOnlyChange(from: currentURL, to: url) { return true }
        return Self.isFragmentOnlyChange(from: committedMainFrameURL, to: url)
    }

    /// No window, including unit tests, stays selected. A group of one window does too.
    private func selectedTabShouldRefreshFilters() -> Bool {
        guard let window = webView.window else { return true }
        guard let group = window.tabGroup, group.windows.count > 1 else { return true }
        return group.selectedWindow === window
    }

    private static func isFragmentOnlyChange(from current: URL?, to next: URL?) -> Bool {
        guard let current, let next, current.fragment != next.fragment else { return false }
        func base(_ url: URL) -> String {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
            parts.fragment = nil
            return parts.string ?? ""
        }
        return base(current) == base(next)
    }

    /// `scheme://host[:port]`, lowercase. Default ports are omitted, matching `window.location.origin`.
    private static func mainFrameOrigin(for url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return "" }
        if let port = url.port {
            let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefault {
                return "\(scheme)://\(host):\(port)"
            }
        }
        return "\(scheme)://\(host)"
    }

    private static func registrableHost(for url: URL) -> String {
        let domain = PublicSuffix.registrableDomain(for: url)
        if !domain.isEmpty { return domain }
        return (url.host() ?? url.host ?? "").lowercased()
    }
}

extension BrowserRuntime: ShieldReportPage {
    var url: URL? { webView.url }

    var recordsDiagnostics: Bool { !createdPrivate }

    var queryGate: ShieldQueryGate { handlers.gate }

    func diagnosticLine(_ text: String) -> String? {
        ShieldLogDecision(isPrivate: !recordsDiagnostics).line(text)
    }

    func markEngineUnavailable() {
        guard shields.shieldsEnabled else { return }
        documentBuiltWithoutEngine = true
    }

    /// The adopted record, exposed for lifecycle assertions.
    var currentMainDocumentForTesting: DocumentRecord? { registry.currentMain.flatMap { registry.record($0) } }
    /// Read-only registry snapshot for ownership and eviction assertions.
    var registryForTesting: DocumentRegistry { registry }
    /// All parked hello and engine requests.
    var parkedCountForTesting: Int { waitingChildren.count + barrierWaiters.count + handlers.request.parkedCount }

    func existingDocument(_ id: UInt) -> DocumentRecord? { registry.record(id) }
    func main(of record: DocumentRecord) -> DocumentRecord? { registry.main(of: record) }

    private func refreshPolicy(_ main: DocumentRecord) {
        let resolved = resolvedShields(for: main.url)
        if resolved != main.shields || resolved.shieldsEnabled != main.isBlockingEnabled {
            main.shields = resolved
            main.isBlockingEnabled = resolved.shieldsEnabled
            main.revision += 1
        }
        if registry.currentMain == main.documentID, !isMainFrameProvisional {
            applyStoredShields(for: main.url)
            if main.isBlockingEnabled { restoreContentRulesIfNeeded() } else { suspendContentRules() }
        }
    }

    private func makeMain(_ pair: (epoch: UInt, documentID: UInt), url: URL) -> DocumentRecord {
        DocumentRecord(documentID: pair.documentID, epoch: pair.epoch, ownerID: pair.documentID,
                       isMainFrame: true, url: url,
                       shields: resolvedShields(for: url),
                       spent: registry.allowance(for: pair.documentID))
    }

    private func helloReply(_ record: DocumentRecord, main: DocumentRecord) -> HelloReply {
        HelloReply(document: record.documentID, owner: main.documentID,
                   active: main.isBlockingEnabled, revision: main.revision)
    }

    func hello(_ h: DocumentHello, frame: WKFrameInfo, reply: @escaping (HelloReply?, String?) -> Void) {
        guard !isClosed else { reply(nil, "closed"); return }
        let frameURL = FrameIdentity.frameURL(frame) ?? frame.request.url ?? URL(string: "about:blank")!
        if frame.isMainFrame {
            let main: DocumentRecord
            if h.restored, let id = h.document, let known = registry.record(id), known.isMainFrame {
                main = known
            } else if h.restored, let id = h.document, registry.wasIssued(id), h.owner == id {
                main = makeMain((id, id), url: frameURL)
            } else {
                let pair = pendingIdentity ?? registry.mint()
                main = makeMain(pair, url: frameURL)
            }
            main.isActive = true
            registry.adopt(main: main)
            queryGate.retainDocuments { registry.record($0) != nil }
            refreshPolicy(main)
            disarmBarrier()
            publishBlockCount()
            reply(helloReply(main, main: main), nil)
            releaseHellos(to: main)
            return
        }
        if let id = h.document, let record = registry.record(id), !record.isMainFrame,
           record.ownerID == h.owner, let main = registry.main(of: record) {
            record.isActive = true
            refreshPolicy(main)
            reply(helloReply(record, main: main), nil)
            return
        }
        if let owner = h.owner {
            if let main = registry.record(owner), main.isMainFrame {
                registerChild(url: frameURL, main: main, reply: reply)
            } else {
                parkHello(h, url: frameURL, reply: reply, barrier: false)
            }
        } else if adoptionBarrier != nil || currentMainDocumentForTesting == nil {
            parkHello(h, url: frameURL, reply: reply, barrier: true)
        } else if let main = currentMainDocumentForTesting {
            registerChild(url: frameURL, main: main, reply: reply)
        }
    }

    private func registerChild(url: URL, main: DocumentRecord, reply: @escaping (HelloReply?, String?) -> Void) {
        refreshPolicy(main)
        let pair = registry.mint()
        let child = DocumentRecord(documentID: pair.documentID, epoch: main.epoch,
                                   ownerID: main.documentID, isMainFrame: false, url: url,
                                   shields: main.shields, spent: main.spent)
        registry.add(child: child)
        queryGate.retainDocuments { registry.record($0) != nil }
        reply(helloReply(child, main: main), nil)
    }

    private func parkHello(_ hello: DocumentHello, url: URL,
                           reply: @escaping (HelloReply?, String?) -> Void, barrier: Bool) {
        guard (barrier ? barrierWaiters.count : waitingChildren.count) < 64 else { reply(nil, "busy"); return }
        let waiter = HelloWaiter(hello: hello, url: url, reply: reply)
        if barrier { barrierWaiters.append(waiter) } else { waitingChildren.append(waiter) }
        waiter.timer = Task { @MainActor [weak self, weak waiter] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, let waiter else { return }
            self.waitingChildren.removeAll { $0 === waiter }
            self.barrierWaiters.removeAll { $0 === waiter }
            waiter.settle(nil, "timeout")
        }
    }

    private func releaseHellos(to main: DocumentRecord) {
        let children = waitingChildren.filter { $0.hello.owner == main.documentID }
        waitingChildren.removeAll { $0.hello.owner == main.documentID }
        let ownerless = barrierWaiters; barrierWaiters.removeAll()
        for waiter in children + ownerless {
            waiter.timer?.cancel()
            registerChild(url: waiter.url, main: main) { value, error in waiter.settle(value, error) }
        }
    }

    private func failHellos(_ error: String, barrierOnly: Bool = false) {
        var pending = barrierWaiters; barrierWaiters.removeAll()
        if !barrierOnly { pending += waitingChildren; waitingChildren.removeAll() }
        for waiter in pending { waiter.settle(nil, error) }
    }

    private func disarmBarrier() {
        adoptionBarrier?.timer.cancel()
        adoptionBarrier = nil
        pendingIdentity = nil
    }

    private func armBarrier() {
        if rulesSuspensionPending { suspendContentRules(); rulesSuspensionPending = false }
        adoptionBarrier?.timer.cancel()
        pendingIdentity = pendingIdentity ?? registry.mint()
        let generation = provisionalGeneration
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, !self.isClosed,
                  self.adoptionBarrier?.generation == generation else { return }
            let pair = self.pendingIdentity ?? self.registry.mint()
            let main = self.makeMain(pair, url: self.webView.url ?? URL(string: "about:blank")!)
            self.registry.adopt(main: main)
            self.queryGate.retainDocuments { self.registry.record($0) != nil }
            self.refreshPolicy(main)
            self.disarmBarrier()
            self.publishBlockCount()
            self.releaseHellos(to: main)
        }
        adoptionBarrier = (generation, timer)
    }

    func noteBlockedQuery(url: URL, in main: DocumentRecord) {
        guard !isClosed, registry.record(main.documentID) === main else { return }
        let persisted = main.recordBlockedQuery(url, persists: persistsBlockCounts)
        if persisted > 0 { BrowserStats.add(persisted, from: self) }
        if registry.currentMain == main.documentID { publishBlockCount() }
    }

    /// Observed hints never change either page or persisted totals.
    func noteObservedBlockedLoad(url: URL, in main: DocumentRecord) {
        guard !isClosed, registry.record(main.documentID) === main else { return }
        main.blockedLoadURLs.insert(url.absoluteString)
    }

    func noteCosmeticHits(_ count: Int, in main: DocumentRecord) {
        guard !isClosed, registry.record(main.documentID) === main else { return }
        let persisted = main.recordCosmeticHits(count, persists: persistsBlockCounts)
        if persisted > 0 { BrowserStats.add(persisted, from: self) }
        if registry.currentMain == main.documentID { publishBlockCount() }
    }

    func noteCosmeticInjection(scriptlets: Int, record: DocumentRecord) {
        guard !isClosed, let main = registry.main(of: record), record.isMainFrame else { return }
        main.mainFrameScriptlets = max(0, min(scriptlets, ShieldArithmetic.maxDelta))
    }

    func runPageScriptlet(_ source: String, scriptletCount: Int, frameKey: String, in frame: WKFrameInfo, record: DocumentRecord) {
        guard !isClosed, let main = registry.main(of: record), !record.isMainFrame,
              main.subframeScriptletFrames[record.documentID] != frameKey else { return }
        // One entry per retained child; registry eviction and pagehide remove it.
        guard main.subframeScriptletFrames.count < max(0, DocumentRegistry.childCap)
                || main.subframeScriptletFrames[record.documentID] != nil else { return }
        main.subframeScriptletFrames[record.documentID] = frameKey
        let bounded = max(0, min(scriptletCount, ShieldArithmetic.maxDelta))
        guard bounded > 0 else { return }
        main.subframeScriptlets = ShieldArithmetic.saturatingAdd(main.subframeScriptlets, bounded)
        let program = PageScriptlet.program(source)
        webView.evaluateJavaScript(program, in: frame, in: .page) { _ in }
    }
}

@MainActor
private final class HelloWaiter {
    let hello: DocumentHello
    let url: URL
    let reply: (HelloReply?, String?) -> Void
    var timer: Task<Void, Never>?
    private var settled = false
    init(hello: DocumentHello, url: URL, reply: @escaping (HelloReply?, String?) -> Void) {
        self.hello = hello; self.url = url; self.reply = reply
    }
    func settle(_ value: HelloReply?, _ error: String?) {
        guard !settled else { return }
        settled = true; timer?.cancel(); timer = nil
        reply(value, error)
    }
}

extension BrowserRuntime: MediaReportPage {
    var mediaDocumentID: UInt { documentID }

    func acceptSidebarMedia(_ body: [String: Any], frame: WKFrameInfo) {
        guard !isClosed else { return }
        session?.sidebarMedia.receive(body, frame: frame)
    }

    func noteSidebarMediaFrame(_ frame: WKFrameInfo, path: [Int]) {
        guard !isClosed else { return }
        session?.sidebarMedia.noteFrame(frame, path: path)
    }

    func acceptDetectedMedia(_ media: DetectedMedia, frame: WKFrameInfo) {
        guard !isClosed else { return }
        session?.noteDetectedMedia(media, frame: frame)
    }

    /// Recovery observes the same handlers this runtime installed. A second handler set would miss them.
    func setDetectedMediaHandler(_ handler: ((DetectedMedia) -> Void)?) {
        handlers.onDetectedMedia = handler
    }
}

private struct ProtectionSnapshot {
    var shields: SiteShieldSettings
    var isBlockingEnabled: Bool
    var rulesSuspended: Bool
    var committedURL: URL?
    var documentBuiltWithoutEngine: Bool
}

private enum HistoryIdentity: Equatable {
    case none
    case object(ObjectIdentifier)
}
