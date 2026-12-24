// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// The per-site Shields presenter and controller logic, driven on fixture documents.
/// Only the presenter check depends on AppKit showing a real popover.
@MainActor
final class ShieldsPopoverTests: XCTestCase {
    private static let rules = """
    /news-listed.js
    /org-listed.js
    news.example.co.uk##.rain-ad
    news.example.co.uk##+js(set-constant, adConfig.enabled, false)
    example.org##.rain-ad
    example.org##+js(set-constant, adConfig.enabled, false)
    """

    private var directory: URL!
    private var sessions: [BrowserSession] = []
    private var controllers: [BrowserWindowController] = []
    private var shieldsHosts: [(window: NSWindow, controller: ShieldsPopoverController)] = []
    private var tempProfileIDs: [UUID] = []
    private var workspaces: [BrowserWorkspace] = []
    private var savedTabbing = false

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-shields-popover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        ContentRuleListIO.storeOverride = nil
        SiteShields.install(MemorySiteShieldSettingsStore())
        let resources = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let engine = try XCTUnwrap(AdblockEngine(rules: Self.rules))
        XCTAssertTrue(engine.useResources(json: resources))
        EngineStore.shared.engineOverride = engine
    }

    override func tearDown() async throws {
        for host in shieldsHosts {
            closeShields(host.controller)
            host.window.close()
        }
        shieldsHosts = []
        EngineStore.shared.engineOverride = nil
        EngineStore.shared.suppressEnginesForTesting = false
        ContentRuleListIO.storeOverride = nil
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        SiteShields.install(MemorySiteShieldSettingsStore())
        for workspace in workspaces {
            workspace.closeAll(recordClosedTabs: false)
        }
        workspaces = []
        for controller in controllers {
            controller.sealForTeardown()
        }
        controllers = []
        for session in sessions {
            session.close()
        }
        sessions = []
        for profileID in tempProfileIDs {
            try? await ProfileDataStores.removeWebsiteDataStore(for: profileID)
        }
        tempProfileIDs = []
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// One flow: open, count, off (reload + registrable-domain store + other site keeps protection),
    /// a level change persists, another profile keeps its own row on the same host, a private
    /// window change never persists, a late blocked request updates the open popover, and an
    /// empty page reads "Nothing blocked on this page yet".
    func testShieldsPopoverFlow() async throws {
        executionTimeAllowance = 600
        let library = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("shields.sqlite"))
        SiteShields.install(library.siteShields)
        let rule = try await compileListedRule()
        let newsURL = try XCTUnwrap(URL(string: "http://news.example.co.uk/story"))
        let orgURL = try XCTUnwrap(URL(string: "http://example.org/story"))
        let documents = [
            Self.key(newsURL): Data(Self.adPage(listedPath: "/news-listed.js").utf8),
            Self.key(orgURL): Data(Self.adPage(listedPath: "/org-listed.js").utf8),
        ]

        // A second tab on another host stays protected throughout.
        let org = makeSession(orgURL, documents: documents, rules: rule)
        org.activate()
        let orgRuntime = try XCTUnwrap(org.runtime)
        let orgBlocked = await waitUntil { orgRuntime.injectedScriptletCount >= 1 }
        XCTAssertTrue(orgBlocked, "org tab never blocked")

        let news = makeSession(newsURL, documents: documents, rules: rule)
        let controller = BrowserWindowController(session: news)
        controllers.append(controller)
        WindowOrdering.makeKeyAndOrderFront(controller.window)
        controller.activate()
        let runtime = try XCTUnwrap(news.runtime)
        let blocked = await waitUntil {
            runtime.blockedRequestCount >= 1 && runtime.injectedScriptletCount >= 1
                && !runtime.webView.isLoading && !news.isPageLoading
        }
        XCTAssertTrue(blocked, "news fixture did not block")

        // 1. Button state follows the committed page even when the toolbar is unrealized.
        let button = try shieldsButton(on: controller)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.accessibilityLabel(), "Shields")
        XCTAssertEqual(button.accessibilityValue() as? String, "On")
        XCTAssertEqual(button.contentTintColor, controller.toolbarAddress.chromeForeground)
        XCTAssertEqual(try XCTUnwrap(button.image?.tiffRepresentation),
                       try XCTUnwrap(ChromeButton.symbol("shield", label: "Shields", pointSize: ChromeTokens.Arc.fieldGlyph)?.tiffRepresentation))
        let popover = try await presentShields(on: controller)
        let presentedShields = try XCTUnwrap(popover.contentViewController as? ShieldsPopoverController)
        XCTAssertEqual(presentedShields.hostLabel.textColor, .labelColor)
        XCTAssertEqual(presentedShields.countLabel.textColor, .labelColor)
        XCTAssertEqual(presentedShields.countDetail.textColor, .secondaryLabelColor)
        popover.performClose(nil)
        let presenterClosed = await waitUntil { !popover.isShown && !presentedShields.isShown }
        XCTAssertTrue(presenterClosed, "presenter did not close and disarm observation")

        // Controller behavior uses a concealed view host and the real delegate callbacks.
        let shields = hostShields(for: news)

        // 2. The count reads at least 1.
        let counted = await waitUntil {
            shields.countLabel.stringValue.hasSuffix("blocked on this page")
                && shields.countDetail.stringValue == "1 request · 1 element"
        }
        XCTAssertTrue(counted, "count read \(shields.countLabel.stringValue)")
        XCTAssertEqual(shields.countDetail.stringValue, "1 request · 1 element")
        let digits = shields.countLabel.stringValue.split(separator: " ").first.flatMap { Int($0) } ?? 0
        XCTAssertGreaterThanOrEqual(digits, 1)

        // Closing invalidates even a queued observation callback. Use an unactivated
        // session here: the live runtime owns news's count and can replace an injected
        // value with a real block report while the main queue drains below.
        let lifecycleSession = BrowserSession(committedURL: newsURL)
        sessions.append(lifecycleSession)
        lifecycleSession.noteBlockedOnThisPage(digits)
        let lifecycleShields = hostShields(for: lifecycleSession)
        lifecycleSession.noteBlockedOnThisPage(digits + 1)
        closeShields(lifecycleShields)
        let closedLabel = lifecycleShields.countLabel.stringValue
        lifecycleSession.noteBlockedOnThisPage(digits + 3)
        // Drain the main-queue observation callback before checking that closing
        // invalidated it; yielding alone does not guarantee that it has run.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(lifecycleShields.countLabel.stringValue, closedLabel, "closed popover observed a page change")
        XCTAssertEqual(lifecycleSession.blockedOnThisPage, digits + 3, "closed-session count was replaced")
        lifecycleShields.popoverDidShow(Notification(name: NSPopover.didShowNotification))
        // Presentation must refresh synchronously, before any live observer runs.
        XCTAssertEqual(
            lifecycleShields.countLabel.stringValue, "\(digits + 3) blocked on this page",
            "reopened popover did not read changes made while closed"
        )
        lifecycleSession.noteBlockedOnThisPage(digits)
        let observedAfterReopen = await waitUntil {
            lifecycleShields.countLabel.stringValue == "\(digits) blocked on this page"
        }
        XCTAssertTrue(observedAfterReopen, "reopened popover did not observe the page")
        closeShields(lifecycleShields)
        XCTAssertTrue(shields.isShown, "controller stopped observing before loading checks")

        // Loading hides the retained count; a provisional failure reveals it again.
        news.beginProvisional()
        let quietWhileLoading = await waitUntil {
            shields.countLabel.stringValue == "Nothing blocked on this page yet"
        }
        XCTAssertTrue(quietWhileLoading)
        runtime.webView(runtime.webView, didFailProvisionalNavigation: nil, withError: URLError(.cannotConnectToHost))
        // Metadata KVO can still arrive after failure. It must not turn loading back on,
        // and progress at zero must not hide the retained document's count.
        news.sync(from: runtime.webView)
        news.progress = 0
        let restoredAfterFailure = await waitUntil {
            shields.countLabel.stringValue == "\(runtime.blockedOnThisPage) blocked on this page"
        }
        XCTAssertTrue(restoredAfterFailure, "failed load left the retained page in the loading state")

        // Cancellation and policy interruption are quiet failures, but still terminal.
        for error in [URLError(.cancelled) as NSError, NSError(domain: "WebKitErrorDomain", code: 102)] {
            runtime.webView(runtime.webView, didStartProvisionalNavigation: nil)
            runtime.webView(runtime.webView, didFailProvisionalNavigation: nil, withError: error)
            news.sync(from: runtime.webView)
            let retainedCount = await waitUntil {
                shields.countLabel.stringValue == "\(runtime.blockedOnThisPage) blocked on this page"
            }
            XCTAssertTrue(retainedCount, "a quiet failure hid the retained count")
        }
        runtime.webView(runtime.webView, didStartProvisionalNavigation: nil)
        runtime.webView(runtime.webView, didFail: nil, withError: URLError(.networkConnectionLost))
        let retainedAfterCommittedFailure = await waitUntil {
            shields.countLabel.stringValue == "\(runtime.blockedOnThisPage) blocked on this page"
        }
        XCTAssertTrue(retainedAfterCommittedFailure)
        runtime.webView(runtime.webView, didStartProvisionalNavigation: nil)
        runtime.webViewWebContentProcessDidTerminate(runtime.webView)
        news.sync(from: runtime.webView)
        let retainedAfterTermination = await waitUntil {
            shields.countLabel.stringValue == "\(runtime.blockedOnThisPage) blocked on this page"
        }
        XCTAssertTrue(retainedAfterTermination)

        // 3. Shields off: the page reloads and the registrable domain is stored.
        let epoch = runtime.blockedRequestEpoch
        shields.shieldSwitch.state = .off
        shields.shieldSwitch.sendAction(shields.shieldSwitch.action, to: shields.shieldSwitch.target)
        let stored = try await library.siteShield(for: "example.co.uk")
        XCTAssertEqual(stored?.host, "example.co.uk")
        XCTAssertEqual(stored?.shieldsEnabled, false)
        let subdomainRow = try await library.siteShield(for: "news.example.co.uk")
        XCTAssertNil(subdomainRow)
        let reloaded = await waitUntil {
            !runtime.webView.isLoading
                && runtime.blockedRequestEpoch != epoch
                && runtime.injectedScriptletCount == 0
        }
        XCTAssertTrue(reloaded, "turning Shields off did not reload the page")
        let toolbarOff = await waitUntil { button.accessibilityValue() as? String == "Off" }
        XCTAssertTrue(toolbarOff, "the toolbar did not observe the Shields settings revision")
        XCTAssertEqual(button.contentTintColor, controller.toolbarAddress.chromeForeground.withAlphaComponent(0.55))
        XCTAssertEqual(shields.hostLabel.textColor, .labelColor)
        XCTAssertEqual(shields.countLabel.textColor, .labelColor)
        XCTAssertEqual(shields.countDetail.textColor, .secondaryLabelColor)
        XCTAssertEqual(try XCTUnwrap(button.image?.tiffRepresentation),
                       try XCTUnwrap(ChromeButton.symbol("shield.slash", label: "Shields", pointSize: ChromeTokens.Arc.fieldGlyph)?.tiffRepresentation))
        // The other site keeps its protection.
        XCTAssertGreaterThanOrEqual(orgRuntime.injectedScriptletCount, 1)

        // 4. A level change persists. Default is aggressive; pick standard.
        shields.shieldSwitch.state = .on
        shields.shieldSwitch.sendAction(shields.shieldSwitch.action, to: shields.shieldSwitch.target)
        shields.adsPopUp.selectItem(at: 0)
        shields.adsPopUp.sendAction(shields.adsPopUp.action, to: shields.adsPopUp.target)
        let storedLevel = try await library.siteShield(for: "example.co.uk")
        XCTAssertEqual(storedLevel?.shieldsEnabled, true)
        XCTAssertEqual(storedLevel?.adsLevel, .standard)
        // Turning Shields back on reloaded the page; wait for its protection to return.
        let newsProtectedAgain = await waitUntil {
            runtime.blockedRequestCount >= 1 && runtime.injectedScriptletCount >= 1
        }
        XCTAssertTrue(newsProtectedAgain, "re-enabling Shields did not restore protection")

        closeShields(shields)

        // 5. Another profile keeps its own row on the same host: Work turns Shields off,
        // Personal's stored row is untouched, and Personal's matching tab never reloads.
        let work = try await library.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        tempProfileIDs.append(work.id)
        let workSession = BrowserSession(
            committedURL: newsURL,
            browsingContext: BrowsingContext(mode: .normal, profileID: work.id),
            rulesLoader: { _ in [rule] },
            webViewFactory: { configuration in
                let webView = PopoverFixtureWebView(
                    frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration
                )
                webView.documents = documents
                return webView
            }
        )
        sessions.append(workSession)
        let workController = BrowserWindowController(session: workSession)
        controllers.append(workController)
        workController.activate()
        let workRuntime = try XCTUnwrap(workSession.runtime)
        let workBlocked = await waitUntil {
            workRuntime.blockedRequestCount >= 1 && workRuntime.injectedScriptletCount >= 1
        }
        XCTAssertTrue(workBlocked, "profile B never blocked")
        // Hidden Playlist recovery uses Work's Shields and receives only Work's
        // matching reloads, even though it has no BrowserSession.
        let recovery = BrowserRuntime(
            hidden: .nonPersistent(), profileID: work.id,
            rulesLoader: { _ in [rule] },
            webViewFactory: { configuration in
                let webView = PopoverFixtureWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                webView.documents = documents
                return webView
            }
        )
        defer { recovery.close() }
        let recoveryStarted = await recovery.loadWhenProtected(newsURL)
        XCTAssertTrue(recoveryStarted)
        let recoveryProtected = await waitUntil {
            recovery.blockedRequestCount >= 1 && !recovery.webView.isLoading
        }
        XCTAssertTrue(recoveryProtected)
        let recoveryEpoch = recovery.blockedRequestEpoch
        let personalEpoch = runtime.blockedRequestEpoch
        let workEpoch = workRuntime.blockedRequestEpoch

        let workShields = hostShields(for: workSession)
        // Work has no stored row yet, so the switch reads the profile default: on.
        XCTAssertEqual(workShields.shieldSwitch.state, .on)
        workShields.shieldSwitch.state = .off
        workShields.shieldSwitch.sendAction(workShields.shieldSwitch.action, to: workShields.shieldSwitch.target)

        let workRow = try library.siteShields.fetch(profileID: work.id, host: "example.co.uk")
        XCTAssertEqual(workRow?.shieldsEnabled, false)
        let personalRow = try await library.siteShield(for: "example.co.uk")
        XCTAssertEqual(personalRow?.shieldsEnabled, true)
        XCTAssertEqual(personalRow?.adsLevel, .standard)

        let workUnblocked = await waitUntil {
            !workRuntime.webView.isLoading
                && workRuntime.blockedRequestEpoch != workEpoch
                && workRuntime.injectedScriptletCount == 0
        }
        XCTAssertTrue(workUnblocked, "turning Work's Shields off did not reload its tab")
        XCTAssertEqual(runtime.blockedRequestEpoch, personalEpoch, "Personal's matching tab reloaded")
        let recoveryReloaded = await waitUntil {
            recovery.blockedRequestEpoch != recoveryEpoch
                && !recovery.webView.isLoading && !recovery.shields.shieldsEnabled
        }
        XCTAssertTrue(recoveryReloaded, "Work's hidden recovery did not reload with Work's Shields")
        let recoveryWorkEpoch = recovery.blockedRequestEpoch
        var personalSettings = try XCTUnwrap(library.siteShields.siteShield(
            for: "example.co.uk", profileID: BrowserProfile.personalID
        ))
        personalSettings.adsLevel = .aggressive
        SiteShields.setShields(personalSettings, forHost: "example.co.uk", context: news.browsingContext)
        let personalReloaded = await waitUntil {
            runtime.blockedRequestEpoch != personalEpoch && !runtime.webView.isLoading
        }
        XCTAssertTrue(personalReloaded)
        XCTAssertEqual(recovery.blockedRequestEpoch, recoveryWorkEpoch, "Personal reloaded Work's hidden recovery")
        closeShields(workShields)

        // 6. A private window keeps the change out of the persistent store.
        let privateWorkspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(
                id: id,
                committedURL: orgURL,
                browsingContext: BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [rule] },
                webViewFactory: { configuration in
                    let webView = PopoverFixtureWebView(
                        frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration
                    )
                    webView.documents = documents
                    return webView
                }
            )
        })
        workspaces.append(privateWorkspace)
        let privateController = try privateWorkspace.newWindow()
        controllers.append(privateController)
        let privateSession = privateController.session
        let privateReady = await waitUntil {
            (privateSession.runtime?.injectedScriptletCount ?? 0) >= 1
        }
        XCTAssertTrue(privateReady, "private tab never blocked")
        let privateShields = hostShields(for: privateSession)
        privateShields.cookiesPopUp.selectItem(at: 1)
        privateShields.cookiesPopUp.sendAction(privateShields.cookiesPopUp.action, to: privateShields.cookiesPopUp.target)
        closeShields(privateShields)
        privateWorkspace.closeAll(recordClosedTabs: false)
        controllers.removeAll { $0 === privateController }
        workspaces.removeAll { $0 === privateWorkspace }
        // Nothing persisted, before and after the window closed.
        let orgRow = try await library.siteShield(for: "example.org")
        XCTAssertNil(orgRow)
        XCTAssertNil(library.siteShields.siteShield(for: "example.org", profileID: BrowserProfile.personalID))

        // 7. A blocked request that lands after the document loads updates the open popover.
        let delayedURL = try XCTUnwrap(URL(string: "http://news.example.co.uk/delayed"))
        var delayedDocuments = documents
        delayedDocuments[Self.key(delayedURL)] = Data(Self.delayedAdPage().utf8)
        let delayed = makeSession(delayedURL, documents: delayedDocuments, rules: rule)
        let delayedController = BrowserWindowController(session: delayed)
        controllers.append(delayedController)
        WindowOrdering.makeKeyAndOrderFront(delayedController.window)
        delayedController.activate()
        let delayedRuntime = try XCTUnwrap(delayed.runtime)
        let delayedLoaded = await waitUntil {
            delayedRuntime.webView.url == delayedURL && !delayedRuntime.webView.isLoading
                && !delayed.isPageLoading
        }
        XCTAssertTrue(delayedLoaded)
        let delayedShields = hostShields(for: delayed)
        let requestsBefore = delayedRuntime.blockedRequestCount
        let totalBefore = delayedRuntime.blockedOnThisPage
        // Trigger after load and after opening, so initial navigation/cosmetics cannot
        // satisfy the assertion intended to protect live count observation.
        _ = try await delayedRuntime.webView.evaluateJavaScript("window.triggerDelayedAd()")
        let countedLive = await waitUntil {
            delayedRuntime.blockedRequestCount > requestsBefore
                && delayedRuntime.blockedOnThisPage > totalBefore
                && delayedShields.countLabel.stringValue == "\(delayedRuntime.blockedOnThisPage) blocked on this page"
        }
        XCTAssertTrue(
            countedLive,
            "the open popover did not pick up the delayed block; label: \(delayedShields.countLabel.stringValue)"
        )
        closeShields(delayedShields)

        // 8. No page: the counter reads "Nothing blocked on this page yet".
        let empty = BrowserSession(
            rulesLoader: { _ in [rule] },
            webViewFactory: { configuration in
                PopoverFixtureWebView(
                    frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration
                )
            }
        )
        sessions.append(empty)
        // Switching to the start page hides the same toolbar button and disables the menu.
        controller.rebind(empty, showsCatalogTab: true)
        XCTAssertTrue(button.isHidden)
        let shieldsMenuItem = NSMenuItem(title: "Shields for This Site…",
                                        action: #selector(BrowserWindowController.showShieldsForThisSite(_:)),
                                        keyEquivalent: "")
        XCTAssertFalse(controller.validateUserInterfaceItem(shieldsMenuItem))
        controller.showShieldsForThisSite(nil)
        XCTAssertNil(controller.shieldsPopover)
        controller.rebind(org, showsCatalogTab: true)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.accessibilityValue() as? String, "On")
        // Address changes also refresh visibility without rebinding the toolbar.
        org.replaceCommittedURL(nil)
        let hiddenAfterNavigation = await waitUntil { button.isHidden }
        XCTAssertTrue(hiddenAfterNavigation)
        org.replaceCommittedURL(orgURL)
        let shownAfterNavigation = await waitUntil { !button.isHidden }
        XCTAssertTrue(shownAfterNavigation)
        let emptyShields = hostShields(for: empty)
        let emptyCount = await waitUntil {
            emptyShields.countLabel.stringValue == "Nothing blocked on this page yet"
        }
        XCTAssertTrue(emptyCount, "empty page did not show the quiet count")
        XCTAssertFalse(emptyShields.shieldSwitch.isEnabled)
        XCTAssertFalse(emptyShields.adsPopUp.isEnabled)
        XCTAssertFalse(emptyShields.fingerprintingPopUp.isEnabled)
        XCTAssertFalse(emptyShields.cookiesPopUp.isEnabled)
        closeShields(emptyShields)
    }

    /// Regression: a committed HTTP document keeps its warning through same-document
    /// navigation and provisional failure, and a narrow address field reserves the complete indicator.
    func testConnectionInfoFlow() async throws {
        let rule = try await compileListedRule()
        let url = try XCTUnwrap(URL(string: "http://a-long-host-for-connection-security.a-long-subdomain.example.org/connection"))
        let session = makeSession(url, documents: [
            Self.key(url): Data("<html><title>Connection fixture</title><body>Fixture</body></html>".utf8),
        ], rules: rule)
        XCTAssertEqual(session.connectionSecurity, .none, "restored metadata is not a committed document")
        XCTAssertEqual(ConnectionSecurity.state(
            for: URL(string: "https://example.org"), isCommitted: false, isProvisional: true,
            serverTrust: nil, hasOnlySecureContent: true
        ), .none)
        XCTAssertEqual(ConnectionSecurity.state(
            for: URL(string: "https://example.org"), isCommitted: true, isProvisional: true,
            serverTrust: nil, hasOnlySecureContent: true
        ), .none, "a provisional load cannot inherit a committed document's lock")
        XCTAssertEqual(ConnectionSecurity.state(
            for: URL(string: "https://example.org"), isCommitted: true, isProvisional: false,
            serverTrust: nil, hasOnlySecureContent: true
        ), .notSecure, "HTTPS without committed trust must not show a lock")
        session.activate()
        let loaded = await waitUntil {
            session.webView?.url == url && !session.isPageLoading
                && session.connectionSecurity == .notSecure
        }
        XCTAssertTrue(loaded)
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        // A provisional load clears the session's state until commit; the label follows it.
        session.beginProvisional()
        session.noteLoadingChanged(false)
        session.restoreCommittedConnectionSecurity()
        XCTAssertEqual(session.connectionSecurity, .notSecure)

        _ = try await session.webView?.evaluateJavaScript("location.hash = 'connection-fragment'")
        let fragmentChanged = await waitUntil { session.webView?.url?.fragment == "connection-fragment" }
        XCTAssertTrue(fragmentChanged)
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        _ = try await session.webView?.evaluateJavaScript("history.pushState({}, '', '/changed#push'); history.replaceState({}, '', '/changed#replace')")
        let historyChanged = await waitUntil { session.webView?.url?.fragment == "replace" }
        XCTAssertTrue(historyChanged)
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        let popover = hostShields(for: session)
        XCTAssertEqual(popover.connectionTitle.stringValue, "Connection is not secure")
        XCTAssertTrue(popover.certificateButton.isHidden)

        // Regression: a failed provisional load discarded the still-visible HTTP
        // document's warning indefinitely. Use a closed loopback port for a real failure.
        let survivingURL = try XCTUnwrap(session.webView?.url)
        let closedServer = try PlaylistFixtureServer()
        let refusedPort = closedServer.port
        closedServer.stop()
        let refusedURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(refusedPort)/connection-failure"))
        session.webView?.load(URLRequest(url: refusedURL))
        let failed = await waitUntil { session.loadError != nil && !session.isPageLoading }
        XCTAssertTrue(failed, "refused provisional load did not fail")
        XCTAssertEqual(session.webView?.url, survivingURL)
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        let survivingTitle = try await session.webView?.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(survivingTitle, "Connection fixture")
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        let connectionRestored = await waitUntil {
            !popover.connectionTitle.isHidden && popover.connectionTitle.stringValue == "Connection is not secure"
        }
        XCTAssertTrue(connectionRestored)

        session.webView?.load(URLRequest(url: try XCTUnwrap(URL(string: "about:blank"))))
        let blank = await waitUntil {
            session.webView?.url?.absoluteString == "about:blank" && !session.isPageLoading
                && session.connectionSecurity == .none
        }
        XCTAssertTrue(blank)
        XCTAssertNil(session.serverTrust)
        closeShields(popover)

        let start = BrowserSession(rulesLoader: { _ in [rule] })
        sessions.append(start)
        XCTAssertEqual(start.connectionSecurity, .none)
    }

    private func hostShields(for session: BrowserSession) -> ShieldsPopoverController {
        let shields = ShieldsPopoverController(session: session, openSettings: {})
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 300),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = shields
        WindowOrdering.orderFrontRegardless(window)
        shieldsHosts.append((window, shields))
        shields.popoverDidShow(Notification(name: NSPopover.didShowNotification))
        XCTAssertTrue(shields.isShown, "controller did not arm observation")
        return shields
    }

    private func closeShields(_ shields: ShieldsPopoverController) {
        shields.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        XCTAssertFalse(shields.isShown, "controller did not disarm observation")
    }

    private func presentShields(on controller: BrowserWindowController) async throws -> NSPopover {
        // Transient popovers can dismiss immediately in the inactive accessory test
        // host. Use the production presenter and real AppKit delegate notifications.
        controller.shieldsPopoverBehaviorForTesting = .applicationDefined
        let button = try shieldsButton(on: controller)
        XCTAssertFalse(button.isHidden)
        // Regression: an unrealized toolbar button has no window. Exercise the
        // production presenter with a detached button regardless of host activation.
        let detachedButton = NSButton()
        XCTAssertNil(detachedButton.window)
        controller.presentShields(relativeTo: detachedButton.bounds, of: detachedButton)
        let fallback = try XCTUnwrap(controller.shieldsPopover)
        let content = try XCTUnwrap(controller.window?.contentView)
        XCTAssertTrue(controller.shieldsPopoverAnchorViewForTesting === content)
        XCTAssertNotNil(content.window)
        let window = try XCTUnwrap(controller.window)
        let layoutBounds = content.convert(window.contentLayoutRect, from: nil).intersection(content.bounds)
        XCTAssertTrue(layoutBounds.contains(fallback.positioningRect))
        let fallbackShown = await waitUntil { fallback.isShown }
        XCTAssertTrue(fallbackShown, "windowless anchor did not fall back to the content view")
        fallback.performClose(nil)
        let fallbackClosed = await waitUntil { !fallback.isShown }
        XCTAssertTrue(fallbackClosed)

        // Invoke the shared toolbar/menu/command action directly; performClick
        // depends on toolbar realization and pumps a nested AppKit event loop.
        controller.focusAddress()
        let editing = await waitUntil { controller.commandBarFieldIsFocused }
        XCTAssertTrue(editing)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.layer?.opacity, 1)
        // With the field raised, Shields opens from its glyph.
        button.sendAction(button.action, to: button.target)
        let raisedPopover = try XCTUnwrap(controller.shieldsPopover)
        XCTAssertTrue(controller.shieldsPopoverAnchorViewForTesting === button)
        XCTAssertEqual(raisedPopover.positioningRect, button.bounds)
        raisedPopover.performClose(nil)
        let raisedClosed = await waitUntil { !raisedPopover.isShown }
        XCTAssertTrue(raisedClosed)
        controller.toolbarAddress.endEditing()
        let idle = await waitUntil { !controller.commandBarFieldIsFocused && controller.addressPresentation == .away }
        XCTAssertTrue(idle)
        // With the field away, the menu command anchors at the page's top-trailing corner.
        controller.showShieldsForThisSite(nil)
        let popover = try XCTUnwrap(controller.shieldsPopover)
        let shields = try XCTUnwrap(popover.contentViewController as? ShieldsPopoverController)
        let shown = await waitUntil { popover.isShown && shields.isShown }
        XCTAssertTrue(shown, "popover did not show and arm observation")
        let anchor = try XCTUnwrap(controller.shieldsPopoverAnchorViewForTesting)
        XCTAssertTrue(anchor.isDescendant(of: controller.libraryPageHostForTesting))
        XCTAssertFalse(anchor.isHiddenOrHasHiddenAncestor)
        let host = controller.libraryPageHostForTesting
        let corner = anchor.convert(anchor.bounds, to: host)
        XCTAssertGreaterThan(corner.midX, host.bounds.midX, "the anchor sits at the page's trailing side")
        return try XCTUnwrap(shown ? popover : nil)
    }

    private func shieldsButton(on controller: BrowserWindowController) throws -> NSButton {
        controller.toolbarAddress.shieldsButton
    }

    private func makeSession(_ url: URL, documents: [String: Data], rules: WKContentRuleList) -> BrowserSession {
        let session = BrowserSession(
            committedURL: url,
            rulesLoader: { _ in [rules] },
            webViewFactory: { configuration in
                let webView = PopoverFixtureWebView(
                    frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration
                )
                webView.documents = documents
                return webView
            }
        )
        sessions.append(session)
        return session
    }

    private func compileListedRule() async throws -> WKContentRuleList {
        let storeURL = directory.appendingPathComponent("rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        let store = try XCTUnwrap(WKContentRuleListStore(url: storeURL))
        ContentRuleListIO.storeOverride = store
        let json = #"[{"trigger":{"url-filter":"listed\\.js"},"action":{"type":"block"}}]"#
        try await ContentRuleListIO.compile(identifier: "rain.popover.listed", json: json)
        let lookedUp = await ContentRuleListIO.lookUp(identifier: "rain.popover.listed")
        return try XCTUnwrap(lookedUp)
    }

    private func waitUntil(timeoutSeconds: Double = 12, _ predicate: () -> Bool) async -> Bool {
        let attempts = Int(timeoutSeconds / 0.05)
        for _ in 0..<attempts {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return predicate()
    }

    private static func adPage(listedPath: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>fixture</title></head><body>
        <div class="rain-ad" id="ad">ad</div>
        <script>window.adConfig = window.adConfig || {}; window.adConfig.enabled = true;</script>
        <script src="\(listedPath)"></script>
        <script>fetch("\(listedPath)").catch(function(){});</script>
        </body></html>
        """
    }

    /// The blocked subresource arrives after the document loads, so a test can hold
    /// the popover open across the first count.
    private static func delayedAdPage() -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>delayed</title></head><body>
        <div class="rain-ad">ad</div>
        <script>window.triggerDelayedAd = function(){ setTimeout(function(){ fetch("/org-listed.js").catch(function(){}); }, 250); };</script>
        </body></html>
        """
    }

    private static func key(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }
}

/// Serves only the main documents from memory; subresources fail offline, which is fine —
/// the engine blocks them before any fetch while Shields is on.
@MainActor
private final class PopoverFixtureWebView: WKWebView {
    var documents: [String: Data] = [:]
    private var simulating = false

    override func load(_ request: URLRequest) -> WKNavigation? {
        guard !simulating, let url = request.url, let data = documents[Self.key(url)] else {
            return super.load(request)
        }
        simulating = true
        defer { simulating = false }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        ) else {
            return super.load(request)
        }
        return loadSimulatedRequest(request, response: response, responseData: data)
    }

    override func reload() -> WKNavigation? {
        guard let url = self.url, documents[Self.key(url)] != nil else { return super.reload() }
        return load(URLRequest(url: url))
    }

    private static func key(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }
}
