// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class LinkPreviewTests: XCTestCase {
    private var savedTabbing = false
    private var savedSuppress = false
    private var roots: [URL] = []
    private var windows: [NSWindow] = []
    private var workspaces: [BrowserWorkspace] = []
    private var servers: [PlaylistFixtureServer] = []
    private var storeIDs: [UUID] = []

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        savedSuppress = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
    }

    override func tearDown() async throws {
        DownloadCoordinator.shared.linkedFileObserver = nil
        let owned = ownedWindows()
        for workspace in workspaces {
            workspace.closeAll(recordClosedTabs: false)
        }
        workspaces = []
        await releasePageWindows(owned)
        for server in servers {
            server.stop()
        }
        servers = []
        EngineStore.shared.suppressEnginesForTesting = savedSuppress
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots = []
        let ids = storeIDs
        storeIDs = []
        for id in ids where id != BrowserProfile.personalID {
            try await removeStoreWhenReleased(id)
        }
    }

    /// Workspace windows stay on `NSApp` after the controller is released. The network
    /// process keeps a named store in use until each web view has been released.
    private func ownedWindows() -> [NSWindow] {
        var owned = windows
        for workspace in workspaces {
            for controller in workspace.controllers {
                guard let window = controller.window else { continue }
                if !owned.contains(where: { $0 === window }) {
                    owned.append(window)
                }
            }
        }
        return owned
    }

    private func sever(_ view: NSView) {
        for subview in view.subviews {
            sever(subview)
        }
        guard let webView = view as? WKWebView else { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.removeAllScriptMessageHandlers()
    }

    /// `WKWebsiteDataStore.remove` stays "in use" until every web view is deallocated.
    /// AppKit autoreleases the previous content view, so the nil happens inside a pool we pop
    /// before the remove. The test method's own pool is still on the stack.
    private func releasePageWindows(_ owned: [NSWindow]) async {
        autoreleasepool {
            for window in owned {
                if let content = window.contentView {
                    sever(content)
                }
                window.contentViewController = nil
                window.contentView = nil
                window.close()
            }
        }
        windows = []
        await nextMainTurn()
        await nextMainTurn()
    }


    /// Real pointer capture used to leave image actions on WebKit's unhandled download path.
    func testTrustedImageMenuOpensPrivateTabAndCopiesToNamedPasteboard() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
        let image = loopback(server, "/picture.png").absoluteString
        server.servePNG(path: "/picture.png", data: try XCTUnwrap(Data(base64Encoded: png)))
        let dataPrefix = "data:image/png;base64," + png + "#"
        let dataImages = [2047, 2048].map { size in
            dataPrefix + String(repeating: "a", count: size - dataPrefix.utf8.count)
        }
        server.setRoutes(["/image": """
            <html><body style='margin:0'>
            <img id='picture' width='100' height='100' style='position:absolute;left:0' src='\(image)'>
            <img width='100' height='100' style='position:absolute;left:100px' src='\(dataImages[0])'>
            <img width='100' height='100' style='position:absolute;left:200px' src='\(dataImages[1])'>
            </body></html>
            """])

        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .privateBrowsing), rulesLoader: { _ in [] })
        })
        workspaces.append(workspace)
        let controller = try workspace.newWindow()
        let sourceSession = controller.session
        sourceSession.activate()
        let webView = try XCTUnwrap(sourceSession.webView as? RainWebView)
        let window = host(webView)
        WindowOrdering.makeKeyAndOrderFront(window)
        sourceSession.enqueueLoad(loopback(server, "/image"))
        let loaded = await waitUntil(timeout: 5) { sourceSession.committedURL?.path == "/image" && webView.isLoading == false }
        XCTAssertTrue(loaded)
        let board = NSPasteboard(name: .init("rain.image.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        webView.contextPasteboard = { board }
        // Data images cannot navigate a top-level tab. Check both sides of the 2 KB copy limit.
        for (index, dataImage) in dataImages.enumerated() {
            let (dataMenu, _) = try await captureContextMenu(
                at: CGPoint(x: 140 + index * 100, y: 40), webView: webView, window: window,
                armGesture: { webView.beginContextMenuGesture($0) }
            )
            XCTAssertFalse(dataMenu.items.contains { $0.identifier?.rawValue == "rain.image.openInNewTab" })
            XCTAssertTrue(dataMenu.items.contains { $0.identifier?.rawValue == "rain.image.saveAs" })
            let copy = dataMenu.items.first { $0.identifier?.rawValue == "rain.image.copyAddress" }
            if dataImage.utf8.count < 2048 {
                let copy = try XCTUnwrap(copy)
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
                XCTAssertEqual(board.string(forType: .string), dataImage)
            } else {
                XCTAssertNil(copy)
            }
        }
        let (menu, event) = try await captureContextMenu(
            at: CGPoint(x: 40, y: 40), webView: webView, window: window,
            armGesture: { webView.beginContextMenuGesture($0) }
        )
        let diagnostics = "at menu: \(webView.lastMenuRecordDiagnostics); now: \(webView.contextRecordDiagnostics); items=" +
            menu.items.map { "\($0.title) [\($0.identifier?.rawValue ?? "nil")]" }.joined(separator: "; ")
        for identifier in ["rain.image.openInNewTab", "rain.image.saveAs", "rain.image.copyAddress"] {
            XCTAssertNotNil(menu.items.first { $0.identifier?.rawValue == identifier }, diagnostics)
        }
        XCTAssertFalse(menu.items.contains { $0.identifier?.rawValue == "WKMenuItemIdentifierDownloadImage" })
        let copy = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "rain.image.copyAddress" }, diagnostics)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
        XCTAssertEqual(board.string(forType: .string), image)
        var savedImage: URL?
        DownloadCoordinator.shared.linkedFileObserver = { savedImage = $0 }
        defer { DownloadCoordinator.shared.linkedFileObserver = nil }
        let save = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "rain.image.saveAs" }, diagnostics)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(save.action), to: save.target, from: save))
        XCTAssertEqual(savedImage?.absoluteString, image)
        let previous = controller.sidebarModel.normal.count
        let open = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "rain.image.openInNewTab" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(open.action), to: open.target, from: open))
        XCTAssertEqual(controller.sidebarModel.normal.count, previous + 1)
        XCTAssertTrue(controller.session.isPrivate)
        XCTAssertEqual(controller.session.addressText, image)
        let imageSession = controller.session
        let navigated = await waitUntil(timeout: 5) {
            imageSession.webView?.isLoading == false && imageSession.committedURL?.absoluteString == image
        }
        XCTAssertTrue(navigated, "Image tab did not finish navigating: \(imageSession.addressText)")
        // The consumed epoch must not authorize another image menu.
        let reused = NSMenu()
        webView.willOpenMenu(reused, with: event)
        XCTAssertFalse(reused.items.contains { $0.identifier?.rawValue.hasPrefix("rain.image.") == true })


    }

    /// Regression: zoomed linked photos lost both Rain and WebKit actions.
    func testZoomedPhotoMenusAndMissingRecordFailOpen() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
        server.servePNG(path: "/photo.png", data: try XCTUnwrap(Data(base64Encoded: png)))
        let image = loopback(server, "/photo.png").absoluteString
        let linked = loopback(server, "/story").absoluteString
        server.setRoutes(["/photos": """
            <html><body style='margin:0;height:2000px'>
            <a class='ph' href='/story' tabindex='-1' aria-hidden='true'><img id='linked' width='80' height='80' src='\(image)' srcset='\(image) 1x'></a>
            <img id='image' width='80' height='80' src='\(image)'>
            <a href='/story' style='position:absolute;left:0;top:100px;width:100px;height:30px'>Story</a>
            </body></html>
            """])
        let session = makeDirectSession()
        defer { session.close() }
        session.activate()
        let webView = try XCTUnwrap(session.webView as? RainWebView)
        let window = host(webView)
        WindowOrdering.makeKeyAndOrderFront(window)
        session.enqueueLoad(loopback(server, "/photos"))
        let loaded = await waitUntil(timeout: 5) { session.committedURL?.path == "/photos" && !webView.isLoading }
        XCTAssertTrue(loaded)
        let board = NSPasteboard(name: .init("rain.zoom.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        webView.contextPasteboard = { board }
        for pinch in [false, true] {
            webView.pageZoom = pinch ? 1 : 1.5
            webView.magnification = pinch ? 1.5 : 1
            _ = try await eval("window.scrollTo(0, 12); 0", webView: webView)
            // Bound layout settling; all menu and tracking waits below are bounded too.
            try await Task.sleep(nanoseconds: 100_000_000)
            for id in ["linked", "image"] {
                let point = try await cssPoint("""
                    (function(){ var r = document.getElementById('\(id)').getBoundingClientRect();
                    var v = window.visualViewport;
                    return {x:r.left+r.width/2-(v?v.offsetLeft:0), y:r.top+r.height/2-(v?v.offsetTop:0)}; })()
                    """, webView: webView)
                let (menu, _) = try await captureContextMenu(at: point, webView: webView, window: window,
                    armGesture: { webView.beginContextMenuGesture($0) })
                for (identifier, expected) in [("rain.image.copyAddress", image)] +
                    (id == "linked" ? [("rain.link.copyLink", linked)] : []) {
                    let item = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == identifier }, webView.lastMenuRecordDiagnostics)
                    XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
                    XCTAssertEqual(board.string(forType: .string), expected)
                }
                XCTAssertNotNil(menu.items.first { $0.identifier?.rawValue == "rain.image.openInNewTab" })
            }
        }
        // Drop a real trusted capture immediately before menu preparation. Every original
        // item (including WebKit's link commands) must survive with its action and target.
        webView.pageZoom = 1
        webView.magnification = 1
        _ = try await eval("window.scrollTo(0,0); 0", webView: webView)
        try await Task.sleep(nanoseconds: 100_000_000)
        var originals: [NSMenuItem] = []
        webView.contextMenuPreparationObserver = { menu in
            originals = menu.items
            webView.noteUnrelatedInput()
        }
        defer { webView.contextMenuPreparationObserver = nil }
        let (menu, _) = try await captureContextMenu(at: CGPoint(x: 40, y: 110), webView: webView, window: window,
            armGesture: { webView.beginContextMenuGesture($0) })
        XCTAssertTrue(originals.contains { $0.identifier.map { $0.rawValue.contains("Link") } == true })
        XCTAssertEqual(menu.items.map(ObjectIdentifier.init), originals.map(ObjectIdentifier.init))
    }

    /// Regression: a cancelled right-click must never lend A's URL to B's Control-click.
    func testCancelledContextMenuCannotReplayIntoNonInputControlClickOrExpiredCallback() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))
        server.servePNG(path: "/a.png", data: png)
        server.servePNG(path: "/b.png", data: png)
        let a = loopback(server, "/a.png")
        let b = loopback(server, "/b.png")
        server.setRoutes(["/cancelled-menu": """
            <html><body style='margin:0'>
            <img width='100' height='100' style='position:absolute;left:0' src='\(a.absoluteString)'
                 oncontextmenu='event.preventDefault(); history.replaceState(null, "", "/moved")'>
            <img width='100' height='100' style='position:absolute;left:120px' src='\(b.absoluteString)'>
            </body></html>
            """])
        let session = makeDirectSession()
        defer { session.close() }
        session.activate()
        let webView = try XCTUnwrap(session.webView as? RainWebView)
        let window = host(webView)
        WindowOrdering.makeKeyAndOrderFront(window)
        let monitor = LinkClickMonitor(window: window)
        defer { monitor.stop() }
        session.enqueueLoad(loopback(server, "/cancelled-menu"))
        let loaded = await waitUntil(timeout: 5) {
            session.committedURL?.path == "/cancelled-menu" && !webView.isLoading
        }
        XCTAssertTrue(loaded)
        let opener = PreviewOpener()
        webView.linkDelegate = opener
        let board = NSPasteboard(name: .init("rain.epoch.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        webView.contextPasteboard = { board }
        var captured: NSMenu?
        var trackingEnded: XCTNSNotificationExpectation?
        webView.contextMenuObserver = { menu in
            captured = menu
            trackingEnded = XCTNSNotificationExpectation(name: NSMenu.didEndTrackingNotification, object: menu)
            DispatchQueue.main.async { menu.cancelTrackingWithoutAnimation() }
        }
        defer { webView.contextMenuObserver = nil }

        func send(_ point: CGPoint, control: Bool = false) throws -> NSEvent {
            let event = try pageEvent(point, type: control ? .leftMouseDown : .rightMouseDown,
                                      flags: control ? .control : [], webView: webView, window: window)
            monitor.handle(event)
            let local = webView.convert(event.locationInWindow, from: nil)
            let target = try XCTUnwrap(webView.hitTest(webView.convert(local, to: webView.superview)))
            if control { target.mouseDown(with: event) } else { target.rightMouseDown(with: event) }
            return event
        }
        let capturesBeforeA = webView.locatedLinkCount
        let cancelledA = try send(CGPoint(x: 40, y: 40))
        let retiredA = await waitUntil(timeout: 5) {
            webView.locatedLinkCount > capturesBeforeA && !webView.locatedLink(matching: a)
                && webView.contextRecordDiagnostics.contains("retired: page cancelled")
        }
        XCTAssertTrue(retiredA, webView.contextRecordDiagnostics)
        // Accessibility-style callback with no observed native input, inside the 1 s deadline.
        webView.linkUptime = { cancelledA.timestamp + 0.6 }
        let kitEvent = try XCTUnwrap(NSEvent.otherEvent(
            with: .appKitDefined, location: .zero, modifierFlags: [],
            timestamp: cancelledA.timestamp - 0.1, windowNumber: window.windowNumber,
            context: nil, subtype: 0, data1: 0, data2: 0
        ))
        let nonInputMenu = NSMenu()
        webView.contextMenuObserver = nil
        webView.willOpenMenu(nonInputMenu, with: kitEvent)
        XCTAssertFalse(nonInputMenu.items.contains { $0.identifier?.rawValue.hasPrefix("rain.") == true },
                       webView.contextRecordDiagnostics)
        webView.linkUptime = { ProcessInfo.processInfo.systemUptime }
        webView.contextMenuObserver = { menu in
            captured = menu
            trackingEnded = XCTNSNotificationExpectation(name: NSMenu.didEndTrackingNotification, object: menu)
            DispatchQueue.main.async { menu.cancelTrackingWithoutAnimation() }
        }
        XCTAssertNil(captured, "A prevented the native context menu")
        if let ended = trackingEnded {
            await fulfillment(of: [ended], timeout: 5)
            await nextMainTurn()
        }
        captured = nil
        trackingEnded = nil
        _ = try send(CGPoint(x: 160, y: 40), control: true)
        let shown = await waitUntil(timeout: 5) { captured != nil }
        XCTAssertTrue(shown, webView.contextRecordDiagnostics)
        let ended = try XCTUnwrap(trackingEnded, webView.contextRecordDiagnostics)
        await fulfillment(of: [ended], timeout: 5)
        await nextMainTurn()
        let menu = try XCTUnwrap(captured)
        for item in menu.items where item.identifier?.rawValue.hasPrefix("rain.image.") == true {
            opener.imageURLs = []
            board.clearContents()
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            if item.identifier?.rawValue == "rain.image.copyAddress" {
                XCTAssertEqual(board.string(forType: .string), b.absoluteString)
            } else {
                XCTAssertEqual(opener.imageURLs, [b])
            }
        }

        // Hold fresh captures before their dispatch results for independent callback/input/expiry checks.
        webView.contextMenuObserver = nil
        func pendingCapture() throws -> NSEvent {
            let event = try pageEvent(CGPoint(x: 40, y: 40), type: .rightMouseDown, flags: [],
                                      webView: webView, window: window)
            monitor.handle(event)
            webView.testingStoreLink(url: a, text: "A", pagePoint: CGPoint(x: 40, y: 40),
                                     type: "contextmenu")
            return event
        }
        let pending = try pendingCapture()
        XCTAssertTrue(webView.locatedLink(matching: a))
        webView.linkUptime = { pending.timestamp + 0.6 }
        let pendingMenu = NSMenu()
        webView.willOpenMenu(pendingMenu, with: kitEvent)
        XCTAssertTrue(pendingMenu.items.contains { $0.identifier?.rawValue.hasPrefix("rain.") == true },
                      webView.contextRecordDiagnostics)
        let copy = try XCTUnwrap(pendingMenu.items.first { $0.identifier?.rawValue == "rain.link.copyLink" })
        board.clearContents()
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
        XCTAssertEqual(board.string(forType: .string), a.absoluteString)
        webView.linkUptime = { ProcessInfo.processInfo.systemUptime }

        let retired = try pendingCapture()
        XCTAssertTrue(webView.locatedLink(matching: a))
        monitor.handle(escapeEvent(window))
        let retiredMenu = NSMenu()
        webView.willOpenMenu(retiredMenu, with: retired)
        XCTAssertFalse(retiredMenu.items.contains { $0.identifier?.rawValue.hasPrefix("rain.") == true })

        let expiring = try pendingCapture()
        XCTAssertTrue(webView.locatedLink(matching: a))
        // Advance the existing native-uptime seam past the deadline for a non-input callback.
        webView.linkUptime = { expiring.timestamp + 1.001 }
        defer { webView.linkUptime = { ProcessInfo.processInfo.systemUptime } }
        let expiredMenu = NSMenu()
        webView.willOpenMenu(expiredMenu, with: kitEvent)
        XCTAssertFalse(expiredMenu.items.contains { $0.identifier?.rawValue.hasPrefix("rain.") == true })
    }

    /// Context menu, non-link clear, iframe correlation, and a gesture that must not
    /// inherit another frame's link. A second frame in one epoch adds no Rain items.
    func testContextMenuUsesTheGestureEpoch() async throws {
        let source = BrowserScripts.rawSource(named: "link-context", replacements: ["link_handler": "rainLink"])
        XCTAssertFalse(source.contains("mouseover"))
        XCTAssertTrue(source.contains("isTrusted"))
        XCTAssertTrue(source.contains("pagehide"))
        XCTAssertTrue(source.contains("token: frameToken"))
        XCTAssertFalse(source.contains("performance.timeOrigin"))
        XCTAssertTrue(source.contains("nonce"))
        XCTAssertTrue(source.contains("sequence"))
        XCTAssertTrue(source.contains("altKey"))
        for name in ["contextmenu", "mousedown", "click"] {
            XCTAssertTrue(source.contains("\"\(name)\""))
        }

        let facts = LinkFrameFacts(requestURL: URL(string: "http://127.0.0.1/frame")!, origin: "http://127.0.0.1")
        let frame = "http://127.0.0.1/frame"
        let prefix = "http://127.0.0.1/"
        let exact = prefix + String(repeating: "a", count: LinkCapture.maximumHrefUTF8Bytes - prefix.utf8.count)
        XCTAssertEqual(exact.utf8.count, LinkCapture.maximumHrefUTF8Bytes)
        XCTAssertNotNil(LinkCapture.accept(body: ["href": exact, "text": "ok", "frame": frame], facts: facts))
        XCTAssertNil(LinkCapture.accept(body: ["href": exact + "a", "text": "ok", "frame": frame], facts: facts))
        XCTAssertNil(LinkCapture.accept(body: ["href": "javascript:alert(1)", "text": "x", "frame": frame], facts: facts))
        XCTAssertNil(LinkCapture.accept(body: ["href": "http://user:pass@127.0.0.1/secret", "text": "x", "frame": frame], facts: facts))
        XCTAssertNil(LinkCapture.accept(body: ["href": "https://127.0.0.1/ok", "text": "x", "frame": "http://wrong.example/"], facts: facts))
        XCTAssertNotNil(LinkCapture.accept(body: ["href": "https://127.0.0.1/ok", "text": "x", "frame": frame], facts: facts))

        let savedTesting = DownloadCoordinator.shared.testing
        DownloadCoordinator.shared.testing = true
        defer {
            DownloadCoordinator.shared.linkedFileObserver = nil
            DownloadCoordinator.shared.resetForTesting()
            DownloadCoordinator.shared.testing = savedTesting
        }
        let page = try await openTwinFrames(linkPath: "/linked", preventClick: true)
        defer { page.session.close() }
        let webView = page.webView
        let window = page.window
        let linked = page.linked

        try await postLink(
            """
            (function(){
              var link = document.getElementById("go");
              if (!link) return;
              for (var i = 0; i < 40; i++) {
                var name = i % 3 === 0 ? "contextmenu" : (i % 3 === 1 ? "mousedown" : "click");
                link.dispatchEvent(new MouseEvent(name, {bubbles:true, cancelable:true, clientX:8, clientY:8}));
              }
            })()
            """,
            in: try await childFrame(page),
            webView: webView
        )
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(webView.acceptedLinkCount, 0)
        XCTAssertEqual(webView.locatedLinkCount, 0)

        let iframePoint = try await cssPoint(
            """
            (function(){
              var box = document.getElementById("a").getBoundingClientRect();
              var link = document.getElementById("a").contentDocument.getElementById("go").getBoundingClientRect();
              return {x: box.left + link.left + link.width / 2, y: box.top + link.top + link.height / 2};
            })()
            """,
            webView: webView
        )
        try await trustedClick(at: iframePoint, webView: webView, window: window)
        let parked = await waitUntil { webView.locatedLink(matching: linked) }
        XCTAssertTrue(parked, "iframe click did not record a link (accepted=\(webView.acceptedLinkCount))")
        try await settleParkedPost(on: webView)

        let plainPoint = try await cssPoint(
            """
            (function(){
              var rect = document.getElementById("plain").getBoundingClientRect();
              return {x: rect.left + 12, y: rect.top + 8};
            })()
            """,
            webView: webView
        )
        let plainHit = await hitDescription(at: plainPoint, webView: webView)
        let right = try pageEvent(plainPoint, type: .rightMouseDown, flags: [], webView: webView, window: window)
        page.monitor.handle(right)
        XCTAssertFalse(webView.locatedLink(matching: linked), "right-click kept another frame's link")
        await nextMainTurn()
        let plainMenu = webKitLinkMenu()
        webView.willOpenMenu(plainMenu, with: right)
        assertWebKitLinkItemsPreserved(plainMenu)
        XCTAssertFalse(plainMenu.items.contains { $0.identifier?.rawValue.hasPrefix("rain.link.") == true }, plainHit)

        let parentLink = loopback(page.server, "/parent-link")
        let parentPoint = try await cssPoint(
            """
            (function(){
              var rect = document.getElementById("parent").getBoundingClientRect();
              return {x: rect.left + rect.width / 2, y: rect.top + rect.height / 2};
            })()
            """,
            webView: webView
        )
        var opened: [URL] = []
        page.session.onOpenLinkPreview = { opened.append($0) }
        let (parentMenu, menuEvent) = try await captureContextMenu(
            at: parentPoint, webView: webView, window: window,
            armGesture: { page.monitor.handle($0) }
        )
        let parentIDs = parentMenu.items.compactMap { $0.identifier?.rawValue }
        XCTAssertEqual(Array(parentIDs.prefix(7)), [
            "rain.link.openInSplit",
            "rain.link.openInNewTab",
            "rain.link.openInNewWindow",
            "rain.link.openInPreview",
            "rain.link.downloadLinkedFile",
            "rain.link.addToReadingList",
            "rain.link.copyLink",
        ])
        XCTAssertEqual(parentMenu.items.prefix(7).map(\.title), [
            "Open in Split",
            "Open Link in New Tab",
            "Open Link in New Window",
            "Open in Preview",
            "Download Linked File",
            "Add Link to Reading List",
            "Copy Link",
        ])
        XCTAssertFalse(parentIDs.contains("WKMenuItemIdentifierOpenLink"))
        XCTAssertFalse(parentIDs.contains("WKMenuItemIdentifierDownloadLinkedFile"))
        let openPreview = try XCTUnwrap(parentMenu.items.first { $0.identifier?.rawValue == "rain.link.openInPreview" })
        XCTAssertTrue(NSApp.sendAction(openPreview.action!, to: openPreview.target, from: openPreview))
        XCTAssertEqual(opened, [parentLink])
        var downloaded: [URL] = []
        DownloadCoordinator.shared.linkedFileObserver = { downloaded.append($0) }
        let download = try XCTUnwrap(parentMenu.items.first { $0.identifier?.rawValue == "rain.link.downloadLinkedFile" })
        XCTAssertTrue(NSApp.sendAction(download.action!, to: download.target, from: download))
        XCTAssertEqual(downloaded, [parentLink])
        let readingList = try XCTUnwrap(parentMenu.items.first { $0.identifier?.rawValue == "rain.link.addToReadingList" })
        XCTAssertTrue(readingList.isEnabled)

        let privateSession = BrowserSession(
            browsingContext: BrowsingContext(mode: .privateBrowsing),
            rulesLoader: { _ in [] }
        )
        privateSession.activate()
        defer { privateSession.close() }
        let privateWeb = try XCTUnwrap(privateSession.webView as? RainWebView)
        XCTAssertFalse(privateWeb.configuration.websiteDataStore.isPersistent)
        XCTAssertNil(privateWeb.configuration.websiteDataStore.identifier)
        let privateWindow = host(privateWeb)
        let privateEvent = try pageEvent(CGPoint(x: 30, y: 40), type: .rightMouseDown, flags: [], webView: privateWeb, window: privateWindow)
        let privatePoint = try XCTUnwrap(privateWeb.pagePoint(for: privateEvent))
        privateWeb.beginContextMenuGesture(privateEvent)
        privateWeb.testingStoreLink(
            url: parentLink, text: "Hidden", pagePoint: privatePoint,
            type: "contextmenu"
        )
        let privateMenu = webKitLinkMenu()
        privateWeb.willOpenMenu(privateMenu, with: privateEvent)
        let privateReading = try XCTUnwrap(privateMenu.items.first { $0.identifier?.rawValue == "rain.link.addToReadingList" })
        XCTAssertFalse(privateReading.isEnabled)

        let again = webKitLinkMenu()
        webView.willOpenMenu(again, with: menuEvent)
        assertWebKitLinkItemsPreserved(again)

        // Separate direct-menu subcase: fabricated unrelated items must survive replacement.
        let syntheticEvent = try pageEvent(parentPoint, type: .rightMouseDown, flags: [], webView: webView, window: window)
        let syntheticPoint = try XCTUnwrap(webView.pagePoint(for: syntheticEvent))
        webView.beginContextMenuGesture(syntheticEvent)
        webView.testingStoreLink(
            url: parentLink, text: "Parent", pagePoint: syntheticPoint,
            type: "contextmenu"
        )
        let syntheticMenu = webKitLinkMenu()
        webView.willOpenMenu(syntheticMenu, with: syntheticEvent)
        let syntheticIDs = syntheticMenu.items.compactMap { $0.identifier?.rawValue }
        XCTAssertTrue(syntheticIDs.contains("rain.link.openInPreview"))
        XCTAssertFalse(syntheticIDs.contains("WKMenuItemIdentifierOpenLink"))
        XCTAssertFalse(syntheticIDs.contains("WKMenuItemIdentifierDownloadLinkedFile"))
        XCTAssertTrue(syntheticIDs.contains("WKMenuItemIdentifierCopyImage"))
        XCTAssertTrue(syntheticIDs.contains("WKMenuItemIdentifierCopy"))

        // Every candidate requires a pointer match. The nearby link wins over a distant one.
        let multipleEvent = try pageEvent(parentPoint, type: .rightMouseDown, flags: [], webView: webView, window: window)
        let multiplePoint = try XCTUnwrap(webView.pagePoint(for: multipleEvent))
        webView.beginContextMenuGesture(multipleEvent)
        let oldArm = try XCTUnwrap(webView.testingLinkArm)
        webView.testingStoreLink(url: linked, text: "Distant", frameToken: "distant",
            pagePoint: CGPoint(x: multiplePoint.x + 100, y: multiplePoint.y + 100),
            type: "contextmenu")
        webView.testingStoreLink(url: parentLink, text: "Nearby", frameToken: "nearby",
            pagePoint: multiplePoint, type: "contextmenu")
        let multipleMenu = webKitLinkMenu()
        webView.willOpenMenu(multipleMenu, with: multipleEvent)
        let multiplePreview = try XCTUnwrap(multipleMenu.items.first { $0.identifier?.rawValue == "rain.link.openInPreview" })
        opened.removeAll()
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(multiplePreview.action), to: multiplePreview.target, from: multiplePreview))
        XCTAssertEqual(opened, [parentLink])

        let expiredEvent = try pageEvent(CGPoint(x: 30, y: 40), type: .rightMouseDown, flags: [], webView: webView, window: window)
        let expiredPoint = try XCTUnwrap(webView.pagePoint(for: expiredEvent))
        webView.beginContextMenuGesture(expiredEvent)
        webView.testingStoreLink(
            url: parentLink, text: "Old", pagePoint: expiredPoint,
            arm: (nonce: webView.testingLinkArm!.nonce, sequence: oldArm.sequence), type: "contextmenu"
        )
        let expired = webKitLinkMenu()
        webView.willOpenMenu(expired, with: expiredEvent)
        assertWebKitLinkItemsPreserved(expired)

        // Nonce equality is independent of sequence equality during an active arm.
        let wrongNonceEvent = try pageEvent(parentPoint, type: .rightMouseDown, flags: [], webView: webView, window: window)
        webView.beginContextMenuGesture(wrongNonceEvent)
        let currentArm = try XCTUnwrap(webView.testingLinkArm)
        let wrongNoncePoint = try XCTUnwrap(webView.pagePoint(for: wrongNonceEvent))
        webView.testingStoreLink(
            url: parentLink, text: "Wrong nonce", pagePoint: wrongNoncePoint,
            arm: (nonce: UUID().uuidString, sequence: currentArm.sequence), type: "contextmenu"
        )
        XCTAssertFalse(webView.locatedLink(matching: parentLink))
        let wrongNonceMenu = webKitLinkMenu()
        webView.willOpenMenu(wrongNonceMenu, with: wrongNonceEvent)
        assertWebKitLinkItemsPreserved(wrongNonceMenu)

        let clearEvent = try pageEvent(CGPoint(x: 18, y: 18), type: .rightMouseDown, flags: [], webView: webView, window: window)
        let clearPoint = try XCTUnwrap(webView.pagePoint(for: clearEvent))
        webView.beginContextMenuGesture(clearEvent)
        webView.testingStoreLink(
            url: parentLink, text: "Parent", pagePoint: clearPoint,
            type: "contextmenu"
        )
        let clearedBefore = webView.clearedLinkCount
        try await postLink(
            "window.webkit.messageHandlers.rainLink.postMessage({clear:true, frame:location.href, type:'contextmenu', nonce:'\(webView.testingLinkArm!.nonce)', sequence:\(webView.testingLinkArm!.sequence), x:18, y:18})",
            in: nil,
            webView: webView
        )
        let cleared = await waitUntil { webView.clearedLinkCount > clearedBefore && !webView.locatedLink(matching: parentLink) }
        XCTAssertTrue(cleared, "non-link gesture left the link in place")
        let clearedMenu = webKitLinkMenu()
        webView.willOpenMenu(clearedMenu, with: clearEvent)
        assertWebKitLinkItemsPreserved(clearedMenu)

        let child = try await childFrame(page)
        let childEvent = try pageEvent(iframePoint, type: .rightMouseDown, flags: [], webView: webView, window: window)
        webView.beginContextMenuGesture(childEvent)
        let childArm = try XCTUnwrap(webView.testingLinkArm)
        try await postLink(
            "window.webkit.messageHandlers.rainLink.postMessage({href:'\(linked.absoluteString)', text:'Go', frame:location.href, type:'contextmenu', nonce:'\(webView.testingLinkArm!.nonce)', sequence:\(webView.testingLinkArm!.sequence), pageX:\(iframePoint.x), pageY:\(iframePoint.y), x:1, y:1})",
            in: child,
            webView: webView
        )
        let childReady = await waitUntil { webView.locatedLink(matching: linked) }
        XCTAssertTrue(childReady, "iframe link was not accepted for this menu")
        let childMenu = webKitLinkMenu()
        webView.willOpenMenu(childMenu, with: childEvent)
        let childPreview = try XCTUnwrap(childMenu.items.first { $0.identifier?.rawValue == "rain.link.openInPreview" })
        let payload = childPreview.representedObject as? NSObject
        XCTAssertNotNil(payload)
        opened.removeAll()
        XCTAssertTrue(NSApp.sendAction(childPreview.action!, to: childPreview.target, from: childPreview))
        XCTAssertEqual(opened, [linked])
        let acceptedCount = webView.acceptedLinkCount
        let refusedCount = webView.refusedLinkCount
        try await postLink(
            "window.webkit.messageHandlers.rainLink.postMessage({href:'javascript:alert(1)', text:'x', frame:location.href, x:1, y:1, timeStamp:1})",
            in: child,
            webView: webView
        )
        try await postLink(
            "window.webkit.messageHandlers.rainLink.postMessage({href:'\(linked.absoluteString)', text:'x', frame:'http://wrong.example/no', x:1, y:1, timeStamp:1})",
            in: child,
            webView: webView
        )
        let refused = await waitUntil { webView.refusedLinkCount >= refusedCount + 2 }
        XCTAssertTrue(refused, "refused=\(webView.refusedLinkCount)")
        XCTAssertEqual(webView.acceptedLinkCount, acceptedCount)

        // An iframe A record posted before a new main-frame arm cannot authorize A,
        // even if IPC replays it after the arm and it claims the new pointer's point.
        let preArmEvent = try pageEvent(plainPoint, type: .rightMouseDown, flags: [], webView: webView, window: window)
        let delayedRecord = """
        window.webkit.messageHandlers.rainLink.postMessage({
          href:'\(linked.absoluteString)', frame:location.href, token:'iframe-a-pre-arm',
          type:'contextmenu', nonce:'\(childArm.nonce)', sequence:\(childArm.sequence),
          x:1, y:1, pageX:\(plainPoint.x), pageY:\(plainPoint.y)
        })
        """
        try await postLink(delayedRecord, in: child, webView: webView)
        webView.beginContextMenuGesture(preArmEvent)
        try await postLink(delayedRecord, in: child, webView: webView)
        let preArmMenu = webKitLinkMenu()
        webView.willOpenMenu(preArmMenu, with: preArmEvent)
        assertWebKitLinkItemsPreserved(preArmMenu)

        let shared = LinkFrameKey(isMainFrame: false, origin: "http://127.0.0.1", requestURL: "http://127.0.0.1/frame")
        let ambiguousEvent = try pageEvent(CGPoint(x: 40, y: 40), type: .rightMouseDown, flags: [], webView: webView, window: window)
        let ambiguousPoint = try XCTUnwrap(webView.pagePoint(for: ambiguousEvent))
        webView.beginContextMenuGesture(ambiguousEvent)
        webView.testingStoreLink(
            url: linked, text: "A", frame: shared, frameToken: "iframe-a",
            pagePoint: ambiguousPoint, type: "contextmenu"
        )
        webView.testingStoreLink(
            url: loopback(page.server, "/other"), text: "B", frame: shared, frameToken: "iframe-b",
            pagePoint: ambiguousPoint, type: "contextmenu"
        )
        let ambiguousMenu = webKitLinkMenu()
        webView.willOpenMenu(ambiguousMenu, with: ambiguousEvent)
        assertWebKitLinkItemsPreserved(ambiguousMenu)

        let staleMenuEvent = try pageEvent(plainPoint, type: .rightMouseDown, flags: [], webView: webView, window: window)
        let stalePoint = try XCTUnwrap(webView.pagePoint(for: staleMenuEvent))
        webView.beginContextMenuGesture(staleMenuEvent)
        let previewsBeforeStale = opened.count
        webView.testingStoreLink(
            url: linked, text: "Stale", frame: shared, frameToken: "stale-iframe",
            pagePoint: stalePoint, type: "click"
        )
        let staleMenu = webKitLinkMenu()
        webView.willOpenMenu(staleMenu, with: staleMenuEvent)
        assertWebKitLinkItemsPreserved(staleMenu)
        XCTAssertEqual(opened.count, previewsBeforeStale)
        XCTAssertFalse(webView.optionSuppressionArmed)

        // The menu epoch is over. The next plain click parks on its own.
        webView.noteUnrelatedInput()
        try await trustedClick(at: iframePoint, webView: webView, window: window)
        let againParked = await waitUntil { webView.locatedLink(matching: linked) }
        XCTAssertTrue(againParked, "second iframe click did not record a link")
        try await settleParkedPost(on: webView)
        let drops = webView.droppedLinkCount
        _ = try await eval("document.getElementById('a').remove()", webView: webView)
        let dropped = await waitUntil {
            webView.droppedLinkCount > drops && !webView.locatedLink(matching: linked)
        }
        XCTAssertTrue(dropped, "removing the iframe left its link (dropped=\(webView.droppedLinkCount))")
    }

    /// Option-click preview, drag, Shift, subframe cancel, and a stale iframe link.
    /// Suppression matches the epoch's URL. Two records for one epoch do not preview.
    func testOptionClickUsesTheGestureEpoch() async throws {
        let context = temporaryContext()
        let configuration = BrowserRuntime.makeWebViewConfiguration()
        configuration.websiteDataStore = context.websiteDataStore
        XCTAssertEqual(configuration.websiteDataStore.identifier, context.profileID)
        let webView = RainWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        let opener = PreviewOpener()
        webView.linkDelegate = opener
        let window = host(webView)
        let monitor = LinkClickMonitor(window: window)
        let origin = webView.convert(NSPoint(x: 20, y: 20), to: nil)
        let previewURL = URL(string: "http://127.0.0.1/preview")!
        let otherURL = URL(string: "http://127.0.0.1/other")!
        let embedded = LinkFrameKey(isMainFrame: false, origin: "http://127.0.0.1", requestURL: "http://127.0.0.1/embedded")
        let twin = LinkFrameKey(isMainFrame: false, origin: "http://127.0.0.1", requestURL: "http://127.0.0.1/embedded")

        var replayArm = (nonce: "", sequence: UInt64(0))
        var replayPoint = CGPoint.zero
        func click(
            to viewPoint: NSPoint,
            flags: NSEvent.ModifierFlags,
            frame: LinkFrameKey = LinkFrameKey(isMainFrame: true, origin: "", requestURL: nil),
            token: String? = nil,
            url: URL = previewURL
        ) throws {
            let end = webView.convert(viewPoint, to: nil)
            let down = try mouse(.leftMouseDown, at: origin, flags: flags, window: window)
            let optionOnly = flags.intersection(.deviceIndependentFlagsMask) == .option
            monitor.handle(down)
            if optionOnly, let point = webView.pagePoint(for: down) {
                replayArm = try XCTUnwrap(webView.testingLinkArm)
                replayPoint = point
                webView.testingStoreLink(
                    url: url, text: "Preview", frame: frame, frameToken: token,
                    pagePoint: point, type: "mousedown", altKey: true
                )
            }
            monitor.handle(try mouse(.leftMouseUp, at: end, flags: flags, window: window))
        }

        try click(to: NSPoint(x: 20, y: 20), flags: [.option, .shift])
        XCTAssertEqual(opener.urls, [])
        XCTAssertFalse(webView.optionSuppressionArmed)

        try click(to: NSPoint(x: 20, y: 20), flags: .option)
        XCTAssertEqual(opener.urls.map(\.path), ["/preview"])
        XCTAssertTrue(webView.optionSuppressionArmed)
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(otherURL, download: true)))
        XCTAssertTrue(webView.optionSuppressionArmed)
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(previewURL, download: false, type: .other)))
        XCTAssertTrue(webView.optionSuppressionArmed)
        XCTAssertTrue(webView.consumePreviewSuppression(stamp: stamp(previewURL, download: true, frame: embedded)))
        XCTAssertFalse(webView.optionSuppressionArmed)
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(previewURL, download: true)))
        // A record replay after consumption cannot re-arm the second navigation.
        webView.testingStoreLink(url: previewURL, text: "Replay", pagePoint: replayPoint,
                                 arm: replayArm, type: "mousedown", altKey: true)
        webView.noteOptionMouseUp(distance: 0)
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(previewURL, download: true)))
        XCTAssertEqual(opener.urls.count, 1)

        try click(to: NSPoint(x: 24, y: 20), flags: .option)
        XCTAssertEqual(opener.urls.count, 1)
        XCTAssertFalse(webView.optionSuppressionArmed)
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(previewURL, download: true)))

        try click(to: NSPoint(x: 30, y: 20), flags: .option)
        XCTAssertEqual(opener.urls.count, 1)
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(previewURL, flags: .option, download: true)))

        try click(to: NSPoint(x: 20, y: 20), flags: .option)
        XCTAssertEqual(opener.urls.count, 2)
        XCTAssertTrue(webView.optionSuppressionArmed)
        monitor.handle(escapeEvent(window))
        XCTAssertFalse(webView.optionSuppressionArmed)
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(previewURL, download: true)))

        let farDown = try mouse(.leftMouseDown, at: origin, flags: .option, window: window)
        monitor.handle(farDown)
        webView.testingStoreLink(
            url: previewURL, text: "Far", frame: embedded, pagePoint: CGPoint(x: 10_000, y: 10_000),
            type: "mousedown", altKey: true
        )
        monitor.handle(try mouse(.leftMouseUp, at: origin, flags: .option, window: window))
        XCTAssertEqual(opener.urls.count, 2)
        XCTAssertFalse(webView.optionSuppressionArmed)

        let subframeURL = URL(string: "http://127.0.0.1/frame-next")!
        try click(to: NSPoint(x: 20, y: 20), flags: .option, frame: embedded, token: "iframe-a", url: subframeURL)
        XCTAssertEqual(opener.urls.last?.path, "/frame-next")
        XCTAssertFalse(webView.consumePreviewSuppression(stamp: stamp(otherURL, download: true, frame: twin)))
        XCTAssertTrue(webView.optionSuppressionArmed)
        XCTAssertTrue(webView.consumePreviewSuppression(stamp: stamp(subframeURL, download: true, frame: twin)))
        XCTAssertEqual(webView.optionCancelCount, 2)

        let ambiguousDown = try mouse(.leftMouseDown, at: origin, flags: .option, window: window)
        monitor.handle(ambiguousDown)
        let beforeSecondToken = opener.urls.count
        if let point = webView.pagePoint(for: ambiguousDown) {
            webView.testingStoreLink(
                url: previewURL, text: "A", frame: embedded, frameToken: "iframe-a",
                pagePoint: point, type: "mousedown", altKey: true
            )
            XCTAssertEqual(opener.urls.count, beforeSecondToken)
            webView.testingStoreLink(
                url: otherURL, text: "B", frame: twin, frameToken: "iframe-b",
                pagePoint: point, type: "mousedown", altKey: true
            )
        }
        XCTAssertEqual(opener.urls.count, beforeSecondToken)
        monitor.handle(try mouse(.leftMouseUp, at: origin, flags: .option, window: window))
        XCTAssertTrue(webView.linkGestureAmbiguous)
        XCTAssertEqual(opener.urls.count, beforeSecondToken)
        XCTAssertFalse(webView.optionSuppressionArmed)

        // iframe A posts an Option-mousedown before the main-frame gesture arms.
        // Deliver its old identity again after the arm to cover delayed IPC too.
        webView.noteUnrelatedInput()
        let beforeArm = (nonce: UUID().uuidString, sequence: UInt64(0))
        let preArmPoint = try XCTUnwrap(webView.pagePoint(for:
            mouse(.leftMouseDown, at: origin, flags: .option, window: window)))
        webView.testingStoreLink(url: previewURL, text: "Before arm", frame: embedded,
                                 frameToken: "iframe-a", pagePoint: preArmPoint,
                                 arm: beforeArm, type: "mousedown", altKey: true)
        let staleDown = try mouse(.leftMouseDown, at: origin, flags: .option, window: window)
        monitor.handle(staleDown)
        webView.testingStoreLink(url: previewURL, text: "Delayed pre-arm", frame: embedded,
                                 frameToken: "iframe-a", pagePoint: preArmPoint,
                                 arm: beforeArm, type: "mousedown", altKey: true)
        if let point = webView.pagePoint(for: staleDown) {
            webView.testingStoreLink(
                url: previewURL, text: "Stale", frame: embedded, frameToken: "stale-iframe",
                pagePoint: point, type: "click"
            )
        }
        monitor.handle(try mouse(.leftMouseUp, at: origin, flags: .option, window: window))
        XCTAssertEqual(opener.urls.count, beforeSecondToken)
        XCTAssertFalse(webView.optionSuppressionArmed)

        let shiftDown = try mouse(.leftMouseDown, at: origin, flags: .option, window: window)
        monitor.handle(shiftDown)
        if let point = webView.pagePoint(for: shiftDown) {
            webView.testingStoreLink(
                url: previewURL, text: "Shift", pagePoint: point,
                type: "mousedown", altKey: true, shiftKey: true
            )
        }
        monitor.handle(try mouse(.leftMouseUp, at: origin, flags: .option, window: window))
        XCTAssertEqual(opener.urls.count, beforeSecondToken)
        XCTAssertFalse(webView.optionSuppressionArmed)
        XCTAssertFalse(webView.locatedLink(matching: previewURL))
        XCTAssertFalse(webView.optionSuppressionArmed)

        let savedTesting = DownloadCoordinator.shared.testing
        DownloadCoordinator.shared.testing = true
        defer { DownloadCoordinator.shared.testing = savedTesting }
        let page = try await openTwinFrames(linkPath: "/frame-next", preventClick: false)
        defer { page.session.close() }
        var opened: [URL] = []
        page.session.onOpenLinkPreview = { opened.append($0) }
        page.monitor.start()
        defer { page.monitor.stop() }
        let live = page.webView
        let iframePoint = try await cssPoint(
            """
            (function(){
              var box = document.getElementById("a").getBoundingClientRect();
              var link = document.getElementById("a").contentDocument.getElementById("go").getBoundingClientRect();
              return {x: box.left + link.left + link.width / 2, y: box.top + link.top + link.height / 2};
            })()
            """,
            webView: live
        )
        let hit = await hitDescription(at: iframePoint, webView: live)
        XCTAssertEqual(documentGets(page.server, "/frame-next"), 0)
        try await optionClick(at: iframePoint, webView: live, window: page.window, monitor: page.monitor, send: true)
        let previewed = await waitUntil { opened.contains { $0.path == "/frame-next" } }
        XCTAssertTrue(
            previewed,
            "clicked iframe did not preview (accepted=\(live.acceptedLinkCount) opened=\(opened) hit=\(hit))"
        )
        let cancelled = await waitUntil { live.optionCancelCount > 0 }
        XCTAssertTrue(cancelled, "subframe navigation was not cancelled")
        try await Task.sleep(nanoseconds: 300_000_000)
        let pathA = try await eval("document.getElementById('a').contentWindow.location.pathname", webView: live) as? String
        let pathB = try await eval("document.getElementById('b').contentWindow.location.pathname", webView: live) as? String
        XCTAssertEqual(pathA, "/frame")
        XCTAssertEqual(pathB, "/frame")
        XCTAssertEqual(documentGets(page.server, "/frame-next"), 0)

        _ = try await eval(
            """
            document.getElementById('a').contentDocument.getElementById('go').addEventListener('click', function (e) {
              e.preventDefault();
            }, true);
            """,
            webView: live
        )
        live.noteUnrelatedInput()
        try await trustedClick(at: iframePoint, webView: live, window: page.window)
        let stale = await waitUntil { live.locatedLink(matching: page.linked) }
        XCTAssertTrue(stale, "prevented iframe click left no record")
        try await settleParkedPost(on: live)
        let plainPoint = try await cssPoint(
            """
            (function(){
              var rect = document.getElementById("plain").getBoundingClientRect();
              return {x: rect.left + 12, y: rect.top + 8};
            })()
            """,
            webView: live
        )
        let before = opened.count
        try await optionClick(at: plainPoint, webView: live, window: page.window, monitor: page.monitor, send: true)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(opened.count, before, "option-click on plain text previewed \(opened)")
        XCTAssertFalse(live.locatedLink(matching: page.linked))

        // A page may route a click through location.assign after mousedown capture.
        // This real navigation reaches allow policy and receives 204 without a commit.
        page.server.serveNoContent(path: "/no-content")
        _ = try await eval(
            """
            window.rainSurvivingDocument = Math.random().toString();
            window.addEventListener('pageshow', function(e) { window.rainRestored = e.persisted; });
            document.getElementById('parent').addEventListener('click', function(e) {
              e.preventDefault();
              location.assign('/no-content');
            }, {once:true});
            """,
            webView: live
        )
        let documentIdentity = try await eval("window.rainSurvivingDocument", webView: live) as? String
        let parentPoint = try await cssPoint(
            """
            (function(){var r=document.getElementById('parent').getBoundingClientRect();
              return {x:r.left+r.width/2,y:r.top+r.height/2};})()
            """, webView: live
        )
        try await optionClick(at: parentPoint, webView: live, window: page.window, monitor: page.monitor, send: true)
        let gotNoContent = await waitUntil { documentGets(page.server, "/no-content") == 1 && !live.isLoading }
        XCTAssertTrue(gotNoContent, "Option-click did not finish the 204 navigation")
        let survivingIdentity = try await eval("window.rainSurvivingDocument", webView: live) as? String
        XCTAssertNotNil(documentIdentity)
        XCTAssertEqual(survivingIdentity, documentIdentity)
        _ = try await eval("document.getElementById('parent').href = '/parent-link'", webView: live)
        let beforeSurvivingPreview = opened.count
        try await optionClick(at: parentPoint, webView: live, window: page.window, monitor: page.monitor, send: true)
        let survivingPreview = await waitUntil { opened.count == beforeSurvivingPreview + 1 }
        XCTAssertTrue(survivingPreview, "204 retired the live document's registration")
        XCTAssertEqual(opened.last?.path, "/parent-link")

        page.session.enqueueLoad(loopback(page.server, "/parent-link"))
        let away = await waitUntil { page.session.committedURL?.path == "/parent-link" && !live.isLoading }
        XCTAssertTrue(away)
        XCTAssertNotNil(live.goBack())
        let returned = await waitUntil { page.session.committedURL?.path == "/" && !live.isLoading }
        XCTAssertTrue(returned)
        let restored = try await eval("window.rainRestored === true", webView: live) as? Bool
        XCTAssertEqual(restored, true, "return must exercise BFCache, rather than reload")
        let restoredIdentity = try await eval("window.rainSurvivingDocument", webView: live) as? String
        XCTAssertEqual(restoredIdentity, documentIdentity)
        let beforeRestoredPreview = opened.count
        try await optionClick(at: parentPoint, webView: live, window: page.window, monitor: page.monitor, send: true)
        let restoredPreview = await waitUntil { opened.count == beforeRestoredPreview + 1 }
        XCTAssertTrue(restoredPreview, "BFCache return did not re-register for a fresh native arm")
        XCTAssertEqual(opened.last?.path, "/parent-link")
    }

    /// Private store and history, Expand reuses the web view, a failed preview still
    /// records the next visit, recovery UI, and Escape releases the runtime.
    func testPreviewSessionKeepsThePageAndReleasesIt() async throws {
        let library = try await makeLibrary()
        let privateWorkspace = BrowserWorkspace(
            mode: .privateBrowsing,
            library: library,
            sessionFactory: { id, url in
                BrowserSession(
                    id: id,
                    committedURL: url,
                    browsingContext: BrowsingContext(mode: .privateBrowsing),
                    rulesLoader: { _ in [] }
                )
            }
        )
        workspaces.append(privateWorkspace)
        let privateWindow = try privateWorkspace.newWindow()
        let server = try PlaylistFixtureServer()
        servers.append(server)
        server.setRoutes([
            "/page": "<!doctype html><title>Private</title><p>secret</p>",
            "/second": "<!doctype html><title>Two</title><p>second</p>",
            "/ok": "<!doctype html><title>Ok</title><p>ok</p>",
            "/preview": "<!doctype html><title>Preview</title><p>ok</p>",
            "/first": "<!doctype html><title>First</title><p>one</p>",
        ])
        let pageURL = loopback(server, "/page")
        privateWindow.session.onOpenLinkPreview?(pageURL)
        let privatePreview = try XCTUnwrap(privateWindow.linkPreview.session)
        var privateCommits: [URL] = []
        privatePreview.onHistoryCommit = { _, url, _ in privateCommits.append(url) }
        let privateLoaded = await waitUntil { privatePreview.committedURL?.path == "/page" }
        XCTAssertTrue(privateLoaded, "private preview did not commit")
        let privateRows = try await library.history(matching: "", limit: 20)
        XCTAssertTrue(privatePreview.isPrivate)
        XCTAssertFalse(privatePreview.recordsHistory)
        XCTAssertTrue(privatePreview.browsingContext === privateWindow.session.browsingContext)
        XCTAssertFalse(privatePreview.browsingContext.websiteDataStore.isPersistent)
        XCTAssertNil(privatePreview.browsingContext.websiteDataStore.identifier)
        XCTAssertTrue(
            privatePreview.webView?.configuration.websiteDataStore === privateWindow.session.browsingContext.websiteDataStore
        )
        XCTAssertEqual(privateCommits, [])
        XCTAssertTrue(privateRows.isEmpty)
        XCTAssertFalse(privateWindow.spaceTabRows.contains { $0.id == privatePreview.id })

        let (workspace, controller, profileID) = try openWorkWindow(library: library)
        XCTAssertFalse(workspace.controllers.contains { $0.session.browsingContext.profileID == BrowserProfile.personalID })
        let originID = controller.session.id
        controller.session.onOpenLinkPreview?(pageURL)
        let preview = try XCTUnwrap(controller.linkPreview.session)
        let committed = await waitUntil { preview.committedURL?.path == "/page" && !preview.isLoading }
        XCTAssertTrue(committed, "preview did not commit")
        XCTAssertEqual(documentGets(server, "/page"), 2)
        let webView = try XCTUnwrap(preview.webView)
        let identity = ObjectIdentifier(webView)
        let before = try workspace.captureSnapshot()
        XCTAssertFalse(before.spaces.flatMap(\.tabs).contains { $0.id == preview.id })
        let commandReturn = try XCTUnwrap(keyEvent(code: 36, flags: .command, characters: "\r", window: controller.window!))
        XCTAssertTrue(controller.linkPreview.handleKey(commandReturn))
        XCTAssertTrue(controller.session.webView === webView)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(controller.session.webView)), identity)
        XCTAssertEqual(controller.session.id, preview.id)
        XCTAssertTrue(controller.session.recordsHistory)
        let after = try workspace.captureSnapshot()
        let space = try XCTUnwrap(after.spaces.first { $0.tabs.contains { $0.id == preview.id } })
        XCTAssertEqual(space.selectedTabID, preview.id)
        let ids = space.tabs.map(\.id)
        XCTAssertEqual(ids.firstIndex(of: originID).map { $0 + 1 }, ids.firstIndex(of: preview.id))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(documentGets(server, "/page"), 2)
        controller.session.enqueueLoad(loopback(server, "/second"))
        let moved = await waitUntil { controller.session.committedURL?.path == "/second" }
        XCTAssertTrue(moved, "expanded tab did not commit the next navigation")
        let rows = try await library.history(matching: "", limit: 20, profileID: profileID)
        XCTAssertTrue(rows.contains { $0.url.path == "/second" })
        XCTAssertFalse(rows.contains { $0.url.path == "/page" })
        let personalHistory = try await library.history(matching: "", limit: 20)
        XCTAssertTrue(personalHistory.isEmpty)

        // A failed preview used to arm history suppression and drop the visit after Expand.
        let closed = try PlaylistFixtureServer()
        let missingPort = closed.port
        closed.stop()
        controller.session.onOpenLinkPreview?(URL(string: "http://127.0.0.1:\(missingPort)/missing")!)
        let failedPreview = try XCTUnwrap(controller.linkPreview.session)
        let failed = await waitUntil { failedPreview.loadError != nil }
        XCTAssertTrue(failed, "unreachable preview did not fail")
        XCTAssertFalse(failedPreview.recordsHistory)
        XCTAssertNotEqual(failedPreview.browsingContext.profileID, BrowserProfile.personalID)
        XCTAssertTrue(controller.linkPreview.handleKey(commandReturn))
        XCTAssertTrue(controller.session.recordsHistory)
        controller.session.enqueueLoad(loopback(server, "/ok"))
        let recovered = await waitUntil { controller.session.committedURL?.path == "/ok" }
        XCTAssertTrue(recovered, "navigation after a failed preview did not commit")
        let later = try await library.history(matching: "", limit: 20, profileID: profileID)
        XCTAssertTrue(later.contains { $0.url.path == "/ok" })
        XCTAssertFalse(later.contains { $0.url.path == "/missing" })
        let personalAfterFailure = try await library.history(matching: "", limit: 20)
        XCTAssertTrue(personalAfterFailure.isEmpty)

        let origin = makeDirectSession()
        let card = PageCardViewController()
        let cardWindow = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        cardWindow.isReleasedWhenClosed = false
        card.loadViewIfNeeded()
        NSLayoutConstraint.activate([
            card.view.widthAnchor.constraint(equalToConstant: 800),
            card.view.heightAnchor.constraint(equalToConstant: 600),
        ])
        card.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        card.view.autoresizingMask = [.width, .height]
        cardWindow.contentView = card.view
        cardWindow.setContentSize(NSSize(width: 800, height: 600))
        windows.append(cardWindow)
        let presenter = LinkPreviewPresenter(page: card, window: cardWindow)
        presenter.install()
        defer {
            autoreleasepool {
                presenter.session?.externalURL = nil
                presenter.shutdown()
                origin.close()
            }
        }
        presenter.open(loopback(server, "/preview"), from: origin)
        cardWindow.contentView?.layoutSubtreeIfNeeded()
        let scrim = try XCTUnwrap(card.view.subviews.first { $0.accessibilityIdentifier() == "linkPreviewScrim" })
        XCTAssertEqual(scrim.frame, card.contentClipView.convert(card.contentClipView.bounds, to: card.view))
        // Regression: reserve the progress strip outside the web view's opaque content.
        let previewController = try XCTUnwrap(card.children.compactMap { $0 as? LinkPreviewController }.first)
        let chrome = try XCTUnwrap(previewController.view.subviews.first)
        let line = try XCTUnwrap(chrome.subviews.first { $0.identifier?.rawValue == "linkPreviewProgress" })
        let previewWebView = try XCTUnwrap(presenter.session?.webView)
        let webFrame = previewWebView.convert(previewWebView.bounds, to: chrome)
        XCTAssertEqual(line.frame.height, ChromeTokens.progressHeight, accuracy: 0.01)
        XCTAssertGreaterThan(webFrame.height, 0)
        XCTAssertLessThanOrEqual(webFrame.maxY, line.frame.minY + 0.01)
        let recoveryPreview = try XCTUnwrap(presenter.session)
        let recovery = try XCTUnwrap(hostedRecovery(on: card), "preview does not host PageRecovery")
        XCTAssertTrue(recovery.rootView.session === recoveryPreview)
        XCTAssertFalse(recovery.rootView.showsStartPage)
        XCTAssertGreaterThan(recovery.view.frame.width, 0)
        XCTAssertGreaterThan(recovery.view.frame.height, 0)
        let external = try XCTUnwrap(URL(string: "mailto:a@b.test"))
        recoveryPreview.externalURL = external
        XCTAssertEqual(recovery.rootView.session.externalURL, external)
        recoveryPreview.externalURL = nil
        recoveryPreview.showingPage = true
        recoveryPreview.loadError = "The page couldn't open."
        XCTAssertEqual(recovery.rootView.session.loadError, "The page couldn't open.")
        XCTAssertFalse(recovery.rootView.session.pageCrashed)
        recoveryPreview.loadError = nil
        recoveryPreview.protectionError = "Protection rules could not load."
        XCTAssertEqual(recovery.rootView.session.protectionError, "Protection rules could not load.")
        recovery.rootView.session.retryProtection()
        XCTAssertNil(recovery.rootView.session.protectionError)

        weak let firstRuntime = presenter.session?.runtime
        XCTAssertNotNil(firstRuntime)
        presenter.open(loopback(server, "/first"), from: origin)
        await nextMainTurn()
        XCTAssertNil(firstRuntime)
        weak let secondRuntime = presenter.session?.runtime
        XCTAssertNotNil(secondRuntime)
        XCTAssertTrue(presenter.handleKey(escapeEvent(cardWindow)))
        XCTAssertNil(presenter.session)
        await nextMainTurn()
        XCTAssertNil(secondRuntime)
        XCTAssertFalse(presenter.handleKey(escapeEvent(cardWindow)))
        XCTAssertFalse(presenter.handleKey(commandReturn))
    }

    /// The window is restored straight onto the temporary profile. Personal is not opened.
    private func openWorkWindow(
        library: BrowserLibraryController
    ) throws -> (BrowserWorkspace, BrowserWindowController, UUID) {
        let workID = UUID()
        storeIDs.append(workID)
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in
                BrowserSession(
                    id: id,
                    committedURL: url,
                    browsingContext: BrowsingContext(mode: .normal, profileID: workID),
                    rulesLoader: { _ in [] }
                )
            },
            spaceLibrary: LibrarySpaceCatalog(
                profiles: [
                    BrowserProfile(id: BrowserProfile.personalID, name: "Personal"),
                    BrowserProfile(id: workID, name: "Preview"),
                ],
                groups: [],
                appearances: []
            )
        )
        workspaces.append(workspace)
        try registerHistoryProfile(workID, in: library)
        let space = Session2SpaceRef.default(profileID: workID)
        let tabID = UUID()
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: space)],
            spaces: [
                try Session2SpaceState(
                    space: space,
                    tabs: [try Session2Tab(id: tabID, url: nil)],
                    pinnedTabs: [],
                    selectedTabID: tabID,
                    splits: []
                ),
            ],
            essentials: []
        )
        try workspace.restore(snapshot: snapshot)
        let controller = try XCTUnwrap(workspace.controllers.first)
        XCTAssertEqual(controller.session.id, tabID)
        XCTAssertTrue(controller.showsCatalogTab)
        XCTAssertEqual(controller.session.browsingContext.profileID, workID)
        XCTAssertNotEqual(controller.session.browsingContext.profileID, BrowserProfile.personalID)
        XCTAssertEqual(controller.session.browsingContext.websiteDataStore.identifier, workID)
        return (workspace, controller, workID)
    }

    private struct TwinFrames {
        var session: BrowserSession
        var webView: RainWebView
        var window: NSWindow
        var monitor: LinkClickMonitor
        var server: PlaylistFixtureServer
        var linked: URL
        var probe: FrameProbe
    }

    private func openTwinFrames(linkPath: String, preventClick: Bool) async throws -> TwinFrames {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        let linked = loopback(server, linkPath)
        let frameURL = "http://127.0.0.1:\(server.port)/frame"
        let block = preventClick
            ? "document.getElementById('go').addEventListener('click',function(e){e.preventDefault();},true);"
            : ""
        server.setRoutes([
            "/": """
            <!doctype html><html><body style="margin:0">
            <a id="parent" href="http://127.0.0.1:\(server.port)/parent-link" style="position:absolute;left:8px;top:8px">Parent</a>
            <iframe id="a" src="\(frameURL)" style="position:absolute;left:20px;top:36px;width:160px;height:70px;border:0"></iframe>
            <iframe id="b" src="\(frameURL)" style="position:absolute;left:200px;top:36px;width:160px;height:70px;border:0"></iframe>
            <p id="plain" style="position:absolute;left:0;top:250px;width:380px;height:40px;margin:0">plain text</p>
            </body></html>
            """,
            "/frame": """
            <!doctype html><html><body style="margin:0">
            <a id="go" href="\(linked.absoluteString)" style="display:block;width:160px;height:70px">Go</a>
            <script>\(block)</script>
            </body></html>
            """,
            linkPath: "<!doctype html><title>Next</title><p>next</p>",
            "/parent-link": "<!doctype html><title>Parent</title><p>parent</p>",
        ])
        let session = makeDirectSession()
        session.activate()
        let webView = try XCTUnwrap(session.webView as? RainWebView)
        let probe = installFrameProbe(on: webView)
        let window = host(webView)
        WindowOrdering.makeKeyAndOrderFront(window)
        window.layoutIfNeeded()
        session.enqueueLoad(loopback(server, "/"))
        let loaded = await waitUntil { session.committedURL?.path == "/" }
        XCTAssertTrue(loaded, "parent frame did not commit")
        var framed = false
        for _ in 0..<400 {
            let value = try? await eval(
                """
                (function(){
                  var a = document.getElementById("a");
                  var b = document.getElementById("b");
                  var al = a && a.contentDocument && a.contentDocument.getElementById("go");
                  var bl = b && b.contentDocument && b.contentDocument.getElementById("go");
                  return !!(al && al.href && bl && bl.href);
                })()
                """,
                webView: webView
            )
            if (value as? Bool) == true || (value as? NSNumber)?.boolValue == true {
                framed = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(framed, "iframes did not load")
        return TwinFrames(
            session: session,
            webView: webView,
            window: window,
            monitor: LinkClickMonitor(window: window),
            server: server,
            linked: linked,
            probe: probe
        )
    }

    private func childFrame(_ page: TwinFrames) async throws -> WKFrameInfo {
        let info = await probedFrame(page.probe, path: "/frame")
        return try XCTUnwrap(info, "iframe did not post its frame")
    }

    private func cssPoint(_ source: String, webView: WKWebView) async throws -> CGPoint {
        let value = try await eval(source, webView: webView)
        return CGPoint(x: try XCTUnwrap(number(value, "x")), y: try XCTUnwrap(number(value, "y")))
    }

    private func trustedClick(at point: CGPoint, webView: WKWebView, window: NSWindow) async throws {
        let down = try pageEvent(point, type: .leftMouseDown, flags: [], webView: webView, window: window)
        let up = try pageEvent(point, type: .leftMouseUp, flags: [], webView: webView, window: window)
        webView.mouseDown(with: down)
        await nextMainTurn()
        webView.mouseUp(with: up)
    }

    /// The click posts mousedown and click. Wait until the second post has landed,
    /// and stay inside the half-second window the next gesture has to beat.
    private func settleParkedPost(on webView: RainWebView) async throws {
        var previous = webView.acceptedLinkCount
        var stablePasses = 0
        for _ in 0..<6 {
            await nextMainTurn()
            try await Task.sleep(nanoseconds: 40_000_000)
            let count = webView.acceptedLinkCount
            if count == previous {
                stablePasses += 1
                if stablePasses >= 2 { return }
            } else {
                previous = count
                stablePasses = 0
            }
        }
    }

    /// History writes are rejected until this profile row exists. The space catalog is separate.
    private func registerHistoryProfile(_ id: UUID, in library: BrowserLibraryController) throws {
        let queue = try XCTUnwrap(library.databaseQueue)
        try queue.write { db in
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO browserProfile (id, name, symbol, color)
                VALUES (?, 'Preview', 'person.fill', 'blue')
                """,
                arguments: [id.uuidString]
            )
        }
    }

    private func temporaryContext() -> BrowsingContext {
        let id = UUID()
        storeIDs.append(id)
        return BrowsingContext(mode: .normal, profileID: id)
    }

    private func makeDirectSession(id: UUID = UUID(), url: URL? = nil) -> BrowserSession {
        let session = BrowserSession(
            id: id,
            committedURL: url,
            browsingContext: temporaryContext(),
            rulesLoader: { _ in [] }
        )
        XCTAssertNotEqual(session.browsingContext.profileID, BrowserProfile.personalID)
        XCTAssertEqual(session.browsingContext.websiteDataStore.identifier, session.browsingContext.profileID)
        return session
    }

    /// The network process keeps a named store in use until its web views have deallocated.
    /// Sessions are already closed and the window pool has drained. Wait up to 10 seconds.
    private func removeStoreWhenReleased(_ id: UUID) async throws {
        precondition(id != BrowserProfile.personalID)
        var lastError: Error?
        let deadline = Date().addingTimeInterval(10)
        while true {
            do {
                try await ProfileDataStores.removeWebsiteDataStore(for: id)
                return
            } catch let error as ProfileDataStoreError {
                throw error
            } catch {
                lastError = error
                guard Date() < deadline else { break }
                await nextMainTurn()
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        if let lastError { throw lastError }
    }

    private func makeLibrary() async throws -> BrowserLibraryController {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-link-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        XCTAssertTrue(library.isAvailable)
        return library
    }

    private func loopback(_ server: PlaylistFixtureServer, _ path: String) -> URL {
        let suffix = path.hasPrefix("/") ? path : "/" + path
        return URL(string: "http://127.0.0.1:\(server.port)\(suffix)")!
    }

    private func documentGets(_ server: PlaylistFixtureServer, _ path: String) -> Int {
        server.recordedHits().filter { $0.method == "GET" && $0.path == path }.count
    }

    private func host(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        WindowOrdering.orderFrontRegardless(window)
        windows.append(window)
        return window
    }

    private func captureContextMenu(
        at point: CGPoint,
        webView: RainWebView,
        window: NSWindow,
        armGesture: (NSEvent) -> Void
    ) async throws -> (NSMenu, NSEvent) {
        var captured: NSMenu?
        var trackingEnded: XCTNSNotificationExpectation?
        webView.contextMenuObserver = { menu in
            captured = menu
            // Observe before cancellation: seeing a menu does not mean tracking has ended.
            trackingEnded = XCTNSNotificationExpectation(name: NSMenu.didEndTrackingNotification, object: menu)
            DispatchQueue.main.async { menu.cancelTrackingWithoutAnimation() }
        }
        defer { webView.contextMenuObserver = nil }
        let event = try pageEvent(point, type: .rightMouseDown, flags: [], webView: webView, window: window)
        armGesture(event)
        // WKWebView is a container; deliver the pointer to WebKit's content view.
        let point = webView.convert(event.locationInWindow, from: nil)
        let target = try XCTUnwrap(webView.hitTest(webView.convert(point, to: webView.superview)))
        target.rightMouseDown(with: event)
        let shown = await waitUntil(timeout: 5) { captured != nil }
        XCTAssertTrue(shown, webView.contextRecordDiagnostics)
        let ended = try XCTUnwrap(trackingEnded, webView.contextRecordDiagnostics)
        await fulfillment(of: [ended], timeout: 5)
        // Let WebKit unwind tracking before delivering the next native right-click.
        await nextMainTurn()
        return (try XCTUnwrap(captured, webView.contextRecordDiagnostics), event)
    }

    private func webKitLinkMenu() -> NSMenu {
        let menu = NSMenu()
        for (identifier, title) in [
            ("WKMenuItemIdentifierOpenLink", "Open Link"),
            ("WKMenuItemIdentifierOpenLinkInNewWindow", "Open Link in New Window"),
            ("WKMenuItemIdentifierDownloadLinkedFile", "Download Linked File"),
            ("WKMenuItemIdentifierCopyLink", "Copy Link"),
            ("WKMenuItemIdentifierCopyLinkWithHighlight", "Copy Link with Highlight"),
            ("WKMenuItemIdentifierCopyImage", "Copy Image"),
            ("WKMenuItemIdentifierCopy", "Copy"),
        ] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            menu.addItem(item)
        }
        return menu
    }

    private func assertWebKitLinkItemsPreserved(_ menu: NSMenu, file: StaticString = #filePath, line: UInt = #line) {
        let identifiers = menu.items.compactMap { $0.identifier?.rawValue }
        for identifier in [
            "WKMenuItemIdentifierOpenLink",
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "WKMenuItemIdentifierDownloadLinkedFile",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierCopyLinkWithHighlight",
        ] {
            XCTAssertTrue(identifiers.contains(identifier), identifier, file: file, line: line)
        }
        XCTAssertFalse(identifiers.contains { $0.hasPrefix("rain.link.") }, identifiers.joined(separator: ","), file: file, line: line)
        XCTAssertTrue(identifiers.contains("WKMenuItemIdentifierCopyImage"), file: file, line: line)
        XCTAssertTrue(identifiers.contains("WKMenuItemIdentifierCopy"), file: file, line: line)
    }

    private func stamp(
        _ url: URL,
        flags: NSEvent.ModifierFlags = [],
        download: Bool = false,
        type: WKNavigationType = .linkActivated,
        frame: LinkFrameKey? = nil,
        main: Bool = true
    ) -> LinkNavigationStamp {
        LinkNavigationStamp(
            url: url,
            performsDownload: download,
            modifierFlags: flags,
            navigationType: type,
            frame: frame,
            isMainFrame: frame?.isMainFrame ?? main
        )
    }

    private func mouse(
        _ type: NSEvent.EventType,
        at location: NSPoint,
        flags: NSEvent.ModifierFlags,
        window: NSWindow
    ) throws -> NSEvent {
        XCTAssertNotEqual(window.windowNumber, 0)
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
    }

    private func pageEvent(
        _ point: CGPoint,
        type: NSEvent.EventType,
        flags: NSEvent.ModifierFlags,
        webView: NSView,
        window: NSWindow
    ) throws -> NSEvent {
        let scale = ((webView as? WKWebView)?.magnification ?? 1) * ((webView as? WKWebView)?.pageZoom ?? 1)
        let applied = scale > 0 ? scale : 1
        // CSS client points share the flipped web view's top-left origin.
        let viewY = webView.isFlipped ? point.y * applied : webView.bounds.height - point.y * applied
        let viewPoint = NSPoint(x: point.x * applied, y: viewY)
        return try mouse(type, at: webView.convert(viewPoint, to: nil), flags: flags, window: window)
    }

    private func optionClick(
        at point: CGPoint,
        webView: WKWebView,
        window: NSWindow,
        monitor: LinkClickMonitor,
        send: Bool
    ) async throws {
        let down = try pageEvent(point, type: .leftMouseDown, flags: .option, webView: webView, window: window)
        let up = try pageEvent(point, type: .leftMouseUp, flags: .option, webView: webView, window: window)
        if send {
            // `sendEvent` never reaches the web process unless the app is already key.
            // `mouseDown`/`mouseUp` do, and the isolated-world listener sees a trusted event.
            // A local monitor does not see that call, so the gesture is armed here too.
            monitor.handle(down)
            webView.mouseDown(with: down)
            let rain = webView as? RainWebView
            let accepted = rain?.acceptedLinkCount ?? 0
            let cleared = rain?.clearedLinkCount ?? 0
            for _ in 0..<15 {
                if let rain, rain.acceptedLinkCount != accepted || rain.clearedLinkCount != cleared { break }
                await nextMainTurn()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            webView.mouseUp(with: up)
            monitor.handle(up)
        } else {
            monitor.handle(down)
            monitor.handle(up)
        }
    }

    private func keyEvent(
        code: UInt16,
        flags: NSEvent.ModifierFlags,
        characters: String,
        window: NSWindow
    ) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: code
        )
    }

    private func escapeEvent(_ window: NSWindow) -> NSEvent {
        keyEvent(code: 53, flags: [], characters: "\u{1b}", window: window)!
    }

    /// Completion-handler form. The async content-world call throws
    /// `InvalidTransition` on this SDK, and `postMessage` itself returns a value
    /// WebKit will not bridge, so the script returns 0.
    private func postLink(_ script: String, in frame: WKFrameInfo?, webView: WKWebView) async throws {
        let source = "(function(){ \(script); return 0; })()"
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.main.async {
                webView.evaluateJavaScript(source, in: frame, in: RainWebView.linkWorld) { result in
                    DispatchQueue.main.async {
                        continuation.resume(with: result.map { _ in () })
                    }
                }
            }
        }
    }

    private func eval(
        _ source: String,
        in frame: WKFrameInfo? = nil,
        webView: WKWebView,
        world: WKContentWorld = .page
    ) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            DispatchQueue.main.async {
                var finished = false
                let timeout = DispatchWorkItem {
                    guard !finished else { return }
                    finished = true
                    continuation.resume(throwing: NSError(domain: "LinkPreviewTests", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "JavaScript callback exceeded 5 seconds"]))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
                webView.evaluateJavaScript(source, in: frame, in: world) { result in
                    DispatchQueue.main.async {
                        guard !finished else { return }
                        finished = true
                        timeout.cancel()
                        switch result {
                        case .success(let value):
                            continuation.resume(returning: value)
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        }
    }

    private func hitDescription(at point: CGPoint, webView: WKWebView) async -> String {
        let source = """
        (function(){
          var hit = document.elementFromPoint(\(point.x), \(point.y));
          if (!hit) return "none " + window.innerWidth + "x" + window.innerHeight;
          var id = hit.id ? ("#" + hit.id) : hit.tagName;
          return id + " " + window.innerWidth + "x" + window.innerHeight;
        })()
        """
        let value = try? await eval(source, webView: webView)
        return (value as? String) ?? String(describing: value)
    }

    private func number(_ value: Any?, _ key: String) -> Double? {
        if let dictionary = value as? [String: Any] {
            return (dictionary[key] as? NSNumber)?.doubleValue
        }
        if let dictionary = value as? NSDictionary {
            return (dictionary[key] as? NSNumber)?.doubleValue
        }
        return nil
    }

    /// Document-start post from every frame. The message's `frameInfo` is the public frame handle.
    private func installFrameProbe(on webView: WKWebView) -> FrameProbe {
        let probe = FrameProbe()
        let controller = webView.configuration.userContentController
        controller.add(probe, contentWorld: RainWebView.linkWorld, name: "rainFrameProbe")
        controller.addUserScript(
            WKUserScript(
                source: "try { window.webkit.messageHandlers.rainFrameProbe.postMessage(location.pathname); } catch (e) {}",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: RainWebView.linkWorld
            )
        )
        return probe
    }

    private func probedFrame(_ probe: FrameProbe, path: String) async -> WKFrameInfo? {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if let info = probe.frame(path: path) { return info }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    /// The preview card's child hosting controller. The same `PageRecovery` a tab draws.
    private func hostedRecovery(on page: NSViewController) -> NSHostingController<PageRecovery>? {
        for child in page.children {
            for grandchild in child.children {
                if let hosted = grandchild as? NSHostingController<PageRecovery> {
                    return hosted
                }
            }
        }
        return nil
    }

    /// One turn of the main run loop, so an autoreleased runtime can deallocate.
    private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(timeout: Double = 20, _ predicate: () -> Bool) async -> Bool {
        let attempts = Int(timeout / 0.05)
        for _ in 0..<attempts {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return predicate()
    }
}

private final class FrameProbe: NSObject, WKScriptMessageHandler {
    private let lock = NSLock()
    private var frames: [(WKFrameInfo, String)] = []

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let body = message.body as? String ?? ""
        lock.lock()
        frames.append((message.frameInfo, body))
        lock.unlock()
    }

    func frame(path: String) -> WKFrameInfo? {
        lock.lock()
        defer { lock.unlock() }
        return frames.first { info, body in
            info.request.url?.path == path || body == path
        }?.0
    }
}

private extension BrowserSession {
    var isLoading: Bool { runtime?.webView.isLoading == true }
}

@MainActor
private final class PreviewOpener: RainWebViewLinkDelegate {
    var urls: [URL] = []
    var imageURLs: [URL] = []

    func rainWebViewOpenImageInNewTab(_ url: URL) { imageURLs.append(url) }
    func rainWebViewSaveImage(_ url: URL) { imageURLs.append(url) }
    func rainWebViewOpenInNewTab(_ url: URL) {}
    func rainWebViewOpenInNewWindow(_ url: URL) {}
    func rainWebViewOpenPreview(_ url: URL) { urls.append(url) }
    func rainWebViewDownload(_ url: URL) {}
    func rainWebViewAddToReadingList(_ url: URL, title: String) {}
    func rainWebViewDisablesReadingList() -> Bool { false }
}
