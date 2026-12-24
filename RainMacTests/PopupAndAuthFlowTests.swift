// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class PopupAndAuthFlowTests: XCTestCase {
    private final class Presenter: PageDialogPresenting {
        var requests: [PageDialogRequest] = []
        var response = PageDialogResponse()
        func present(_ request: PageDialogRequest, in window: NSWindow,
                     answer: @escaping (PageDialogResponse) -> Void) -> () -> Void {
            requests.append(request)
            answer(response)
            return {}
        }
    }

    private var workspaces: [BrowserWorkspace] = []
    private var servers: [PlaylistFixtureServer] = []
    private var stores: [UUID] = []
    private var savedSuppress = false
    private var savedTabbing = false

    override func setUp() {
        executionTimeAllowance = 120
        savedSuppress = EngineStore.shared.suppressEnginesForTesting
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        EngineStore.shared.suppressEnginesForTesting = true
    }

    override func tearDown() async throws {
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing, removing: stores)
        stores = []
        for server in servers { server.stop() }
        servers = []
        EngineStore.shared.engineOverride = nil
        EngineStore.shared.suppressEnginesForTesting = savedSuppress
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
    }

    func testPopupRetainsOpenerAndOwnsHandlersThenClosesToOpener() async throws {
        for (essential, targetBlank) in [(false, false), (true, false), (false, true)] {
            let engine = try XCTUnwrap(AdblockEngine(rules: "/popup-blocked.js"))
            EngineStore.shared.engineOverride = engine
            EngineStore.shared.suppressEnginesForTesting = false
            let server = try fixture()
            // The _blank branch explicitly opts into an opener; WebKit otherwise
            // implies noopener for anchors, so postMessage would never run.
            server.setRoutes([
                "/opener": """
                <body><button style="position:absolute;left:20px;top:20px;width:200px;height:50px"
                  onclick="window.w=window.open('/popup')">Open</button>
                <a id="blank" target="_blank" rel="opener" href="/popup"
                  style="position:absolute;left:20px;top:100px;width:200px;height:50px">Link</a>
                <script>
                addEventListener('message',e=>{window.reply=e.data});
                setTimeout(()=>{window.open('/popup');window.timerAttempted=true},100);
                </script></body>
                """,
                "/popup": "<body>Popup<script>window.opener.postMessage('hi','*'); fetch('/popup-blocked.js').catch(()=>{})</script></body>"
            ])
            let workspace = try makeWorkspace()
            let controller = try XCTUnwrap(workspace.controllers.first)
            let opener = controller.session
            opener.enqueueLoad(url(server, "/opener"))
            let original = try XCTUnwrap(opener.webView)
            try await waitJS("document.querySelector('button') !== null", original)
            try await waitJS("window.timerAttempted === true", original)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertTrue(controller.session === opener, "Timer popups must be blocked without a gesture")
            if essential { try workspace.addTabToEssentials(opener.id, in: controller) }
            XCTAssertEqual(controller.spaceTabRows.count, essential ? 0 : 1)
            let window = try XCTUnwrap(controller.window)
            let clickY: CGFloat = targetBlank ? 120 : 40
            let location = original.convert(NSPoint(x: 100, y: original.isFlipped ? clickY : original.bounds.height - clickY), to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            original.mouseDown(with: try event(.leftMouseDown))
            try await Task.sleep(nanoseconds: 100_000_000)
            original.mouseUp(with: try event(.leftMouseUp))
            let diagnostics: () async -> String = { [self] in
                await popupDiagnostics(controller: controller, opener: opener,
                                       essential: essential, targetBlank: targetBlank)
            }
            try await waitUntil(diagnostics: diagnostics) { controller.session !== opener }
            let popup = controller.session
            let view = try XCTUnwrap(popup.webView)
            XCTAssertEqual(controller.spaceTabRows.map(\.id), essential ? [popup.id] : [opener.id, popup.id])
            XCTAssertEqual(popup.openerTabID, opener.id)
            XCTAssertFalse(popup.runtime === opener.runtime)
            XCTAssertFalse(view.configuration.userContentController === original.configuration.userContentController)
            XCTAssertTrue(view.configuration.websiteDataStore === original.configuration.websiteDataStore)
            try await waitJS("window.reply === 'hi'", original, diagnostics: diagnostics)
            // This is the visibility predicate used by TabPageView, plus its native host.
            XCTAssertTrue(popup.showingPage)
            XCTAssertNil(popup.protectionError)
            XCTAssertEqual(popup.addressText, url(server, "/popup").absoluteString)
            XCTAssertNotNil(view.window)
            XCTAssertFalse(view.isHiddenOrHasHiddenAncestor)
            var ancestor: NSView? = view
            while let visible = ancestor {
                XCTAssertGreaterThan(visible.alphaValue, 0)
                XCTAssertGreaterThan(visible.layer?.opacity ?? 1, 0)
                ancestor = visible.superview
            }
            try await waitUntil { (popup.runtime?.blockedRequestCount ?? 0) > 0 }
            XCTAssertEqual(opener.runtime?.blockedRequestCount, 0)
            XCTAssertGreaterThan(popup.blockedOnThisPage, 0)
            _ = try await eval("window.close()", view)
            try await waitUntil { popup.closed && controller.session === opener }
            XCTAssertEqual(controller.spaceTabRows.map(\.id), essential ? [] : [opener.id])
            if essential {
                XCTAssertEqual(controller.sidebarModel.essentials.filter(\.isSelected).map(\.id), [opener.id])
            }
            XCTAssertTrue(workspace.canReopenClosedTab)
        }
    }

    func testPopupRetryLoadsSubmittedAddressAfterDelayedRulesFailure() async throws {
        struct RulesFailure: Error {}
        var holdRules = false
        var held: CheckedContinuation<[WKContentRuleList], Error>?
        defer { held?.resume(throwing: RulesFailure()) }
        let workspace = try makeWorkspace { retrying in
            if !holdRules || retrying { return [] }
            return try await withCheckedThrowingContinuation { held = $0 }
        }
        let server = try fixture()
        server.setRoutes([
            "/opener": """
            <button style="position:absolute;left:20px;top:20px;width:200px;height:50px"
              onclick="window.open('/popup-a')">Open</button>
            """,
            "/popup-a": "<body>Superseded popup</body>",
            "/address-b": "<body>Latest address</body>"
        ])
        let controller = try XCTUnwrap(workspace.controllers.first)
        let opener = controller.session
        opener.enqueueLoad(url(server, "/opener"))
        let original = try XCTUnwrap(opener.webView)
        try await waitJS("document.querySelector('button') !== null", original)
        holdRules = true
        let window = try XCTUnwrap(controller.window)
        let location = original.convert(NSPoint(x: 100, y: original.isFlipped ? 40 : original.bounds.height - 40), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { original.mouseDown(with: event) }
            else { original.mouseUp(with: event) }
        }
        try await waitUntil {
            controller.session !== opener && held != nil &&
                controller.session.runtime?.pendingPopupPolicyCount == 1
        }
        let popup = controller.session
        let view = try XCTUnwrap(popup.webView)
        let latest = url(server, "/address-b")
        popup.addressText = latest.absoluteString
        popup.submitAddress()
        XCTAssertEqual(popup.runtime?.pendingPopupPolicyCount, 0)
        let failure = held
        held = nil
        failure?.resume(throwing: RulesFailure())
        try await waitUntil { popup.protectionError != nil }
        XCTAssertTrue(server.recordedHits().allSatisfy { $0.path != "/popup-a" && $0.path != "/address-b" })
        popup.retryProtection()
        try await waitJS("document.body?.textContent === 'Latest address'", view)
        try await waitUntil { !view.isLoading }
        XCTAssertEqual(view.url, latest)
        XCTAssertNil(popup.protectionError)
        XCTAssertFalse(server.recordedHits().contains { $0.path == "/popup-a" })
        XCTAssertEqual(server.recordedHits().filter { $0.path == "/address-b" }.count, 1)
    }

    func testBasicCredentialsAndCancelShowsUnauthorizedWithoutRechallenge() async throws {
        let workspace = try makeWorkspace()
        let controller = try XCTUnwrap(workspace.controllers.first)
        let session = controller.session
        session.activate()
        let presenter = Presenter()
        presenter.response = PageDialogResponse(accepted: true, text: "rain", password: "secret")
        session.runtime?.pageDialogs.presenter = presenter
        let server = try fixture()
        let header = "Basic " + Data("rain:secret".utf8).base64EncodedString()
        server.setRoutes(["/auth": "<body>Authenticated</body>"])
        server.requireBasicAuth(at: "/auth", authorization: header)
        session.enqueueLoad(url(server, "/auth"))
        let view = try XCTUnwrap(session.webView)
        try await waitJS("document.body?.textContent === 'Authenticated'", view)
        XCTAssertEqual(presenter.requests.count, 1)
        XCTAssertEqual(presenter.requests.first?.kind, .credentials)
        XCTAssertTrue(presenter.requests.first?.message.contains("unencrypted") == true)
        XCTAssertTrue(server.recordedHits().contains { $0.authorization == header })

        // A different protection space prevents the session credential from answering automatically.
        let cancelledServer = try fixture()
        cancelledServer.setRoutes(["/auth": "<body>Authenticated</body>"])
        cancelledServer.requireBasicAuth(at: "/auth", authorization: header)
        _ = try workspace.newTab(from: controller)
        let cancelled = controller.session
        cancelled.activate()
        let cancel = Presenter()
        cancelled.runtime?.pageDialogs.presenter = cancel
        // JavaScript suppression must leave credential sheets available.
        cancelled.runtime?.pageDialogs.suppress()
        cancelled.enqueueLoad(url(cancelledServer, "/auth"))
        let cancelledView = try XCTUnwrap(cancelled.webView)
        try await waitJS("document.body?.textContent === 'Unauthorized'", cancelledView)
        try await waitUntil { !cancelledView.isLoading }
        XCTAssertEqual(cancel.requests.count, 1)
        XCTAssertFalse(cancelledServer.recordedHits().contains { $0.authorization == header })
    }

    private func makeWorkspace(
        rulesLoader: @escaping BrowserRuntime.RulesLoader = { _ in [] }
    ) throws -> BrowserWorkspace {
        let profile = UUID()
        stores.append(profile)
        let workspace = BrowserWorkspace(
            sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, rulesLoader: rulesLoader)
            },
            spaceLibrary: LibrarySpaceCatalog(profiles: [BrowserProfile(id: profile, name: "Flow Tests")], groups: [], appearances: [])
        )
        workspaces.append(workspace)
        _ = try workspace.newWindow()
        return workspace
    }

    private func fixture() throws -> PlaylistFixtureServer {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        return server
    }
    private func url(_ server: PlaylistFixtureServer, _ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(server.port)\(path)")!
    }
    private enum Timeout: Error { case expired }
    private func eval(_ source: String, _ view: WKWebView) async throws -> Any {
        var result: Result<Any, Error>?
        view.evaluateJavaScript(source, in: nil, in: .page) { result = $0 }
        try await waitUntil { result != nil }
        return try XCTUnwrap(result).get()
    }
    private func popupDiagnostics(controller: BrowserWindowController, opener: BrowserSession,
                                  essential: Bool, targetBlank: Bool) async -> String {
        let popup = controller.session === opener ? nil : controller.session
        let popupTabCount = controller.spaceTabRows.filter { $0.id != opener.id }.count
        let requests = opener.runtime?.popupCreationRequestCount ?? 0
        var openerState = "popup not created"
        if let view = popup?.webView {
            do {
                openerState = String(describing: try await eval("""
                    JSON.stringify({hasOpener: window.opener !== null,
                                    readyState: document.readyState, url: location.href})
                    """, view))
            } catch {
                openerState = "evaluation failed: \(error)"
            }
        }
        return "essential=\(essential), targetBlank=\(targetBlank), popupTabCount=\(popupTabCount), "
            + "popupURL=\(popup?.webView?.url?.absoluteString ?? "nil"), "
            + "createWebViewWithCalled=\(requests > 0) (count=\(requests)), window.opener=\(openerState)"
    }

    private func waitJS(_ source: String, _ view: WKWebView,
                        diagnostics: (() async -> String)? = nil) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if (try? await eval(source, view)) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let details = await diagnostics?() ?? ""
        XCTFail("Timed out waiting for JavaScript: \(source); \(details)")
        throw Timeout.expired
    }
    private func waitUntil(diagnostics: (() async -> String)? = nil,
                           _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        guard predicate() else {
            let details = await diagnostics?() ?? ""
            XCTFail("Popup/auth flow timed out; \(details)")
            throw Timeout.expired
        }
    }
}
