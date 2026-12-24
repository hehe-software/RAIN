// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

enum UIReviewSnapshotError: Error {
    case missingWindow
    case unreadable
}

/// Seeded browser and offscreen window renders for UI review. Later slices reuse this.
@MainActor
enum UIReviewSnapshots {
    @MainActor
    struct Seed {
        var workspace: BrowserWorkspace
        var controller: BrowserWindowController
        var suiteName: String
        var readingGroup: UUID
        var workProfileID: UUID
        var essentialIDs: [UUID]
        var pinnedID: UUID
        var normalIDs: [UUID]

        var reading: SpaceKey {
            .persisted(.named(profileID: BrowserProfile.personalID, groupID: readingGroup))
        }

        var work: SpaceKey {
            .persisted(.default(profileID: workProfileID))
        }

    }

    /// Drops `seed` before waiting on its web views. The seed value holds the workspace,
    /// so this step is synchronous and the wait is `finishClose`. An async inout of the
    /// caller's property cannot cross the suspension.
    static func prepareClose(_ seed: inout Seed?) -> PreparedSeed? {
        detach(&seed)
    }

    static func finishClose(_ prepared: PreparedSeed?) async {
        guard let prepared else { return }
        await finishRelease(watched: prepared.watched, stores: prepared.stores)
        UserDefaults(suiteName: prepared.suiteName)?.removePersistentDomain(forName: prepared.suiteName)
    }

    struct PreparedSeed {
        var watched: [ReleasedWebView]
        var stores: [UUID]
        var suiteName: String
    }

    private static func detach(_ seed: inout Seed?) -> PreparedSeed? {
        guard let current = seed else { return nil }
        seed = nil
        var closing = [current.workspace]
        let watched = capture(&closing)
        return PreparedSeed(watched: watched, stores: [current.workProfileID], suiteName: current.suiteName)
    }

    /// A web view captured before its session closes. Teardown waits until this is nil.
    final class ReleasedWebView {
        weak var view: WKWebView?
        init(_ view: WKWebView) { self.view = view }
    }

    /// Closes each workspace's sessions and windows, waits until those web views deallocate,
    /// then removes non-Personal stores. Removal retries for 10 seconds and fails the test
    /// if WebKit still reports the store in use.
    ///
    /// `workspaces` is cleared before the wait. The caller must already have dropped every
    /// other reference; a workspace that outlives this call keeps any web view its session
    /// factory captured, and the store stays in use.
    static func release(_ workspaces: inout [BrowserWorkspace], removing stores: [UUID] = []) async {
        let watched = capture(&workspaces)
        await finishRelease(watched: watched, stores: stores)
    }

    /// Closes every session a catalog still owns, waits until those web views deallocate,
    /// then removes non-Personal stores with the same 10 second budget.
    /// `catalogs` is cleared before the wait.
    static func release(_ catalogs: inout [SpaceCatalog], removing stores: [UUID] = []) async {
        let watched = capture(&catalogs)
        await finishRelease(watched: watched, stores: stores)
    }

    /// Empties `workspaces` and returns weak references to the web views it closed.
    /// The strong references are gone before this returns.
    private static func capture(_ workspaces: inout [BrowserWorkspace]) -> [ReleasedWebView] {
        var held = workspaces
        workspaces.removeAll()
        let watched: [ReleasedWebView] = autoreleasepool {
            var watched: [ReleasedWebView] = []
            var views: [WKWebView] = []
            for workspace in held {
                let captured = workspace.shutdownForDataStoreRemoval()
                views.append(contentsOf: captured)
                watched.append(contentsOf: captured.map(ReleasedWebView.init))
            }
            detach(views)
            views.removeAll()
            return watched
        }
        held.removeAll()
        return watched
    }

    private static func capture(_ catalogs: inout [SpaceCatalog]) -> [ReleasedWebView] {
        var held = catalogs
        catalogs.removeAll()
        let watched: [ReleasedWebView] = autoreleasepool {
            var watched: [ReleasedWebView] = []
            var views: [WKWebView] = []
            for catalog in held {
                catalog.forEachSession { session in
                    if let webView = session.webView {
                        views.append(webView)
                        watched.append(ReleasedWebView(webView))
                    }
                    session.close()
                }
            }
            detach(views)
            views.removeAll()
            return watched
        }
        held.removeAll()
        return watched
    }

    /// Drops the last app-side references. Does not read `configuration.websiteDataStore`;
    /// touching that during removal keeps an autoreleased store alive.
    private static func detach(_ views: [WKWebView]) {
        for webView in views {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            let scripts = webView.configuration.userContentController
            scripts.removeAllUserScripts()
            scripts.removeAllScriptMessageHandlers()
            webView.removeFromSuperview()
        }
    }

    private static func finishRelease(watched: [ReleasedWebView], stores: [UUID]) async {
        await pumpUntilReleased(watched)
        for id in stores where id != BrowserProfile.personalID {
            await removeWebsiteDataStore(id)
        }
    }

    /// Pumps the main queue until every captured web view has deallocated.
    /// Public teardown does not kill the network process, so a view can outlive
    /// `close()` while earlier tests still hold WebKit. A view that is still
    /// alive after 10 seconds reaches `removeWebsiteDataStore`, which fails the test.
    private static func pumpUntilReleased(_ watched: [ReleasedWebView]) async {
        // 10 seconds. Removal starts only after this returns.
        // The first turn drains the caller's autorelease pool, which can still hold a web view.
        for _ in 0..<200 {
            if watched.allSatisfy({ $0.view == nil }) { return }
            await pump(1)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Two profiles, three spaces, two essentials, one pin, five local blank tabs.
    /// A fixture base opts into real loopback navigation for the window capture tour;
    /// the default keeps the offscreen snapshot suites' blank web views unchanged.
    static func makeSeededBrowser(
        fixtureBaseURL: URL? = nil,
        libraryController: BrowserLibraryController? = nil
    ) throws -> Seed {
        let suiteName = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").sidebar.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? UserDefaults(suiteName: "\(suiteName).fallback")!
        defaults.removePersistentDomain(forName: suiteName)
        let widths = SidebarWidthStore(defaults: defaults)

        let workID = UUID()
        let readingGroup = UUID()
        var work = BrowserProfile(id: workID, name: "Work")
        work.symbol = "briefcase.fill"
        work.color = "green"
        let personal = BrowserProfile(id: BrowserProfile.personalID, name: "Personal")
        let group = BrowserTabGroup(id: readingGroup, profileID: BrowserProfile.personalID, name: "Reading")
        let appearance = SpaceAppearance(groupID: readingGroup, symbol: "book.fill", color: "orange")
        let library = LibrarySpaceCatalog(
            profiles: [personal, work],
            groups: [group],
            appearances: [appearance]
        )

        let essentialIDs = [UUID(), UUID()]
        let pinnedID = UUID()
        let normalIDs = (0..<5).map { _ in UUID() }
        let windowID = UUID()
        let hosts = ["one", "two", "three", "four", "five"]
        let normals: [Session2Tab] = try zip(normalIDs, hosts).map { id, host in
            try Session2Tab(id: id, url: fixtureBaseURL?.appendingPathComponent(host) ?? URL(string: "https://\(host).example.invalid/")!)
        }
        let pinURL = fixtureBaseURL?.appendingPathComponent("docs") ?? URL(string: "https://docs.example.invalid/")!
        let mail = fixtureBaseURL?.appendingPathComponent("mail") ?? URL(string: "https://mail.example.invalid/")!
        let cal = fixtureBaseURL?.appendingPathComponent("cal") ?? URL(string: "https://cal.example.invalid/")!
        let reading = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: readingGroup)
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(id: windowID, frame: nil, space: reading),
            ],
            spaces: [
                try Session2SpaceState(
                    space: reading,
                    tabs: normals,
                    pinnedTabs: [],
                    selectedTabID: normalIDs[0],
                    splits: []
                ),
            ],
            essentials: [
                try Session2ProfileEssentials(
                    profileID: BrowserProfile.personalID,
                    essentials: [
                        try Session2Essential(id: essentialIDs[0], pinnedURL: mail, url: mail),
                        try Session2Essential(id: essentialIDs[1], pinnedURL: cal, url: cal),
                        // `pinnedID` is the third tile, shared by every session.
                        try Session2Essential(id: pinnedID, pinnedURL: pinURL, url: pinURL),
                    ]
                ),
            ]
        )

        let workspace = BrowserWorkspace(
            library: libraryController,
            sessionFactory: { id, url in
                BrowserSession(
                    id: id,
                    committedURL: url,
                    browsingContext: BrowsingContext(mode: .normal),
                    rulesLoader: { _ in [] },
                    webViewFactory: { configuration in
                        if fixtureBaseURL != nil {
                            configuration.mediaTypesRequiringUserActionForPlayback = []
                            configuration.preferences.inactiveSchedulingPolicy = .none
                            return WKWebView(frame: .zero, configuration: configuration)
                        }
                        return LocalBlankWebView(frame: .zero, configuration: configuration)
                    }
                )
            },
            spaceLibrary: library,
            sidebarWidths: widths
        )
        try workspace.restore(snapshot: snapshot)
        guard let controller = workspace.controllers.first else { throw UIReviewSnapshotError.missingWindow }
        controller.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        return Seed(
            workspace: workspace,
            controller: controller,
            suiteName: suiteName,
            readingGroup: readingGroup,
            workProfileID: workID,
            essentialIDs: essentialIDs,
            pinnedID: pinnedID,
            normalIDs: normalIDs
        )
    }

    /// Removes a non-Personal store. A store WebKit still holds is retried for 10 seconds.
    /// A store that is still in use fails the test.
    static func removeWebsiteDataStore(_ id: UUID) async {
        guard id != BrowserProfile.personalID else { return }
        detachWebViews(using: id)
        var last: Error?
        for _ in 0..<200 {
            do {
                try await ProfileDataStores.removeWebsiteDataStore(for: id)
                return
            } catch {
                last = error
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        XCTFail("could not remove website data store \(id): \(String(describing: last))")
    }

    /// Pulls a profile's web views out of any open window before `WKWebsiteDataStore.remove`.
    /// A view left mounted (the page card's SwiftUI host, or a window that is still closing)
    /// makes removal fail with "Data store is in use".
    private static func detachWebViews(using id: UUID) {
        autoreleasepool {
            MainActor.assumeIsolated {
                var matched: [WKWebView] = []
                func walk(_ view: NSView) {
                    if let webView = view as? WKWebView,
                       webView.configuration.websiteDataStore.identifier == id {
                        matched.append(webView)
                        return
                    }
                    for subview in view.subviews { walk(subview) }
                }
                for window in NSApp.windows {
                    if let content = window.contentView { walk(content) }
                }
                for webView in matched {
                    webView.stopLoading()
                    webView.navigationDelegate = nil
                    webView.uiDelegate = nil
                    webView.removeFromSuperview()
                }
                matched.removeAll()
            }
        }
    }

    static func pump(_ turns: Int) async {
        for _ in 0..<turns {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    static func render(window: NSWindow, name: String, appearance: NSAppearance.Name) throws -> URL {
        guard let named = NSAppearance(named: appearance) else { throw UIReviewSnapshotError.unreadable }
        window.appearance = named
        guard let content = window.contentView else { throw UIReviewSnapshotError.missingWindow }
        let view = window.toolbar?.identifier == "rain.browser" ? (content.superview ?? content) : content
        view.appearance = named
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw UIReviewSnapshotError.unreadable
        }
        let effects = visualEffects(in: view)
        let hidden = effects.map(\.isHidden)
        effects.forEach { $0.isHidden = true }
        defer {
            for (effect, wasHidden) in zip(effects, hidden) {
                effect.isHidden = wasHidden
            }
        }
        named.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: rep)
            // Vibrancy does not survive an offscreen cache. The backdrop is opaque;
            // redraw the real sidebar controls into that bitmap. Forms have no sidebar,
            // so their buttons and palette are drawn the same way.
            if findSidebar(in: view) != nil {
                paintSidebar(in: view, into: rep)
            } else {
                paintTree(view, into: rep)
            }
        }
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw UIReviewSnapshotError.unreadable
        }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("rain-ui-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(name).png")
        try data.write(to: url)
        return url
    }

    /// The bitmap context from `bitmapImageRepForCachingDisplay` is already in
    /// points, unflipped, with the backing scale in its transform.
    private static func paintSidebar(in root: NSView, into rep: NSBitmapImageRep) {
        guard let sidebar = findSidebar(in: root) else { return }
        paintTree(sidebar, into: rep, root: root)
    }

    private static func paintTree(_ view: NSView, into rep: NSBitmapImageRep, root: NSView? = nil) {
        guard let graphics = NSGraphicsContext(bitmapImageRep: rep) else { return }
        let previous = NSGraphicsContext.current
        let cg = graphics.cgContext
        paint(view, root: root ?? view, clip: (root ?? view).bounds, cg: cg)
        NSGraphicsContext.current = previous
    }

    private static func findSidebar(in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == "sidebar" { return view }
        for subview in view.subviews {
            if let found = findSidebar(in: subview) { return found }
        }
        return nil
    }

    private static func visualEffects(in view: NSView) -> [NSVisualEffectView] {
        var found: [NSVisualEffectView] = []
        if let effect = view as? NSVisualEffectView { found.append(effect) }
        for subview in view.subviews {
            found.append(contentsOf: visualEffects(in: subview))
        }
        return found
    }

    private static func paint(_ view: NSView, root: NSView, clip: NSRect, cg: CGContext) {
        if view.isHidden || view is NSVisualEffectView || view.className.contains("WKWebView") { return }
        let frame = view.convert(view.bounds, to: root)
        let visible = frame.intersection(clip)
        guard !visible.isNull, visible.width > 0.5, visible.height > 0.5 else { return }
        cg.saveGState()
        cg.clip(to: visible)
        if view.isFlipped {
            cg.translateBy(x: frame.minX, y: frame.maxY)
            cg.scaleBy(x: 1, y: -1)
        } else {
            cg.translateBy(x: frame.minX, y: frame.minY)
        }
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: view.isFlipped)
        view.draw(view.bounds)
        NSGraphicsContext.current = previous
        cg.restoreGState()
        if view is NSTextField { return }
        for subview in view.subviews where !subview.isHidden {
            paint(subview, root: root, clip: visible, cg: cg)
        }
    }

    static func assertWritten(
        _ url: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let data = try? Data(contentsOf: url), let rep = NSBitmapImageRep(data: data) else {
            XCTFail("missing snapshot \(url.lastPathComponent)", file: file, line: line)
            return
        }
        XCTAssertGreaterThan(data.count, 1024, url.lastPathComponent, file: file, line: line)
        XCTAssertGreaterThan(rep.pixelsWide * rep.pixelsHigh, 100, file: file, line: line)
        var colors = Set<String>()
        var opaque = 0
        let stepX = max(1, rep.pixelsWide / 48)
        let stepY = max(1, rep.pixelsHigh / 48)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.alphaComponent > 0.05 { opaque += 1 }
                // Alpha is part of the key: offscreen renders skip vibrancy materials, so faint
                // washes over a transparent panel differ from it only in alpha.
                let key = "\(Int(color.redComponent * 16)),\(Int(color.greenComponent * 16)),\(Int(color.blueComponent * 16)),\(Int(color.alphaComponent * 4))"
                colors.insert(key)
            }
        }
        if opaque <= 10 || colors.count <= 3 {
            // The snapshot folder sits in the sandboxed test container; the result bundle doesn't.
            XCTContext.runActivity(named: "Failed snapshot \(url.lastPathComponent)") { activity in
                let attachment = XCTAttachment(contentsOfFile: url)
                attachment.lifetime = .keepAlways
                activity.add(attachment)
            }
        }
        XCTAssertGreaterThan(opaque, 10, url.lastPathComponent, file: file, line: line)
        XCTAssertGreaterThan(colors.count, 3, "\(url.lastPathComponent) sampled colors (r,g,b in 16ths): \(colors.sorted())",
                             file: file, line: line)
    }
}

/// Loads `about:blank` and leaves the session's committed URL and title alone.
final class LocalBlankWebView: WKWebView {
    override func load(_ request: URLRequest) -> WKNavigation? {
        super.load(URLRequest(url: URL(string: "about:blank")!))
    }
}

extension BrowserWindowController {
    /// Hides the sidebar with ⌘S (unless it is already hidden) and brings it out
    /// from the window's edge, held there so a real pointer moving during the
    /// test can't send it back in; `endPeekForTest()` releases the hold and docks.
    /// Leaves compact mode first: its edge waits for the dwell, which the
    /// injected clock tests cover.
    func peekSidebarForTest() {
        if compactMode.isCompact { toggleCompactMode(nil) }
        if compactMode.state == .docked { toggleSidebarCollapsed() }
        let input: CompactModeInput = compactInput
        let frame = input.contentScreenFrame
        input.pointerMoved(to: NSPoint(x: frame.midX, y: frame.midY))
        input.pointerMoved(to: NSPoint(x: input.side == .leading ? frame.minX + 1 : frame.maxX - 1, y: frame.midY))
        compactMode.holdBegan(.tabDrag)
    }

    func endPeekForTest() {
        compactMode.holdEnded(.tabDrag)
        toggleSidebar(nil)
    }
}
