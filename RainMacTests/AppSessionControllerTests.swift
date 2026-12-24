// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Launch, quit, and a hostile session file. Web loads stay inside `QuietWebView`.
/// Each test deletes only its own temp directory.
@MainActor
final class AppSessionControllerTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private final class OpenCommandWebView: WKWebView {
        var lastRequestURL: URL?
        override func load(_ request: URLRequest) -> WKNavigation? {
            lastRequestURL = request.url
            guard request.url?.host == "127.0.0.1" else { return nil }
            return super.load(request)
        }
    }

    private final class OpenCommandDialogPresenter: PageDialogPresenting {
        var requests: [PageDialogRequest] = []
        var onPresent: (() -> Void)?

        func present(_ request: PageDialogRequest, in window: NSWindow,
                     answer: @escaping (PageDialogResponse) -> Void) -> () -> Void {
            requests.append(request)
            onPresent?()
            answer(PageDialogResponse())
            return {}
        }
    }

    @MainActor
    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        func park() async {
            await withCheckedContinuation { continuation in
                if opened {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }

        func release() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private final class ConstructedIDs {
        var value: [UUID] = []
    }

    private struct HistoryWriteFailure: Error {}

    private var savedTabbing = false
    private var root: URL?
    private var workspaces: [BrowserWorkspace] = []
    private var observationTasks: [Task<Void, Never>] = []
    private var gates: [Gate] = []

    /// Names the type, with its module, of any error a failure carries, and prints where it was
    /// recorded. The system's `InvalidTransition { idle → failed(deinit) }` has been this file's
    /// history test's only failure, and once replaced `SpaceOperationsTests`' own error
    /// (mac-qa-gate 4.1). The next hit here says where it came from.
    override func record(_ issue: XCTIssue) {
        var issue = issue
        if let error = issue.associatedError {
            issue.compactDescription += " [error type: \(String(reflecting: type(of: error)))]"
            print("Recorded \(issue.compactDescription)\n" + Thread.callStackSymbols.joined(separator: "\n"))
        }
        super.record(issue)
    }

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory
    }

    override func tearDown() async throws {
        gates.forEach { $0.release() }
        gates = []
        let observations = observationTasks
        observationTasks = []
        observations.forEach { $0.cancel() }
        for workspace in workspaces {
            workspace.closeAll(recordClosedTabs: false)
        }
        workspaces = []
        await Task.yield()
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    /// Missing file, two spaces, a quit that waits for a held history record, relaunch, then an empty document.
    func testLaunchBrowseQuitAndRelaunch() async throws {
        let namedGroup = UUID()
        let catalog = LibrarySpaceCatalog(
            profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
            groups: [BrowserTabGroup(id: namedGroup, profileID: BrowserProfile.personalID, name: "Reading")],
            appearances: []
        )
        let url = try fileURL("session.json")
        // Autosaves wait out the test, so only a flush publishes this file.
        let store = SessionStoreOf<SessionSnapshot2>(fileURL: url, debounceNanoseconds: 60_000_000_000)
        let recordGate = makeGate()
        var visits: [URL] = []
        let quitRetried = expectation(description: "the quit retried the held history record")
        let library = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { page, _, _, _ in
                    visits.append(page)
                    // The first write fails and holds the queue. Only a drain retries it.
                    if visits.count == 1 { throw HistoryWriteFailure() }
                    quitRetried.fulfill()
                    await recordGate.park()
                },
                updateTitle: { _, _, _ in },
                history: { _, _, _ in [] },
                clearHistory: { _ in }
            )
        }
        let workspace = makeWorkspace(catalog: catalog, library: library, constructed: ConstructedIDs())
        let bridge = AppSessionController(workspace: workspace, store: store)

        bridge.reopenFromDock()
        bridge.reopenFromDock()
        await bridge.start()
        await bridge.start()
        XCTAssertEqual(workspace.controllers.count, 1)
        XCTAssertFalse(workspace.commandsSuspended)
        XCTAssertEqual(bridge.phase, .writable)
        XCTAssertTrue(bridge.canMutate)
        XCTAssertFalse(bridge.isLoading)
        try await Task.sleep(nanoseconds: 400_000_000)
        try await store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        let source = try XCTUnwrap(workspace.controllers.first)
        _ = try workspace.newTab(from: source)
        _ = try workspace.newTab(from: source)
        let named = try workspace.newWindow()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let namedSpace = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: namedGroup)
        XCTAssertEqual(named.spaceKey, .persisted(namedSpace))
        let live = try workspace.captureSnapshot()
        XCTAssertEqual(Set(live.windows.map(\.space)), [personal, namedSpace])
        let personalTabs = try XCTUnwrap(live.spaces.first { $0.space == personal })
        XCTAssertEqual(personalTabs.tabs.count, 2)
        XCTAssertEqual(personalTabs.selectedTabID, source.session.id)
        XCTAssertNotEqual(personalTabs.tabs.map(\.id).first, personalTabs.tabs.map(\.id).last)

        let page = URL(string: "https://visit.example.invalid/one")!
        library.recordCommitted(
            sessionID: source.session.id,
            navigationID: UUID(),
            url: page,
            date: Date(timeIntervalSince1970: 1_700_000_100),
            privacy: .normal
        )
        // Same turn as the enqueue, so this drain is attached before the write fails.
        do {
            try await library.retry()
            XCTFail("The first history write must fail")
        } catch {
            XCTAssertTrue(error is HistoryWriteFailure)
        }
        XCTAssertEqual(visits, [page])

        let finished = expectation(description: "quit")
        var replies: [Bool] = []
        bridge.requestTermination { shouldTerminate in
            replies.append(shouldTerminate)
            finished.fulfill()
        }
        bridge.requestTermination { _ in
            replies.append(false)
        }
        // The quit's history drain is the only retry, so the quit now waits on that record.
        await fulfillment(of: [quitRetried], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(replies, [])
        recordGate.release()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(visits, [page, page])
        XCTAssertTrue(workspace.controllers.isEmpty)
        try assertPublishedMode(url)
        let saved = try SessionSnapshot2.decoded(from: Data(contentsOf: url))
        XCTAssertEqual(saved.spaces.map(\.space).sorted(by: spaceOrder), live.spaces.map(\.space).sorted(by: spaceOrder))
        XCTAssertEqual(
            saved.spaces.sorted(by: { spaceOrder($0.space, $1.space) }).map { $0.tabs.map(\.id) },
            live.spaces.sorted(by: { spaceOrder($0.space, $1.space) }).map { $0.tabs.map(\.id) }
        )
        XCTAssertEqual(
            saved.spaces.sorted(by: { spaceOrder($0.space, $1.space) }).map(\.selectedTabID),
            live.spaces.sorted(by: { spaceOrder($0.space, $1.space) }).map(\.selectedTabID)
        )
        let names = try FileManager.default.contentsOfDirectory(atPath: try XCTUnwrap(root).path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".rain-session-") })

        let relaunchIDs = ConstructedIDs()
        let relaunch = makeWorkspace(catalog: catalog, library: nil, constructed: relaunchIDs)
        let next = AppSessionController(workspace: relaunch, store: store)
        await next.start()
        XCTAssertEqual(relaunch.controllers.count, 2)
        XCTAssertTrue(relaunch.controllers.allSatisfy { $0.window?.isVisible == true })
        XCTAssertTrue(relaunch.keyController === relaunch.controllers.first,
                      "A launch without URLs must keep the first restored window key")
        let restoredOrder = NSApp.orderedWindows.filter { window in
            relaunch.controllers.contains { $0.window === window }
        }
        XCTAssertEqual(restoredOrder.map(\.windowNumber), relaunch.controllers.compactMap { $0.window?.windowNumber },
                       "Presentation must retain the normal two-window restore order")
        XCTAssertEqual(Set(relaunch.controllers.compactMap(\.spaceKey)), [.persisted(personal), .persisted(namedSpace)])
        let restored = try relaunch.captureSnapshot()
        XCTAssertEqual(
            restored.spaces.sorted(by: { spaceOrder($0.space, $1.space) }).map(\.selectedTabID),
            saved.spaces.sorted(by: { spaceOrder($0.space, $1.space) }).map(\.selectedTabID)
        )
        XCTAssertEqual(Set(relaunchIDs.value), Set(saved.spaces.compactMap(\.selectedTabID)))

        while !relaunch.controllers.isEmpty {
            let pending = expectation(description: "window closed")
            let before = relaunch.controllers.count
            relaunch.controllers.first?.window?.performClose(nil)
            observe(pending) { relaunch.controllers.count < before }
            await fulfillment(of: [pending], timeout: 2)
        }
        let emptied = expectation(description: "empty quit")
        var emptyReply = false
        next.requestTermination { shouldTerminate in
            emptyReply = shouldTerminate
            emptied.fulfill()
        }
        await fulfillment(of: [emptied], timeout: 2)
        XCTAssertTrue(emptyReply)
        let emptyDocument = try SessionSnapshot2.decoded(from: Data(contentsOf: url))
        XCTAssertTrue(emptyDocument.windows.isEmpty)
        XCTAssertTrue(emptyDocument.spaces.isEmpty)

        let blank = makeWorkspace(catalog: catalog, library: nil, constructed: ConstructedIDs())
        let third = AppSessionController(workspace: blank, store: store)
        await third.start()
        XCTAssertEqual(blank.controllers.count, 0)
        XCTAssertEqual(third.phase, .writable)
        XCTAssertTrue(third.canMutate)
        third.reopenFromDock()
        XCTAssertEqual(blank.controllers.count, 1)
    }

    /// A corrupt file stays byte-identical. One launch browses without restoring.
    /// Another quits from the restore-failure callback and drops the queued Dock reopen.
    func testCorruptSessionPreservesBytesThroughBrowsingAndAQuitFromTheRestoreFailure() async throws {
        let browsed = try fileURL("corrupt.json")
        let original = Data("not a session".utf8)
        try original.write(to: browsed)
        let workspace = ownedWorkspace()
        let bridge = AppSessionController(workspace: workspace, store: SessionStoreOf<SessionSnapshot2>(fileURL: browsed))
        var reported: [SessionStoreError] = []
        let failed = expectation(description: "restore failure")
        bridge.onRestoreFailure = { error in
            reported.append(error)
            failed.fulfill()
        }
        let starter = Task { await bridge.start() }
        bridge.reopenFromDock()
        bridge.reopenFromDock()
        await starter.value
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(reported, [.malformed])
        XCTAssertEqual(workspace.controllers.count, 0)
        XCTAssertFalse(bridge.canMutate)
        XCTAssertTrue(workspace.commandsSuspended)
        XCTAssertEqual(bridge.phase, .preservingOriginal)
        XCTAssertFalse(bridge.isLoading)
        bridge.reopenFromDock()
        XCTAssertEqual(workspace.controllers.count, 0)
        bridge.continueWithoutRestoring()
        XCTAssertEqual(workspace.controllers.count, 1)
        XCTAssertTrue(bridge.canMutate)
        XCTAssertFalse(workspace.commandsSuspended)
        let source = try XCTUnwrap(workspace.controllers.first)
        _ = try workspace.newTab(from: source)
        XCTAssertEqual(try workspace.captureSnapshot().spaces.flatMap(\.tabs).count, 2)
        let finished = expectation(description: "quit preserving")
        var reply = false
        bridge.requestTermination { shouldTerminate in
            reply = shouldTerminate
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertTrue(reply)
        XCTAssertEqual(try Data(contentsOf: browsed), original)
        XCTAssertTrue(workspace.controllers.isEmpty)

        let modal = try fileURL("modal-corrupt.json")
        let modalBytes = Data("{".utf8)
        try modalBytes.write(to: modal)
        let modalWorkspace = ownedWorkspace()
        let modalBridge = AppSessionController(
            workspace: modalWorkspace,
            store: SessionStoreOf<SessionSnapshot2>(fileURL: modal)
        )
        var modalReported: [SessionStoreError] = []
        let modalFinished = expectation(description: "quit from restore failure")
        var modalReply = false
        var windowsWhenReported = -1
        modalBridge.onRestoreFailure = { [weak modalBridge] error in
            guard let modalBridge else {
                XCTFail("bridge released before restore failure")
                return
            }
            modalReported.append(error)
            windowsWhenReported = modalWorkspace.controllers.count
            modalBridge.requestTermination { shouldTerminate in
                modalReply = shouldTerminate
                modalFinished.fulfill()
            }
        }
        defer { modalBridge.onRestoreFailure = nil }
        let modalStart = Task { await modalBridge.start() }
        modalBridge.reopenFromDock()
        await modalStart.value
        await fulfillment(of: [modalFinished], timeout: 2)
        XCTAssertEqual(modalReported, [.malformed])
        XCTAssertEqual(windowsWhenReported, 0)
        XCTAssertEqual(modalWorkspace.controllers.count, 0)
        XCTAssertTrue(modalReply)
        XCTAssertEqual(try Data(contentsOf: modal), modalBytes)
        XCTAssertTrue(modalBridge.isQuitting)
        modalBridge.reopenFromDock()
        XCTAssertEqual(modalWorkspace.controllers.count, 0)
    }

    /// External opens must wait for restore, reject active schemes, and never enter a private window.
    func testExternalOpenFlow() async throws {
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes([
            "/external": "<html><title>External fixture</title><body>Web fixture</body></html>",
            "/webloc": "<html><title>Webloc destination</title><body>Webloc fixture</body></html>"
        ])
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/external"))
        let workspace = BrowserWorkspace(sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] })
        })
        workspaces.append(workspace)
        let bridge = AppSessionController(workspace: workspace,
            store: SessionStoreOf<SessionSnapshot2>(fileURL: try fileURL("external-session.json")))
        workspaces.append(bridge.privateWorkspace)
        bridge.openExternalURLs([page]) // Cold launch before start: no extra blank tab.
        await bridge.start()
        let front = try XCTUnwrap(workspace.controllers.first)
        XCTAssertEqual(workspace.controllers.count, 1)
        XCTAssertEqual(try workspace.captureSnapshot().spaces.flatMap(\.tabs).count, 1)
        let firstID = front.session.id
        let firstLoaded = expectation(description: "external web loaded")
        observe(firstLoaded) { front.session.webView?.title == "External fixture" }
        await fulfillment(of: [firstLoaded], timeout: 3)

        bridge.openExternalURLs([page])
        XCTAssertNotEqual(front.session.id, firstID)
        XCTAssertEqual(workspace.controllers.count, 1)
        XCTAssertEqual(try workspace.captureSnapshot().spaces.flatMap(\.tabs).count, 2)
        let directLoaded = expectation(description: "new external tab loaded")
        observe(directLoaded) { front.session.webView?.title == "External fixture" }
        await fulfillment(of: [directLoaded], timeout: 3)

        let webloc = try fileURL("fixture.webloc")
        let weblocPage = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/webloc"))
        try PropertyListSerialization.data(fromPropertyList: ["URL": weblocPage.absoluteString], format: .xml, options: 0).write(to: webloc)
        let beforeWebloc = try workspace.captureSnapshot().spaces.flatMap(\.tabs)
        let beforeWeblocIDs = Set(beforeWebloc.map(\.id))
        bridge.openExternalURLs([webloc])
        XCTAssertFalse(beforeWeblocIDs.contains(front.session.id))
        XCTAssertEqual(try workspace.captureSnapshot().spaces.flatMap(\.tabs).count, beforeWebloc.count + 1)
        let secondLoaded = expectation(description: "webloc loaded")
        observe(secondLoaded) { front.session.webView?.title == "Webloc destination" }
        await fulfillment(of: [secondLoaded], timeout: 3)
        let count = try workspace.captureSnapshot().spaces.flatMap(\.tabs).count
        let hostile = try fileURL("hostile.webloc")
        try PropertyListSerialization.data(fromPropertyList: ["URL": "file:///etc/hosts"], format: .binary, options: 0).write(to: hostile)
        let oversized = try fileURL("oversized.webloc")
        var oversizedData = try PropertyListSerialization.data(fromPropertyList: ["URL": page.absoluteString], format: .xml, options: 0)
        oversizedData.append(Data(repeating: 32, count: 64 * 1024))
        try oversizedData.write(to: oversized)
        bridge.openExternalURLs([URL(string: "javascript:alert(1)")!, hostile, oversized, URL(string: "about:blank")!, URL(string: "data:text/html,no")!])
        XCTAssertEqual(try workspace.captureSnapshot().spaces.flatMap(\.tabs).count, count)

        let webTabIDs = try workspace.captureSnapshot().spaces.flatMap(\.tabs).map(\.id)
        let html = try fileURL("document.html")
        try "<html><title>Local fixture text</title><body>Local fixture text</body></html>".write(to: html, atomically: true, encoding: .utf8)
        bridge.openExternalURLs([html])
        let localSession = front.session
        let localLoaded = expectation(description: "local HTML rendered")
        observe(localLoaded) { localSession.webView?.title == "Local fixture text" }
        await fulfillment(of: [localLoaded], timeout: 3)
        let localText = expectation(description: "local document body")
        localSession.webView?.evaluateJavaScript("document.body.textContent") { value, error in
            XCTAssertNil(error)
            XCTAssertEqual(value as? String, "Local fixture text")
            localText.fulfill()
        }
        await fulfillment(of: [localText], timeout: 3)
        XCTAssertEqual(localSession.openHTMLDocument?.url, html)
        XCTAssertFalse(try workspace.captureSnapshot().spaces.flatMap(\.tabs).contains { $0.id == localSession.id })
        for id in webTabIDs { try workspace.closeTab(id) }
        XCTAssertTrue(try workspace.captureSnapshot().spaces.isEmpty, "A document-only space must not produce an empty persisted state")
        if case .cancel = localSession.policy(for: URL(fileURLWithPath: "/etc/hosts"), mainFrame: true, navigationType: .other) {}
        else { XCTFail("Document access must stay scoped to its file") }

        localSession.enqueueLoad(page)
        let leftDocument = expectation(description: "HTML tab navigated to web")
        observe(leftDocument) { localSession.webView?.title == "External fixture" && localSession.committedURL == page }
        await fulfillment(of: [leftDocument], timeout: 3)
        XCTAssertEqual(localSession.committedURL, page)
        XCTAssertTrue(try workspace.captureSnapshot().spaces.flatMap(\.tabs).contains { $0.id == localSession.id })

        // Regression: a web commit used to drop the grant and cancel Back to the file.
        localSession.goBack()
        let returnedToDocument = expectation(description: "Back renders opened HTML")
        observe(returnedToDocument) {
            localSession.webView?.title == "Local fixture text" && localSession.isShowingHTMLDocument
        }
        await fulfillment(of: [returnedToDocument], timeout: 3)
        let returnedText = expectation(description: "Back restores local document body")
        localSession.webView?.evaluateJavaScript("document.body.textContent") { value, error in
            XCTAssertNil(error)
            XCTAssertEqual(value as? String, "Local fixture text")
            returnedText.fulfill()
        }
        await fulfillment(of: [returnedText], timeout: 3)
        XCTAssertFalse(try workspace.captureSnapshot().spaces.flatMap(\.tabs).contains { $0.id == localSession.id })

        localSession.goForward()
        let returnedToWeb = expectation(description: "Forward renders web page")
        observe(returnedToWeb) {
            localSession.webView?.title == "External fixture" && localSession.committedURL == page
        }
        await fulfillment(of: [returnedToWeb], timeout: 3)
        XCTAssertTrue(try workspace.captureSnapshot().spaces.flatMap(\.tabs).contains { $0.id == localSession.id })

        // Regression: an unrelated non-web commit must not erase the last web page.
        let blank = try XCTUnwrap(URL(string: "about:blank"))
        localSession.enqueueLoad(blank)
        let blankLoaded = expectation(description: "non-web main frame loaded")
        observe(blankLoaded) {
            localSession.webView?.url == blank && localSession.webView?.isLoading == false
        }
        await fulfillment(of: [blankLoaded], timeout: 3)
        XCTAssertEqual(localSession.committedURL, page)

        workspace.closeAll(recordClosedTabs: false)
        let privateWindow = try bridge.privateWorkspace.newWindow()
        let privateID = privateWindow.session.id
        bridge.openExternalURLs([page])
        XCTAssertEqual(workspace.controllers.count, 1)
        XCTAssertFalse(try XCTUnwrap(workspace.controllers.first).session.isPrivate)
        XCTAssertEqual(privateWindow.session.id, privateID)
        let normalLoaded = expectation(description: "normal window loaded")
        observe(normalLoaded) { workspace.controllers.first?.session.webView?.title == "External fixture" }
        await fulfillment(of: [normalLoaded], timeout: 3)
    }

    func testInWindowOpenAndPasteAndGoFlow() async throws {
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes([
            "/open-command": "<html><title>Open command fixture</title><body>Web fixture</body></html>",
            "/paste-command": "<html><title>Paste command fixture</title><body>Pasted destination text</body></html>"
        ])
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/open-command"))
        let pastePage = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/paste-command"))
        let factory: @MainActor (UUID, URL?) -> BrowserSession = { id, url in
            BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] },
                webViewFactory: { OpenCommandWebView(frame: .zero, configuration: $0) })
        }
        let spaces = LibrarySpaceCatalog(
            profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
            groups: [BrowserTabGroup(id: UUID(), profileID: BrowserProfile.personalID, name: "Other")],
            appearances: []
        )
        let normal = BrowserWorkspace(sessionFactory: factory, spaceLibrary: spaces)
        let privateWorkspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [] },
                webViewFactory: { OpenCommandWebView(frame: .zero, configuration: $0) })
        })
        workspaces.append(contentsOf: [normal, privateWorkspace])
        let target = try normal.newWindow()
        let other = try await normal.newWindowCreatingSpaceIfNeeded()
        let otherID = other.session.id
        let html = try fileURL("open-command.html")
        try "<html><title>Chosen local file</title><body>Chosen local text</body></html>".write(to: html, atomically: true, encoding: .utf8)
        let initialID = target.session.id
        try normal.openInWindow(try XCTUnwrap(ExternalBrowserOpen.parse(html)), controller: target)
        XCTAssertNotEqual(target.session.id, initialID)
        XCTAssertEqual(other.session.id, otherID)
        let localLoaded = expectation(description: "given window renders chosen HTML")
        observe(localLoaded) { target.session.webView?.title == "Chosen local file" }
        await fulfillment(of: [localLoaded], timeout: 3)
        let localText = expectation(description: "chosen HTML body")
        target.session.webView?.evaluateJavaScript("document.body.textContent") { value, error in
            XCTAssertNil(error)
            XCTAssertEqual(value as? String, "Chosen local text")
            localText.fulfill()
        }
        await fulfillment(of: [localText], timeout: 3)
        XCTAssertFalse(try normal.captureSnapshot().spaces.flatMap(\.tabs).contains { $0.id == target.session.id })

        let snapshot = try normal.captureSnapshot()
        let privateTarget = try privateWorkspace.newWindow()
        try privateWorkspace.openInWindow(try XCTUnwrap(ExternalBrowserOpen.parse(html)), controller: privateTarget)
        let privateLoaded = expectation(description: "private window renders HTML")
        observe(privateLoaded) { privateTarget.session.webView?.title == "Chosen local file" }
        await fulfillment(of: [privateLoaded], timeout: 3)
        let privateText = expectation(description: "private HTML body")
        privateTarget.session.webView?.evaluateJavaScript("document.body.textContent") { value, error in
            XCTAssertNil(error)
            XCTAssertEqual(value as? String, "Chosen local text")
            privateText.fulfill()
        }
        await fulfillment(of: [privateText], timeout: 3)
        XCTAssertTrue(privateTarget.session.isPrivate)
        XCTAssertFalse(try XCTUnwrap(privateTarget.session.webView).configuration.websiteDataStore.isPersistent)
        XCTAssertThrowsError(try privateWorkspace.captureSnapshot())
        XCTAssertEqual(try normal.captureSnapshot(), snapshot)

        let webloc = try fileURL("open-command.webloc")
        try PropertyListSerialization.data(fromPropertyList: ["URL": page.absoluteString], format: .xml, options: 0).write(to: webloc)
        try normal.openInWindow(try XCTUnwrap(ExternalBrowserOpen.parse(webloc)), controller: target)
        let webLoaded = expectation(description: "webloc fixture renders")
        observe(webLoaded) { target.session.webView?.title == "Open command fixture" }
        await fulfillment(of: [webLoaded], timeout: 3)
        XCTAssertEqual(target.session.committedURL, page)
        XCTAssertEqual(other.session.id, otherID)

        let board = NSPasteboard(name: NSPasteboard.Name("RainOpenCommand-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        target.addressPasteboard = { board }
        XCTAssertFalse(target.canPasteAndGo)
        board.setString("  rain test query \n", forType: .string)
        target.pasteAndGo(nil)
        let webView = try XCTUnwrap(target.session.webView as? OpenCommandWebView)
        let searchSubmitted = expectation(description: "paste submits current-engine search")
        observe(searchSubmitted) { webView.lastRequestURL == SearchEngine.current.queryURL("rain test query") }
        await fulfillment(of: [searchSubmitted], timeout: 3)
        XCTAssertEqual(webView.lastRequestURL, SearchEngine.current.queryURL("rain test query"))
        board.clearContents()
        board.setString(" \(pastePage.absoluteString) ", forType: .string)
        let pastedSession = target.session
        target.pasteAndGo(nil)
        let pastedURL = expectation(description: "pasted fixture URL commits and renders its distinct body")
        observationTasks.append(Task { @MainActor in
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !Task.isCancelled, ContinuousClock.now < deadline {
                if pastedSession.committedURL == pastePage, !webView.isLoading,
                   let text = try? await webView.evaluateJavaScript("document.body.textContent") as? String,
                   text == "Pasted destination text", pastedSession.committedURL == pastePage {
                    pastedURL.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        })
        await fulfillment(of: [pastedURL], timeout: 3)
        XCTAssertTrue(target.session === pastedSession)
        XCTAssertEqual(webView.lastRequestURL, pastePage)

        let presenter = OpenCommandDialogPresenter()
        try XCTUnwrap(target.session.runtime).pageDialogs.presenter = presenter
        let noDialog = expectation(description: "JavaScript address text never presents a dialog")
        noDialog.isInverted = true
        presenter.onPresent = { noDialog.fulfill() }
        let scriptText = "javascript:alert(1)"
        target.session.addressText = scriptText
        target.submitAddress()
        let returnSubmitted = expectation(description: "Return submits JavaScript text as a search")
        observe(returnSubmitted) { webView.lastRequestURL == SearchEngine.current.queryURL(scriptText) }
        await fulfillment(of: [returnSubmitted], timeout: 3)
        let returnURL = try XCTUnwrap(webView.lastRequestURL)
        XCTAssertEqual(returnURL, SearchEngine.current.queryURL(scriptText))

        webView.lastRequestURL = nil
        board.clearContents()
        board.setString(scriptText, forType: .string)
        target.pasteAndGo(nil)
        let scriptSearchSubmitted = expectation(description: "Paste and Go matches Return's search URL")
        observe(scriptSearchSubmitted) { webView.lastRequestURL == returnURL }
        await fulfillment(of: [scriptSearchSubmitted], timeout: 3)
        XCTAssertEqual(webView.lastRequestURL, returnURL)
        await fulfillment(of: [noDialog], timeout: 0.5)
        XCTAssertTrue(presenter.requests.isEmpty)
        normal.commandsSuspended = true
        XCTAssertFalse(target.canPasteAndGo)
    }

    /// One real WebKit path through capture, disk publication, cold restore, and Clear.
    func testInteractionHistoryRelaunchAndPrivacyFallbacks() async throws {
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        // History restoration may use cached responses. Keep these pages off the
        // cache so the Stop probe below can hold a real provisional request.
        server.setRoutes(Dictionary(uniqueKeysWithValues: ["A", "B", "C"].map {
            ("/history-\($0)", "<html><title>History \($0)</title><body>\($0)</body></html>")
        }), cacheable: false)
        let pages = try ["A", "B", "C"].map {
            try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/history-\($0)"))
        }
        let catalog = LibrarySpaceCatalog(
            profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")], groups: [], appearances: [])
        let url = try fileURL("history-session.json")
        let store = SessionStoreOf<SessionSnapshot2>(fileURL: url, seal: .testing)
        let workspace = makeWorkspace(catalog: catalog, library: nil, constructed: ConstructedIDs(), liveWebViews: true)
        let privateWorkspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .privateBrowsing),
                           rulesLoader: { _ in [] })
        })
        workspaces.append(privateWorkspace)
        let bridge = AppSessionController(workspace: workspace, store: store, privateWorkspace: privateWorkspace)
        bridge.reopenFromDock()
        let abandoned = url.deletingLastPathComponent().appendingPathComponent(".rain-session-\(UUID().uuidString).tmp")
        try Data("abandoned state".utf8).write(to: abandoned)
        await bridge.start()
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        let front = try XCTUnwrap(workspace.controllers.first)
        // A blank window initially displays an ephemeral session. Browse through a
        // real catalog tab so capture and subsequent selection use a persisted ID.
        _ = try workspace.newTab(from: front)
        let tabID = front.session.id
        for (index, page) in pages.enumerated() {
            front.session.enqueueLoad(page)
            let loaded = expectation(description: "history fixture \(index)")
            observe(loaded) { front.session.webView?.url == page && front.session.webView?.isLoading == false }
            await fulfillment(of: [loaded], timeout: 3)
        }
        // Model a crash before any explicit snapshot or graceful quit. Only the
        // navigation/finish callbacks and the normal debounce may publish C's list.
        var crashSnapshot: SessionSnapshot2?
        // Allow scheduling/write headroom beyond the store's 300 ms debounce.
        for _ in 0..<200 {
            let published = try await store.load()
            if published?.interactionStates[tabID]?.url == pages[2] {
                crashSnapshot = published
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        _ = try XCTUnwrap(crashSnapshot?.interactionStates[tabID], "C must publish without an explicit capture or quit")
        let crashWorkspace = makeWorkspace(catalog: catalog, library: nil, constructed: ConstructedIDs(), liveWebViews: true)
        let crashBridge = AppSessionController(workspace: crashWorkspace, store: SessionStoreOf<SessionSnapshot2>(fileURL: url, seal: .testing))
        await crashBridge.start()
        // Resolve by persisted identity rather than assuming the first restored
        // window displays this tab after catalog reconciliation.
        try crashWorkspace.selectTab(tabID)
        let crashSession = try XCTUnwrap(crashWorkspace.controllers.first { $0.session.id == tabID }).session
        let crashRestored = expectation(description: "crash restore C with its history")
        observe(crashRestored) { crashSession.webView?.title == "History C" && crashSession.canGoBack && crashSession.webView?.isLoading == false }
        await fulfillment(of: [crashRestored], timeout: 3)
        // This probe must not publish its close over the still-running workspace.
        crashWorkspace.onTopologyChange = nil
        crashWorkspace.closeAll(recordClosedTabs: false)

        let privateTab = try privateWorkspace.newWindow().session
        privateTab.enqueueLoad(pages[2])
        let privateLoaded = expectation(description: "private fixture")
        observe(privateLoaded) { privateTab.webView?.url == pages[2] && privateTab.webView?.isLoading == false }
        await fulfillment(of: [privateLoaded], timeout: 3)
        XCTAssertNil(privateTab.captureInteractionState())
        XCTAssertThrowsError(try privateWorkspace.captureSnapshot())

        // Leave a second tab unloaded on relaunch; it must retain its captured list.
        _ = try workspace.newTab(from: front)
        front.session.enqueueLoad(pages[1])
        let secondID = front.session.id
        let secondLoaded = expectation(description: "second tab fixture")
        observe(secondLoaded) { front.session.webView?.url == pages[1] && front.session.webView?.isLoading == false }
        await fulfillment(of: [secondLoaded], timeout: 3)
        try workspace.selectTab(tabID)
        let captured = try workspace.captureSnapshot()
        XCTAssertNotNil(captured.interactionStates[tabID])
        XCTAssertNotNil(captured.interactionStates[secondID])
        XCTAssertNil(captured.interactionStates[privateTab.id])
        let quit = expectation(description: "history quit")
        bridge.requestTermination { XCTAssertTrue($0); quit.fulfill() }
        await fulfillment(of: [quit], timeout: 3)
        try assertPublishedMode(url.appendingPathExtension("interaction-state"))
        let savedValue = try await store.load()
        let saved = try XCTUnwrap(savedValue)
        XCTAssertNotNil(saved.interactionStates[tabID])
        // Strict pre-feature JSON decoding still accepts the unchanged schema.
        let oldFormat = try SessionSnapshot2.decoded(from: Data(contentsOf: url))
        XCTAssertTrue(oldFormat.interactionStates.isEmpty)

        let constructed = ConstructedIDs()
        let historyLibrary = BrowserLibraryController {
            BrowserLibraryController.Operations(recordVisit: { _, _, _, _ in }, updateTitle: { _, _, _ in },
                                                history: { _, _, _ in [] }, clearHistory: { _ in })
        }
        let relaunched = makeWorkspace(catalog: catalog, library: historyLibrary, constructed: constructed, liveWebViews: true)
        let next = AppSessionController(workspace: relaunched, store: store)
        await next.start()
        let restored = try XCTUnwrap(relaunched.controllers.first).session
        let current = expectation(description: "restored C")
        observe(current) { restored.webView?.title == "History C" && restored.canGoBack && restored.webView?.isLoading == false }
        await fulfillment(of: [current], timeout: 3)
        XCTAssertEqual(constructed.value, [tabID], "Unselected tabs stay lazy")
        XCTAssertNotNil(try relaunched.captureSnapshot().interactionStates[secondID])
        for (page, title) in [(pages[1], "History B"), (pages[0], "History A")] {
            restored.goBack()
            let back = expectation(description: "back to \(title)")
            observe(back) { restored.webView?.url == page && restored.webView?.title == title && restored.webView?.isLoading == false }
            await fulfillment(of: [back], timeout: 3)
        }

        // Clear History revokes queued snapshots as well as the sidecar on disk.
        try Data("abandoned history".utf8).write(to: abandoned)
        let historyCleared = expectation(description: "all-time history clear")
        observationTasks.append(Task {
            do { try await historyLibrary.clearHistory() } catch { XCTFail("History clear failed: \(error)") }
            historyCleared.fulfill()
        })
        await fulfillment(of: [historyCleared], timeout: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        try await store.schedule(saved)
        try await store.flush()
        let historyClearedValue = try await store.load()
        XCTAssertTrue(try XCTUnwrap(historyClearedValue).interactionStates.isEmpty)
        XCTAssertTrue(try relaunched.captureSnapshot().interactionStates.isEmpty)

        // Reuse the cleared tab after destroying its old runtime. Its fresh history
        // must persist again, without having to create a different tab.
        let freshSession = restored
        freshSession.unload(resumingAt: nil)
        freshSession.activate()
        freshSession.enqueueLoad(pages[1])
        let freshLoaded = expectation(description: "fresh tab after history clear")
        observe(freshLoaded) { freshSession.webView?.title == "History B" && freshSession.webView?.isLoading == false }
        await fulfillment(of: [freshLoaded], timeout: 3)
        let freshSnapshot = try relaunched.captureSnapshot()
        XCTAssertNotNil(freshSnapshot.interactionStates[freshSession.id])
        try await store.schedule(freshSnapshot)
        try await store.flush()
        try Data("abandoned website state".utf8).write(to: abandoned)
        let cleared = expectation(description: "profile data clear")
        let clearing = try next.clearWebsiteData()
        observationTasks.append(Task { await clearing.value; cleared.fulfill() })
        await fulfillment(of: [cleared], timeout: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        try await store.schedule(freshSnapshot)
        try await store.flush()
        let afterClearValue = try await store.load()
        let afterClear = try XCTUnwrap(afterClearValue)
        XCTAssertTrue(afterClear.interactionStates.isEmpty)
        XCTAssertTrue(try relaunched.captureSnapshot().interactionStates.isEmpty)
        // Fresh browsing after website-data Clear also persists on the same tab.
        freshSession.unload(resumingAt: nil)
        for page in pages {
            freshSession.enqueueLoad(page)
            let loaded = expectation(description: "fresh browsing after website clear")
            observe(loaded) { freshSession.webView?.url == page && freshSession.webView?.isLoading == false }
            await fulfillment(of: [loaded], timeout: 3)
        }
        let afterFreshBrowsing = try relaunched.captureSnapshot()
        XCTAssertNotNil(afterFreshBrowsing.interactionStates[freshSession.id])
        try await store.schedule(afterFreshBrowsing)
        try await store.flush()
        let freshPublished = try await store.load()
        XCTAssertNotNil(freshPublished?.interactionStates[freshSession.id])
        relaunched.onTopologyChange = nil
        relaunched.closeAll(recordClosedTabs: false)

        // Stop a held provisional restore. Cancellation must never reload C.
        let stoppedURL = try fileURL("stopped-history.json")
        let stoppedStore = SessionStoreOf<SessionSnapshot2>(fileURL: stoppedURL, seal: .testing)
        try await stoppedStore.schedule(saved)
        try await stoppedStore.flush()
        server.holdResponse(at: "/history-C")
        let hitsBeforeStop = server.receivedRequestCount(at: "/history-C")
        let stoppedWorkspace = makeWorkspace(catalog: catalog, library: nil, constructed: ConstructedIDs(), liveWebViews: true)
        let stoppedBridge = AppSessionController(workspace: stoppedWorkspace, store: stoppedStore)
        await stoppedBridge.start()
        let stoppedSession = try XCTUnwrap(stoppedWorkspace.controllers.first).session
        let held = expectation(description: "restore held before commit")
        observe(held) { server.hasHeldRequest }
        await fulfillment(of: [held], timeout: 3)
        XCTAssertTrue(server.hasHeldRequest)
        XCTAssertEqual(server.receivedRequestCount(at: "/history-C"), hitsBeforeStop + 1)
        stoppedSession.stop()
        server.releaseResponse()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(server.receivedRequestCount(at: "/history-C"), hitsBeforeStop + 1)
        XCTAssertFalse(stoppedSession.webView?.isLoading ?? true)
        stoppedWorkspace.onTopologyChange = nil
        stoppedWorkspace.closeAll(recordClosedTabs: false)
        // Clear the hold so later URL fallback probes can complete normally.
        server.holdResponse(at: "/unused")

        // Deletion must purge even orphaned sidecar entries before returning; it
        // cannot rely on a subsequent workspace snapshot or graceful shutdown.
        let deletedProfile = UUID()
        let deletionCatalog = LibrarySpaceCatalog(profiles: [
            BrowserProfile(id: BrowserProfile.personalID, name: "Personal"),
            BrowserProfile(id: deletedProfile, name: "Disposable")
        ], groups: [], appearances: [])
        let deletionStore = SessionStoreOf<SessionSnapshot2>(fileURL: try fileURL("deleted-history.json"), seal: .testing)
        var deletionSnapshot = oldFormat
        let orphanID = UUID()
        let historyState = try XCTUnwrap(saved.interactionStates[tabID])
        deletionSnapshot.interactionStates[orphanID] = SessionInteractionState(
            data: historyState.data, url: historyState.url, profileID: deletedProfile, touched: Date())
        try await deletionStore.schedule(deletionSnapshot)
        try await deletionStore.flush()
        let deletionWorkspace = makeWorkspace(catalog: deletionCatalog, library: historyLibrary, constructed: ConstructedIDs())
        deletionWorkspace.profileWritableValidation = {}
        deletionWorkspace.websiteDataRemoval = { _ in }
        deletionWorkspace.profileRowDeletion = { _ in }
        let deletionBridge = AppSessionController(workspace: deletionWorkspace, store: deletionStore)
        // Disable publication before launch: only deletion itself may purge disk.
        deletionWorkspace.onTopologyChange = nil
        await deletionBridge.start()
        let beforeDeletion = try await deletionStore.load()
        XCTAssertNotNil(beforeDeletion?.interactionStates[orphanID])
        try await deletionWorkspace.deleteProfile(id: deletedProfile)
        let deletedValue = try await deletionStore.load()
        XCTAssertNil(deletedValue?.interactionStates[orphanID])
        try await deletionStore.schedule(deletionSnapshot)
        try await deletionStore.flush()
        let revokedValue = try await deletionStore.load()
        XCTAssertNil(revokedValue?.interactionStates[orphanID])
        deletionWorkspace.closeAll(recordClosedTabs: false)

        // A different store instance models a fresh process after Clear.
        let coldStore = SessionStoreOf<SessionSnapshot2>(fileURL: url, seal: .testing)
        var corrupt = oldFormat
        corrupt.interactionStates[tabID] = SessionInteractionState(
            data: Data("corrupt WebKit state".utf8), url: pages[2],
            profileID: BrowserProfile.personalID, touched: Date())
        try await coldStore.schedule(corrupt)
        try await coldStore.flush()
        let fallback = makeWorkspace(catalog: catalog, library: nil, constructed: ConstructedIDs(), liveWebViews: true)
        let fallbackBridge = AppSessionController(workspace: fallback, store: coldStore)
        await fallbackBridge.start()
        let fallbackSession = try XCTUnwrap(fallback.controllers.first).session
        let fallbackLoaded = expectation(description: "corrupt state URL fallback")
        observe(fallbackLoaded) { fallbackSession.webView?.title == "History C" && fallbackSession.webView?.isLoading == false }
        await fulfillment(of: [fallbackLoaded], timeout: 3)
        XCTAssertFalse(fallbackSession.canGoBack)
        fallback.closeAll(recordClosedTabs: false)

        try await coldStore.schedule(oldFormat)
        try await coldStore.flush()
        let legacy = makeWorkspace(catalog: catalog, library: nil, constructed: ConstructedIDs(), liveWebViews: true)
        let legacyBridge = AppSessionController(workspace: legacy, store: coldStore)
        await legacyBridge.start()
        let legacySession = try XCTUnwrap(legacy.controllers.first).session
        let legacyLoaded = expectation(description: "old format URL restore")
        observe(legacyLoaded) { legacySession.webView?.title == "History C" && legacySession.webView?.isLoading == false }
        await fulfillment(of: [legacyLoaded], timeout: 3)
        XCTAssertFalse(legacySession.canGoBack)
    }

    private func makeGate() -> Gate {
        let gate = Gate()
        gates.append(gate)
        return gate
    }

    private func makeWorkspace(
        catalog: LibrarySpaceCatalog,
        library: BrowserLibraryController?,
        constructed: ConstructedIDs,
        liveWebViews: Bool = false
    ) -> BrowserWorkspace {
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in
                BrowserSession(
                    id: id,
                    committedURL: url,
                    rulesLoader: { _ in [] },
                    webViewFactory: { configuration in
                        constructed.value.append(id)
                        if liveWebViews { return OpenCommandWebView(frame: .zero, configuration: configuration) }
                        return QuietWebView(frame: .zero, configuration: configuration)
                    }
                )
            },
            spaceLibrary: catalog
        )
        workspaces.append(workspace)
        return workspace
    }

    private func ownedWorkspace() -> BrowserWorkspace {
        let workspace = BrowserWorkspace { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }
        workspaces.append(workspace)
        return workspace
    }

    private func fileURL(_ name: String) throws -> URL {
        try XCTUnwrap(root).appendingPathComponent(name)
    }

    private func observe(_ expectation: XCTestExpectation, until predicate: @escaping @MainActor () -> Bool) {
        let task = Task { @MainActor [weak expectation] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !Task.isCancelled, ContinuousClock.now < deadline {
                if predicate() {
                    expectation?.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        observationTasks.append(task)
    }

    private func assertPublishedMode(_ url: URL) throws {
        let fm = FileManager.default
        let fileMode = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(fileMode?.uint16Value, 0o600)
        let directory = url.deletingLastPathComponent()
        let dirMode = try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(dirMode?.uint16Value, 0o700)
    }
}

private func spaceOrder(_ lhs: Session2SpaceRef, _ rhs: Session2SpaceRef) -> Bool {
    lhs.profileID.uuidString + String(describing: lhs) < rhs.profileID.uuidString + String(describing: rhs)
}
