// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class PageDialogFlowTests: XCTestCase {
    private final class Presenter: PageDialogPresenting {
        var requests: [PageDialogRequest] = []
        var answers: [(PageDialogResponse) -> Void] = []
        var respond: ((PageDialogRequest) -> PageDialogResponse?)?
        var dismissals = 0
        func present(_ request: PageDialogRequest, in window: NSWindow,
                     answer: @escaping (PageDialogResponse) -> Void) -> () -> Void {
            requests.append(request)
            answers.append(answer)
            if let response = respond?(request) { answer(response) }
            return { self.dismissals += 1 }
        }
    }
    private var sessions: [BrowserSession] = []
    private var windows: [NSWindow] = []
    private var controllers: [BrowserWindowController] = []
    private var servers: [PlaylistFixtureServer] = []
    private var roots: [URL] = []
    private var savedSuppress = false
    private var savedTabbing = false

    override func setUp() async throws {
        executionTimeAllowance = 120
        savedSuppress = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    override func tearDown() async throws {
        for session in sessions { session.close() }
        sessions.removeAll()
        autoreleasepool {
            for window in windows {
                window.contentView?.subviews.forEach { $0.removeFromSuperview() }
                window.contentView = nil
                window.close()
            }
        }
        windows.removeAll()
        controllers.removeAll()
        for server in servers { server.stop() }
        servers.removeAll()
        for root in roots { try? FileManager.default.removeItem(at: root) }
        EngineStore.shared.suppressEnginesForTesting = savedSuppress
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
    }

    func testJavaScriptDialogsSuppressionRoutingAndTeardown() async throws {
        let server = try fixture()
        let page = try await open(server)
        let (session, webView, _, presenter) = page
        let runtime = try XCTUnwrap(session.runtime)
        var confirms = [true, false]
        var prompts: [String?] = ["rain", nil, ""]
        presenter.respond = { request in
            switch request.kind {
            case .confirm: return PageDialogResponse(accepted: confirms.removeFirst())
            case .prompt:
                let text = prompts.removeFirst()
                return PageDialogResponse(accepted: text != nil, text: text)
            default: return PageDialogResponse()
            }
        }
        let result = try await eval("JSON.stringify([alert('hello'),confirm('yes'),confirm('no'),prompt('name','seed'),prompt('cancel'),prompt('empty')])", webView)
        XCTAssertEqual(result as? String, "[null,true,false,\"rain\",null,\"\"]")
        XCTAssertEqual(presenter.requests.first?.title, "127.0.0.1:\(server.port) says")
        XCTAssertEqual(presenter.requests[3].defaultText, "seed")
        XCTAssertEqual(presenter.requests[0].origin, "http://127.0.0.1:\(server.port)")
        XCTAssertFalse(presenter.requests[0].offersSuppression)
        XCTAssertTrue(presenter.requests[1].offersSuppression)
        _ = try await eval("frames[0].postMessage('dialog','*')", webView)
        try await waitForJS("window.embeddedAnswer === 'done'", webView)
        XCTAssertEqual(presenter.requests.last?.title, "An embedded page at localhost:\(server.port) says")
        _ = try await eval("alert('x'.repeat(1200))", webView)
        XCTAssertEqual(presenter.requests.last?.message.count, 1_000)

        presenter.respond = { _ in PageDialogResponse() }
        _ = try await eval("prompt('a' + '\\u0301'.repeat(1000000), 'a' + '\\u0301'.repeat(1000000))", webView)
        XCTAssertEqual(presenter.requests.last?.message.utf16.count, 1_000)
        XCTAssertEqual(presenter.requests.last?.defaultText?.utf16.count, 1_000)

        try await reload(webView)
        presenter.requests.removeAll()
        presenter.respond = { [weak presenter] _ in PageDialogResponse(accepted: true, suppress: presenter?.requests.count == 2) }
        let suppressed = try await eval("JSON.stringify([confirm('first'),confirm('second'),confirm('third')])", webView)
        XCTAssertEqual(suppressed as? String, "[true,true,false]")
        XCTAssertEqual(presenter.requests.count, 2)
        try await reload(webView)
        presenter.respond = { _ in PageDialogResponse(accepted: true) }
        let reset = try await eval("confirm('reset')", webView)
        XCTAssertEqual(reset as? Bool, true)
        XCTAssertFalse(try XCTUnwrap(presenter.requests.last).offersSuppression)

        // Real JS stays pending in a background tab until selection.
        let shell = BrowserWindowController(session: session)
        controllers.append(shell)
        let dialogWindow = try XCTUnwrap(shell.window)
        windows.append(dialogWindow)
        dialogWindow.orderFront(nil)
        let selected = makeSession()
        shell.rebind(selected, showsCatalogTab: false)
        XCTAssertFalse(session.pageDialogVisible)
        let before = presenter.requests.count
        var background: Result<Any, Error>?
        webView.evaluateJavaScript("confirm('background')", in: nil, in: .page) { background = $0 }
        try await pause()
        XCTAssertEqual(presenter.requests.count, before)
        XCTAssertNil(background)
        shell.rebind(session, showsCatalogTab: false)
        XCTAssertTrue(session.pageDialogVisible)
        try await waitUntil { background != nil }
        XCTAssertEqual(try background?.get() as? Bool, true)

        // The actual queue handles simultaneous runtimes, FIFO, stale answers, and commits.
        presenter.respond = nil
        let other = makeSession()
        other.pageDialogWindow = dialogWindow
        other.pageDialogVisible = true
        other.activate()
        let otherRuntime = try XCTUnwrap(other.runtime)
        otherRuntime.pageDialogs.presenter = presenter
        let request = PageDialogRequest(kind: .confirm, title: "This page says", message: "queued",
                                        defaultText: nil, origin: nil, offersSuppression: false)
        var answers: [Bool] = []
        runtime.pageDialogs.submit(request) { answers.append($0.accepted) }
        let stale = try XCTUnwrap(presenter.answers.last)
        otherRuntime.pageDialogs.submit(request) { answers.append($0.accepted) }
        var cancelledKinds = 0
        for kind in [PageDialogRequest.Kind.alert, .prompt, .upload] {
            let queued = PageDialogRequest(kind: kind, title: "This page says", message: "queued",
                                           defaultText: "seed", origin: nil, offersSuppression: false)
            runtime.pageDialogs.submit(queued) { response in
                cancelledKinds += 1
                XCTAssertFalse(response.accepted)
                XCTAssertNil(response.text)
                XCTAssertNil(response.urls)
            }
        }
        let queuedCount = presenter.requests.count
        XCTAssertEqual(queuedCount, before + 2)
        runtime.pageDialogs.committed()
        XCTAssertEqual(answers, [false])
        XCTAssertEqual(cancelledKinds, 3)
        XCTAssertEqual(presenter.requests.count, queuedCount + 1)
        stale(PageDialogResponse(accepted: true))
        XCTAssertEqual(answers, [false])
        other.close()
        XCTAssertEqual(answers, [false, false])
        XCTAssertEqual(presenter.dismissals, 2)

        // Process termination drains active and queued requests through the delegate's path.
        let terminated = try await open(server)
        terminated.3.respond = nil
        let terminatedRuntime = try XCTUnwrap(terminated.0.runtime)
        var terminationAnswers = 0
        for kind in [PageDialogRequest.Kind.confirm, .alert, .prompt, .upload] {
            let item = PageDialogRequest(kind: kind, title: "This page says", message: "termination",
                                         defaultText: "seed", origin: nil, offersSuppression: false)
            terminatedRuntime.pageDialogs.submit(item) { response in
                terminationAnswers += 1
                XCTAssertFalse(response.accepted)
                XCTAssertNil(response.text)
                XCTAssertNil(response.urls)
            }
        }
        let terminatedLate = try XCTUnwrap(terminated.3.answers.last)
        terminatedRuntime.pageDialogs.processTerminated()
        XCTAssertEqual(terminationAnswers, 4)
        XCTAssertEqual(terminated.3.dismissals, 1)
        terminatedLate(PageDialogResponse(accepted: true))
        XCTAssertEqual(terminationAnswers, 4)

        // No window resolves all four kinds immediately and never reaches the presenter.
        let detached = makeSession()
        detached.activate()
        let detachedRuntime = try XCTUnwrap(detached.runtime)
        detachedRuntime.pageDialogs.presenter = presenter
        for kind in [PageDialogRequest.Kind.alert, .confirm, .prompt, .upload] {
            let noWindow = PageDialogRequest(kind: kind, title: "", message: "", defaultText: nil,
                                            origin: nil, offersSuppression: false)
            var called = 0
            detachedRuntime.pageDialogs.submit(noWindow) { response in
                called += 1
                XCTAssertFalse(response.accepted)
                XCTAssertNil(response.text)
                XCTAssertNil(response.urls)
            }
            XCTAssertEqual(called, 1)
        }
        XCTAssertEqual(presenter.requests.count, queuedCount + 1)

        // Keep the web view alive so the JS evaluation can report its cancelled answer.
        var closedResult: Result<Any, Error>?
        webView.evaluateJavaScript("confirm('close')", in: nil, in: .page) { closedResult = $0 }
        try await waitUntil { presenter.requests.last?.message == "close" }
        let late = try XCTUnwrap(presenter.answers.last)
        session.close()
        try await waitUntil { closedResult != nil }
        XCTAssertEqual(try closedResult?.get() as? Bool, false)
        late(PageDialogResponse(accepted: true))

        // Window close drains shown and queued requests even if sessions outlive it.
        let closing = try await open(server)
        closing.3.respond = nil
        let closingRuntime = try XCTUnwrap(closing.0.runtime)
        var windowAnswers = 0
        closingRuntime.pageDialogs.submit(request) { response in
            XCTAssertFalse(response.accepted); windowAnswers += 1
        }
        closing.0.pageDialogVisible = false
        closingRuntime.pageDialogs.submit(request) { _ in windowAnswers += 1 }
        closing.2.close()
        XCTAssertEqual(windowAnswers, 2)
        XCTAssertEqual(closing.3.dismissals, 1)
    }

    func testUploadThroughTrustedClickAndCancellation() async throws {
        let server = try fixture()
        let (session, webView, window, presenter) = try await open(server)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        roots.append(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let urls = [root.appendingPathComponent("one.txt"), root.appendingPathComponent("two.txt")]
        for url in urls { try Data("rain".utf8).write(to: url) }
        presenter.respond = { _ in PageDialogResponse(urls: urls) }
        try await clickUpload(webView, window)
        try await waitForJS("document.querySelector('input').files.length === 2", webView)
        let names = try await eval("JSON.stringify(Array.from(document.querySelector('input').files,f=>f.name))", webView)
        XCTAssertEqual(names as? String, "[\"one.txt\",\"two.txt\"]")
        XCTAssertEqual(presenter.requests.last?.kind, .upload)
        XCTAssertEqual(presenter.requests.last?.allowsMultipleSelection, true)
        XCTAssertEqual(presenter.requests.last?.allowsDirectories, false)
        _ = try await eval("document.querySelector('input').value = ''", webView)
        presenter.respond = { _ in PageDialogResponse() }
        try await clickUpload(webView, window)
        try await waitUntil { presenter.requests.count == 2 }
        let cancelled = try await eval("document.querySelector('input').files.length", webView)
        XCTAssertEqual(cancelled as? Int, 0)

        presenter.respond = nil
        try await clickUpload(webView, window)
        try await waitUntil { presenter.requests.count == 3 }
        let late = try XCTUnwrap(presenter.answers.last)
        try await reload(webView)
        XCTAssertEqual(presenter.dismissals, 1)
        late(PageDialogResponse(urls: urls))
        let afterNavigation = try await eval("document.querySelector('input').files.length", webView)
        XCTAssertEqual(afterNavigation as? Int, 0)
        session.close()
    }

    func testNativeSheetCancellationAndQueuePumping() async throws {
        // Forward every operation to AppKit; retain only the public alert and dismissal handles.
        final class RecordingPresenter: PageDialogPresenting {
            var alerts: [NSAlert] = []
            var dismissals: [() -> Void] = []
            lazy var native = NativePageDialogPresenter { [unowned self] in
                let alert = NSAlert()
                self.alerts.append(alert)
                return alert
            }
            func present(_ request: PageDialogRequest, in window: NSWindow,
                         answer: @escaping (PageDialogResponse) -> Void) -> () -> Void {
                let dismiss = native.present(request, in: window, answer: answer)
                dismissals.append(dismiss)
                return dismiss
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        window.orderFront(nil)
        var currentWindow: NSWindow? = window
        let dialogs = PageDialogs(window: { currentWindow }, shown: { true })
        defer { dialogs.close() }
        let presenter = RecordingPresenter()
        dialogs.presenter = presenter
        var answers: [Bool] = []
        var endedSheets = 0
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification, object: window, queue: .main
        ) { _ in MainActor.assumeIsolated { endedSheets += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        for kind in [PageDialogRequest.Kind.confirm, .prompt] {
            let request = PageDialogRequest(kind: kind, title: "This page says", message: "Native lifecycle",
                                            defaultText: "seed", origin: nil, offersSuppression: false)
            dialogs.submit(request) { answers.append($0.accepted) }
        }
        XCTAssertEqual(presenter.alerts.count, 1)
        let confirm = try XCTUnwrap(presenter.alerts.first)
        XCTAssertTrue(window.attachedSheet === confirm.window)
        try XCTUnwrap(presenter.dismissals.first)()
        try await waitUntil { answers.count == 1 && presenter.alerts.count == 2 && endedSheets >= 1 }
        XCTAssertEqual(answers, [false])
        XCTAssertNil(confirm.window.sheetParent)
        let prompt = presenter.alerts[1]
        XCTAssertTrue(window.attachedSheet === prompt.window)
        XCTAssertEqual((prompt.accessoryView as? NSTextField)?.stringValue, "seed")
        presenter.dismissals[1]()
        try await waitUntil { answers.count == 2 && window.attachedSheet == nil && endedSheets >= 2 }
        XCTAssertEqual(answers, [false, false])
        presenter.dismissals.forEach { $0() }
        try await pause()
        XCTAssertEqual(answers.count, 2)

        // Moving an owner cancels its active native sheet in the old window.
        let request = PageDialogRequest(kind: .confirm, title: "This page says", message: "Moving tab",
                                        defaultText: nil, origin: nil, offersSuppression: false)
        dialogs.submit(request) { answers.append($0.accepted) }
        XCTAssertTrue(window.attachedSheet === presenter.alerts[2].window)
        let destination = NSWindow(contentRect: window.frame, styleMask: [.titled, .closable],
                                   backing: .buffered, defer: false)
        destination.isReleasedWhenClosed = false
        windows.append(destination)
        currentWindow = destination
        PageDialogQueue.shared.pump()
        try await waitUntil { window.attachedSheet == nil }
        XCTAssertEqual(answers, [false, false, false])
        XCTAssertNil(destination.attachedSheet)
    }

    private func makeSession() -> BrowserSession {
        let session = BrowserSession(browsingContext: BrowsingContext(mode: .privateBrowsing), rulesLoader: { _ in [] })
        sessions.append(session)
        return session
    }

    private func fixture() throws -> PlaylistFixtureServer {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        server.setRoutes([
            "/dialogs": """
            <html><body><input type="file" multiple style="position:absolute;left:20px;top:20px;width:240px;height:40px">
            <iframe src="http://localhost:\(server.port)/frame" onload="window.frameReady=true"></iframe>
            <script>window.addEventListener('message',e=>{if(e.data==='done')window.embeddedAnswer='done'})</script>
            </body></html>
            """,
            "/frame": "<script>addEventListener('message',()=>{alert('embedded');parent.postMessage('done','*')})</script>"
        ])
        return server
    }

    private func open(_ server: PlaylistFixtureServer) async throws -> (BrowserSession, WKWebView, NSWindow, Presenter) {
        let session = makeSession()
        session.activate()
        let webView = try XCTUnwrap(session.webView)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        webView.frame = window.contentView!.bounds
        webView.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(webView)
        window.orderFront(nil)
        session.pageDialogWindow = window
        session.pageDialogVisible = true
        let presenter = Presenter()
        session.runtime?.pageDialogs.presenter = presenter
        session.enqueueLoad(URL(string: "http://127.0.0.1:\(server.port)/dialogs")!)
        try await waitForJS("window.frameReady === true", webView)
        return (session, webView, window, presenter)
    }

    private func reload(_ webView: WKWebView) async throws {
        _ = try await eval("window.frameReady = false", webView)
        webView.reload()
        try await waitForJS("window.frameReady === true", webView)
    }

    private func clickUpload(_ webView: WKWebView, _ window: NSWindow) async throws {
        // Same trusted WebKit mouse-event route as LinkPreviewTests, never performClick.
        let location = webView.convert(NSPoint(x: 100, y: webView.isFlipped ? 40 : webView.bounds.height - 40), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        webView.mouseDown(with: try event(.leftMouseDown))
        try await pause()
        webView.mouseUp(with: try event(.leftMouseUp))
    }

    private enum Timeout: Error { case expired }
    private func eval(_ source: String, _ webView: WKWebView) async throws -> Any {
        var result: Result<Any, Error>?
        webView.evaluateJavaScript(source, in: nil, in: .page) { result = $0 }
        try await waitUntil { result != nil }
        return try XCTUnwrap(result).get()
    }
    private func waitForJS(_ source: String, _ webView: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if (try? await eval(source, webView)) as? Bool == true { return }
            try await pause()
        }
        XCTFail("Timed out waiting for JavaScript: \(source)")
        throw Timeout.expired
    }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline { try await pause() }
        guard predicate() else { XCTFail("Dialog flow timed out"); throw Timeout.expired }
    }
    private func pause() async throws { try await Task.sleep(nanoseconds: 100_000_000) }
}
