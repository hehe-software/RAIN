// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import GRDB
import WebKit
import XCTest
@testable import RainMac

/// Space and profile operations on top of the library: stored rows, cookie isolation,
/// history admission, sidebar swipe, and one window per space.
@MainActor
final class SpaceOperationsTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        private(set) var wheelEvents = 0
        override func scrollWheel(with event: NSEvent) { wheelEvents += 1 }
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private var roots: [URL] = []
    private var suites: [String] = []
    private var stores: [UUID] = []
    private var workspaces: [BrowserWorkspace] = []
    private var server: CookieFixture?
    private var savedTabbing = false

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    override func tearDown() async throws {
        server?.stop()
        server = nil
        var closing = workspaces
        workspaces = []
        let created = stores
        stores = []
        await UIReviewSnapshots.release(&closing, removing: created)
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites = []
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots = []
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        try await super.tearDown()
    }

    func testStoredSpaceCreateRenameAndDelete() async throws {
        let database = try makeDatabase("stored-space")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let widths = makeWidths()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: quietFactory,
            sidebarWidths: widths
        ))
        let window = try workspace.newWindow()
        try await workspace.createSpace(
            name: "Reading",
            profileID: BrowserProfile.personalID,
            symbol: "book.fill",
            color: "orange",
            in: window
        )

        let reading = try XCTUnwrap(window.spaceKey)
        let peer = try workspace.newWindow()
        let work = try await workspace.createProfile(name: "Work", symbol: "briefcase.fill", color: "green")
        stores.append(work.id)
        try workspace.show(space: .persisted(.default(profileID: work.id)), in: peer)
        try await workspace.createSpace(
            name: " Notes ",
            profileID: BrowserProfile.personalID,
            symbol: "tray.fill",
            color: "green",
            in: window
        )
        let notes = try XCTUnwrap(window.spaceKey)
        guard case let .persisted(.named(profileID, groupID)) = notes else {
            XCTFail("creating a space should show that named space")
            return
        }
        XCTAssertEqual(profileID, BrowserProfile.personalID)
        XCTAssertEqual(window.sidebarModel.spaceName, "Notes")

        XCTAssertTrue(peer.sidebarModel.spaces.contains { $0.name == "Notes" })
        let other = try await workspace.createProfile(name: "Other", symbol: "folder.fill", color: "blue")
        stores.append(other.id)
        XCTAssertTrue(window.sidebarModel.spaces.contains { $0.name == "Other" })
        XCTAssertTrue(peer.sidebarModel.spaces.contains { $0.name == "Other" })
        let notesIndex = try XCTUnwrap(window.sidebarModel.spaces.firstIndex { $0.id == notes })
        place(window)
        try workspace.switchToSpace(at: 0, from: window)
        let transition = window.spaceTransitionCount
        try workspace.switchToSpace(at: 0, from: window)
        XCTAssertEqual(window.spaceTransitionCount, transition)
        try workspace.switchSpace(by: -1, from: window)
        XCTAssertEqual(window.spaceTransitionCount, transition + 1)
        // The final space belongs to Other and has no owner.
        XCTAssertEqual(window.spaceKey, window.sidebarModel.spaces.last?.id)
        try workspace.switchSpace(by: 1, from: window)
        XCTAssertEqual(window.spaceTransitionCount, transition + 2)
        XCTAssertEqual(window.spaceKey, .persisted(.default(profileID: BrowserProfile.personalID)))
        try workspace.switchToSpace(at: notesIndex, from: window)
        XCTAssertEqual(window.sidebarModel.spaceName, "Notes")
        XCTAssertEqual(window.sidebarModel.spaceSymbol, "tray.fill")
        XCTAssertEqual(window.sidebarModel.spaceColorName, "green")
        XCTAssertEqual(window.sidebarModel.spaces.filter(\.isCurrent).map(\.id), [notes])
        window.beginSpaceRename()
        let editor = try XCTUnwrap(findIdentifier("spaceHeader.rename", in: window.window?.contentView) as? NSTextField)
        editor.stringValue = "Draft"
        try workspace.show(space: reading, in: window)
        XCTAssertTrue(editor.isHidden)
        XCTAssertEqual(workspace.orderedSpaces().first { $0.key == notes }?.name, "Notes")
        try workspace.show(space: notes, in: window)
        window.beginSpaceRename()
        editor.stringValue = "   "
        let header = try XCTUnwrap(editor.delegate as? SpaceHeaderView)
        XCTAssertTrue(header.control(editor, textView: editor.currentEditor() as? NSTextView ?? NSTextView(),
                                     doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(editor.isHidden)
        XCTAssertEqual(window.sidebarModel.spaceName, "Notes")
        let reader = try DatabaseQueue(path: database.path, configuration: readerConfiguration())
        try await reader.read { db in
            let groupColumns = try Self.columnNames(db, table: "browserTabGroup")
            XCTAssertEqual(groupColumns, ["id", "profileID", "name", "selectedTabID"])
            let appearanceColumns = try Self.columnNames(db, table: "spaceAppearance")
            XCTAssertEqual(appearanceColumns, ["groupID", "symbol", "color"])
            let row = try XCTUnwrap(Row.fetchOne(
                db,
                sql: "SELECT id, profileID, name, selectedTabID IS NULL AS selectedNull FROM browserTabGroup WHERE id = ?",
                arguments: [groupID.uuidString]
            ))
            XCTAssertEqual(try row.decode(String.self, forColumn: "id"), groupID.uuidString)
            XCTAssertEqual(try row.decode(String.self, forColumn: "profileID"), BrowserProfile.personalID.uuidString)
            XCTAssertEqual(try row.decode(String.self, forColumn: "name"), "Notes")
            XCTAssertEqual(try row.decode(Int.self, forColumn: "selectedNull"), 1)
            let look = try XCTUnwrap(Row.fetchOne(
                db,
                sql: "SELECT symbol, color FROM spaceAppearance WHERE groupID = ?",
                arguments: [groupID.uuidString]
            ))
            XCTAssertEqual(try look.decode(String.self, forColumn: "symbol"), "tray.fill")
            XCTAssertEqual(try look.decode(String.self, forColumn: "color"), "green")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserHistory") ?? -1, 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserBookmark") ?? -1, 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserReadingList") ?? -1, 0)
        }

        let held = try workspace.newTab(from: window).session
        XCTAssertNotNil(held.webView)
        do {
            try await workspace.renameSpace(notes, to: " reading ")
            XCTFail("expected the other space's name to be refused")
        } catch let error as TabGroupError {
            XCTAssertEqual(error, .duplicateName)
            XCTAssertEqual(error.errorDescription, "A session with this name already exists.")
        }
        XCTAssertEqual(window.spaceKey, notes)

        try await workspace.deleteSpace(notes)
        held.activate()
        XCTAssertNil(held.webView)
        XCTAssertEqual(window.spaceKey, .persisted(.default(profileID: BrowserProfile.personalID)))
        XCTAssertFalse(window.sidebarModel.normal.contains { $0.id == held.id })
        XCTAssertFalse(window.sidebarModel.pinned.contains { $0.id == held.id })
        XCTAssertFalse(workspace.orderedSpaces().contains { $0.key == notes })
        try await reader.read { db in
            XCTAssertEqual(
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserTabGroup WHERE id = ?", arguments: [groupID.uuidString]) ?? -1,
                0
            )
            XCTAssertEqual(
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM spaceAppearance WHERE groupID = ?", arguments: [groupID.uuidString]) ?? -1,
                0
            )
            XCTAssertEqual(
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserTabGroup WHERE name = ?", arguments: ["Reading"]) ?? -1,
                1
            )
        }

        // Continue through the inline New Space page and its rejected names.
        do {
            place(window)
            let browser = try XCTUnwrap(window.window)
            try await openNewSpaceFromFooter(in: browser)
            XCTAssertNil(browser.attachedSheet)
            browser.contentView?.layoutSubtreeIfNeeded()
            let name = try XCTUnwrap(findIdentifier("newSpace.name", in: browser.contentView) as? NSTextField)
            let create = try XCTUnwrap(findIdentifier("newSpace.create", in: browser.contentView) as? NSButton)
            let popup = try XCTUnwrap(findIdentifier("newSpace.profile", in: browser.contentView) as? NSPopUpButton)
            XCTAssertEqual(popup.itemTitles, workspace.profileList().map(\.name))
            XCTAssertEqual(name.stringValue, "")
            XCTAssertEqual(name.placeholderString, "Session name")
            let orange = try XCTUnwrap(findIdentifier("space.color.orange", in: browser.contentView) as? NSButton)
            orange.performClick(nil)
            let symbol = try XCTUnwrap(findIdentifier("newSpace.symbol", in: browser.contentView) as? NSButton)
            symbol.performClick(nil)
            let book = try XCTUnwrap(findIdentifierAnywhere("space.symbol.book.fill") as? NSButton)
            book.performClick(nil)
            UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: browser, name: "new-space-form", appearance: .aqua))
            create.performClick(nil)
            try await waitUntil {
                window.sidebarModel.spaceName == "Session 1" && self.newSpaceIsHidden(in: browser)
            }
            XCTAssertEqual(window.sidebarModel.spaceColorName, "orange")
            XCTAssertEqual(window.sidebarModel.spaceSymbol, "book.fill")
            XCTAssertNil(browser.attachedSheet)

            try await openNewSpaceFromFooter(in: browser)
            browser.contentView?.layoutSubtreeIfNeeded()
            let secondName = try XCTUnwrap(findIdentifier("newSpace.name", in: browser.contentView) as? NSTextField)
            let secondCreate = try XCTUnwrap(findIdentifier("newSpace.create", in: browser.contentView) as? NSButton)
            XCTAssertEqual(secondName.stringValue, "")
            XCTAssertEqual(secondName.placeholderString, "Session name")
            try await enterText("   ", in: secondName, window: browser)
            secondCreate.performClick(nil)
            try await waitUntil {
                window.sidebarModel.spaceName == "Session 2" && self.newSpaceIsHidden(in: browser)
            }

            try await openNewSpaceFromFooter(in: browser)
            browser.contentView?.layoutSubtreeIfNeeded()
            let thirdName = try XCTUnwrap(findIdentifier("newSpace.name", in: browser.contentView) as? NSTextField)
            let thirdCreate = try XCTUnwrap(findIdentifier("newSpace.create", in: browser.contentView) as? NSButton)
            try await enterText("Session 1", in: thirdName, window: browser)
            thirdCreate.performClick(nil)
            let duplicate = try await waitForError(in: browser.contentView)
            XCTAssertEqual(duplicate, TabGroupError.duplicateName.errorDescription)
            XCTAssertNil(browser.attachedSheet)
            XCTAssertFalse(newSpaceIsHidden(in: browser))

            try await enterText(
                String(repeating: "a", count: BrowserLibraryStore.maximumTabGroupNameLength + 1),
                in: thirdName, window: browser
            )
            thirdCreate.performClick(nil)
            browser.contentView?.layoutSubtreeIfNeeded()
            let invalid = try XCTUnwrap(findIdentifier("newSpace.error", in: browser.contentView) as? NSTextField)
            XCTAssertFalse(invalid.isHidden)
            XCTAssertEqual(invalid.stringValue, TabGroupError.invalidName.errorDescription)
            XCTAssertNil(browser.attachedSheet)
            XCTAssertEqual(window.sidebarModel.spaceName, "Session 2")
        }

    }

    func testCrossProfileMoveIsolatesCookiesAndSameProfileKeepsTheWebView() async throws {
        let fixture = try CookieFixture()
        server = fixture
        let token = "rainiso-\(UUID().uuidString.lowercased())"
        fixture.setCookie = token
        let database = try makeDatabase("cookies")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let alpha = try await library.createProfile(name: "Alpha", symbol: "star.fill", color: "red")
        let beta = try await library.createProfile(name: "Beta", symbol: "heart.fill", color: "purple")
        stores.append(contentsOf: [alpha.id, beta.id])
        let desk = try await library.createSpace(name: "Desk", profileID: alpha.id, symbol: "tray.fill", color: "orange")
        let widths = makeWidths()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: liveFactory,
            sidebarWidths: widths
        ))
        let tabID = UUID()
        let alphaSpace = Session2SpaceRef.default(profileID: alpha.id)
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: alphaSpace)],
            spaces: [
                try Session2SpaceState(
                    space: alphaSpace,
                    tabs: [try Session2Tab(id: tabID, url: nil)],
                    pinnedTabs: [],
                    selectedTabID: tabID,
                    splits: []
                ),
            ],
            essentials: []
        )
        try workspace.restore(snapshot: snapshot)
        let window = try XCTUnwrap(workspace.controllers.first)
        place(window)
        await pump(8)

        let session = window.session
        XCTAssertEqual(session.id, tabID)
        session.enqueueLoad(fixture.url("/set"))
        let setter = try await waitForPage(session, path: "/set")
        let planted = try await cookieText(setter)
        XCTAssertTrue(planted.contains(token), planted)
        session.enqueueLoad(fixture.url("/read"))
        let reader = try await waitForPage(session, path: "/read")
        let visible = try await cookieText(reader)
        XCTAssertTrue(visible.contains(token), visible)
        let webView = try XCTUnwrap(session.webView)

        let deskKey = SpaceKey.persisted(.named(profileID: alpha.id, groupID: desk.id))
        _ = try workspace.newTab(from: window)
        let kept = try workspace.moveTab(tabID, to: deskKey)
        XCTAssertTrue(kept.webView === webView)
        XCTAssertEqual(kept.browsingContext.profileID, alpha.id)

        try workspace.show(space: .persisted(.default(profileID: beta.id)), in: window)
        let moved = try workspace.moveTab(tabID, to: .persisted(.default(profileID: beta.id)))
        XCTAssertFalse(moved.webView === webView)
        XCTAssertEqual(moved.id, tabID)
        XCTAssertEqual(moved.browsingContext.profileID, beta.id)
        await pump(4)
        XCTAssertNil(webView.superview)
        let reloaded = try await waitForPage(moved, path: "/read")
        let crossed = try await cookieText(reloaded)
        XCTAssertFalse(crossed.contains(token), crossed)
        XCTAssertEqual(reloaded.url?.path, "/read")
    }

    func testHistoryAfterAMoveBelongsToTheDestinationProfile() async throws {
        let database = try makeDatabase("history-move")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let work = try await library.createProfile(name: "Work", symbol: "briefcase.fill", color: "green")
        let other = try await library.createProfile(name: "Other", symbol: "folder.fill", color: "orange")
        stores.append(contentsOf: [work.id, other.id])
        let desk = try await library.createSpace(name: "Desk", profileID: work.id, symbol: "tray.fill", color: "yellow")
        let widths = makeWidths()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: quietFactory,
            sidebarWidths: widths
        ))
        let tabID = UUID()
        let page = URL(string: "https://moved.example.invalid/after")!
        let origin = Session2SpaceRef.named(profileID: work.id, groupID: desk.id)
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: origin)],
            spaces: [
                try Session2SpaceState(
                    space: origin,
                    tabs: [try Session2Tab(id: tabID, url: page)],
                    pinnedTabs: [],
                    selectedTabID: tabID,
                    splits: []
                ),
            ],
            essentials: []
        )
        try workspace.restore(snapshot: snapshot)
        let destination = SpaceKey.persisted(.default(profileID: other.id))
        let session = try workspace.moveTab(tabID, to: destination)
        XCTAssertEqual(session.id, tabID)
        XCTAssertEqual(session.browsingContext.profileID, other.id)
        XCTAssertNotNil(session.emitHistoryVisit(for: page))

        let there = try await library.history(matching: "moved.example", limit: 10, profileID: other.id)
        XCTAssertEqual(there.map(\.url), [page])
        let source = try await library.history(matching: "", limit: 10, profileID: work.id)
        XCTAssertTrue(source.isEmpty)
        let personal = try await library.history(matching: "moved.example", limit: 10)
        XCTAssertTrue(personal.isEmpty)
    }

    func testSwipeRoutingAndSidebarCommitSpringBackAndShutdownFlow() async throws {
        struct Sample {
            var phase: NSEvent.Phase = []
            var momentum: NSEvent.Phase = []
            var command = false
            var sidebar = false
            var precise = true
            var eligible = true
            var dx: CGFloat = -30
            var dy: CGFloat = 0
        }
        let sequences: [(String, [Sample], SpaceSwipeRouter.Decision)] = [
            ("Command over page drains momentum", [
                Sample(phase: .mayBegin, command: true), Sample(phase: .began, command: true),
                Sample(phase: .changed, command: true), Sample(phase: .ended, command: true),
                Sample(momentum: .began), Sample(momentum: .changed), Sample(momentum: .ended),
            ], .window),
            ("Release Command and leave eligibility after capture", [
                Sample(phase: .mayBegin, command: true), Sample(phase: .began),
                Sample(phase: .changed, eligible: false), Sample(phase: .ended),
                Sample(momentum: .began), Sample(momentum: .ended),
            ], .window),
            ("Command pressed after mayBegin stays with page", [
                Sample(phase: .mayBegin), Sample(phase: .mayBegin, command: true),
                Sample(phase: .began, command: true),
                Sample(phase: .changed, command: true, sidebar: true), Sample(phase: .ended),
                Sample(momentum: .began, command: true), Sample(momentum: .ended),
            ], .passThrough),
            ("Plain sidebar stays sidebar outside its bounds", [
                Sample(phase: .mayBegin, sidebar: true), Sample(phase: .began, sidebar: true),
                Sample(phase: .changed), Sample(phase: .ended), Sample(momentum: .ended),
            ], .sidebar),
            ("Command gesture ends without momentum", [
                Sample(phase: .began, command: true), Sample(phase: .changed), Sample(phase: .ended),
            ], .window),
            ("Sidebar gesture ends without momentum", [
                Sample(phase: .began, sidebar: true), Sample(phase: .changed), Sample(phase: .ended),
            ], .sidebar),
            ("Private or ineligible window", [
                Sample(phase: .mayBegin, command: true, eligible: false),
                Sample(phase: .began, command: true), Sample(phase: .ended), Sample(momentum: .ended),
            ], .passThrough),
            ("Ineligible sidebar", [Sample(phase: .began, sidebar: true, eligible: false),
                                    Sample(phase: .changed, sidebar: true)], .passThrough),
            ("Wheel is not a trackpad swipe", [Sample(phase: .began, command: true, precise: false),
                                               Sample(phase: .changed, command: true)], .passThrough),
            ("Command vertical lock still belongs to window", [
                Sample(phase: .began, command: true, dx: 0, dy: 30),
                Sample(phase: .changed, dx: 0, dy: 60), Sample(phase: .cancelled),
                Sample(momentum: .began), Sample(momentum: .cancelled),
            ], .window),
            ("Missing start cannot claim the page", [Sample(phase: .changed, command: true),
                                                    Sample(phase: .ended)], .passThrough),
        ]
        for (name, samples, expected) in sequences {
            var router = SpaceSwipeRouter()
            for (index, sample) in samples.enumerated() {
                XCTAssertEqual(router.route(phase: sample.phase, momentumPhase: sample.momentum,
                                            deltaX: sample.dx, deltaY: sample.dy, commandHeld: sample.command,
                                            pointerInVisibleSidebar: sample.sidebar, hasPreciseDeltas: sample.precise,
                                            windowEligible: sample.eligible), expected, "\(name), event \(index)")
            }
            for precise in [false, true] {
                XCTAssertEqual(router.route(phase: [], momentumPhase: [], deltaX: 0, deltaY: -20,
                                            commandHeld: false, pointerInVisibleSidebar: true,
                                            hasPreciseDeltas: precise, windowEligible: true), .passThrough,
                               "A phase-less event after the gesture stays independent: \(name), precise: \(precise)")
            }
            XCTAssertEqual(router.route(phase: .began, momentumPhase: [], deltaX: -20, deltaY: 0,
                                        commandHeld: false, pointerInVisibleSidebar: false,
                                        hasPreciseDeltas: true, windowEligible: true), .passThrough,
                           "The next gesture must choose again: \(name)")
        }

        let readingID = UUID()
        let workspace = track(BrowserWorkspace(sessionFactory: quietFactory,
            spaceLibrary: LibrarySpaceCatalog(
                profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
                groups: [BrowserTabGroup(id: readingID, profileID: BrowserProfile.personalID, name: "Reading")],
                appearances: [SpaceAppearance(groupID: readingID, symbol: "book.fill", color: "orange")]),
            sidebarWidths: makeWidths()))
        let personalTab = UUID()
        let pinID = UUID()
        let firstID = UUID()
        let selectedID = UUID()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let reading = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: readingID)
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [
                try spaceState(space: personal, tabs: [(personalTab, fixture(0))], selected: personalTab),
                try spaceState(
                    space: reading,
                    tabs: [(firstID, fixture(1)), (selectedID, fixture(2))],
                    pinned: [(pinID, fixture(3), fixture(3))],
                    selected: selectedID
                ),
            ],
            essentials: []
        )
        try workspace.restore(snapshot: snapshot)
        let controller = try XCTUnwrap(workspace.controllers.first)
        place(controller)
        controller.resizeSidebar(to: 280)
        controller.window?.layoutIfNeeded()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let sidebar = try XCTUnwrap(findAccessibility("sidebar", in: controller.window?.contentView))
        let width = sidebar.bounds.width
        XCTAssertGreaterThan(width, 100)

        _ = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0, pointerInsideSidebar: true)
        let tracking = controller.receiveSpaceSwipe(phase: .changed, deltaX: -12, deltaY: 0, pointerInsideSidebar: true)
        guard case .tracking = tracking else {
            XCTFail("a horizontal change should track, got \(tracking)")
            return
        }
        let ended = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0, pointerInsideSidebar: false)
        XCTAssertEqual(ended.decision, .springBack)
        let after = controller.receiveSpaceSwipe(phase: .changed, deltaX: -12, deltaY: 0, pointerInsideSidebar: false)
        XCTAssertEqual(after, .ignore)

        _ = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0, pointerInsideSidebar: true)
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: -12, deltaY: 0, pointerInsideSidebar: false)
        let momentum = controller.receiveSpaceSwipe(phase: .momentum, deltaX: -40, deltaY: 0, pointerInsideSidebar: false)
        XCTAssertEqual(momentum.decision, .springBack)
        let settled = controller.receiveSpaceSwipe(phase: .changed, deltaX: -12, deltaY: 0, pointerInsideSidebar: true)
        XCTAssertEqual(settled, .ignore)

        var result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result, .ignore)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: 0, deltaY: 40)
        XCTAssertEqual(result, .ignore)
        result = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result, .ignore)
        XCTAssertEqual(controller.spaceKey, .persisted(personal))

        // A vertical scroll that starts a few points sideways stays a scroll.
        result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: 6, deltaY: 1)
        XCTAssertEqual(result, .ignore)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: 1, deltaY: 20)
        XCTAssertEqual(result, .ignore)
        result = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result, .ignore)
        XCTAssertEqual(controller.spaceKey, .persisted(personal))

        // mac-trackpad-feedback: one tick each time the finger crosses the commit distance
        // toward a space that exists; none toward the first space's empty side, none while
        // the swipe coasts after the fingers lift.
        var cues: [TrackpadFeedback.Cue] = []
        let performer = TrackpadFeedback.performer
        TrackpadFeedback.performer = { cues.append($0) }
        defer { TrackpadFeedback.performer = performer }
        _ = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0, pointerInsideSidebar: true)
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: 12, deltaY: 0, pointerInsideSidebar: true)
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: width * 0.6, deltaY: 0, pointerInsideSidebar: true)
        _ = controller.receiveSpaceSwipe(phase: .cancelled, deltaX: 0, deltaY: 0, pointerInsideSidebar: true)
        XCTAssertEqual(cues, [], "no space before the first one")
        _ = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0, pointerInsideSidebar: true)
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: -12, deltaY: 0, pointerInsideSidebar: true)
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: -width * 0.4, deltaY: 0, pointerInsideSidebar: true)
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: -4, deltaY: 0, pointerInsideSidebar: true)
        XCTAssertEqual(cues, [.threshold], "past the commit distance toward Reading")
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: width * 0.3, deltaY: 0, pointerInsideSidebar: true)
        XCTAssertEqual(cues, [.threshold, .threshold], "back under it")
        let coast = controller.receiveSpaceSwipe(phase: .momentum, deltaX: -width, deltaY: 0, pointerInsideSidebar: true)
        XCTAssertEqual(coast.decision, .springBack)
        XCTAssertEqual(cues.count, 2, "momentum adds no distance and no tick")
        XCTAssertEqual(controller.spaceKey, .persisted(personal))

        // A real flick commits immediately, but the same velocity is stale after a hold.
        var flick = SpaceSwipeGesture()
        _ = flick.send(phase: .began, deltaX: 0, deltaY: 0, sidebarWidth: width, timestamp: 100)
        for index in 1...3 {
            _ = flick.send(phase: .changed, deltaX: -12, deltaY: 0,
                           sidebarWidth: width, timestamp: 100 + Double(index) * 0.01)
        }
        var freshFlick = flick
        XCTAssertEqual(freshFlick.send(phase: .ended, deltaX: 0, deltaY: 0,
                                      sidebarWidth: width, timestamp: 100.04).decision, .commit(.next))
        XCTAssertEqual(flick.send(phase: .ended, deltaX: 0, deltaY: 0,
                                 sidebarWidth: width, timestamp: 100.14).decision, .springBack)

        // Escape cancels a captured swipe as well as the page; release cannot switch space.
        let browser = try XCTUnwrap(controller.window)
        browser.makeKeyAndOrderFront(nil)
        try await openNewSpaceFromFooter(in: browser)
        let name = try XCTUnwrap(findIdentifier("newSpace.name", in: browser.contentView) as? NSTextField)
        try await focusEditor(name, in: browser)
        _ = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        _ = controller.receiveSpaceSwipe(phase: .changed, deltaX: -width * 0.4, deltaY: 0)
        sendKey("\u{1b}", keyCode: 53, to: browser)
        XCTAssertEqual(controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0), .ignore)
        XCTAssertEqual(controller.receiveSpaceSwipe(phase: .momentum, deltaX: -width, deltaY: 0), .ignore)
        XCTAssertEqual(controller.spaceKey, .persisted(personal))
        try await waitUntil { self.newSpaceIsHidden(in: browser) }

        let back = width * 0.30
        result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: back, deltaY: 0)
        XCTAssertEqual(result, .tracking(back))
        result = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result.decision, .springBack)
        XCTAssertEqual(controller.spaceKey, .persisted(personal))

        let short = -(width * 0.20)
        result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: short, deltaY: 0)
        XCTAssertEqual(result, .tracking(short))
        result = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result.decision, .springBack)
        XCTAssertEqual(controller.spaceKey, .persisted(personal))

        let far = -(width * 0.30)
        result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: far, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .cancelled, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result.decision, .springBack)
        XCTAssertEqual(controller.spaceKey, .persisted(personal))

        result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: short, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .momentum, deltaX: far, deltaY: 0)
        XCTAssertEqual(result.decision, .springBack)
        result = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result, .ignore)
        XCTAssertEqual(controller.spaceKey, .persisted(personal))

        result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: far, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result.decision, .commit(.next))
        XCTAssertEqual(controller.spaceKey, .persisted(reading))
        XCTAssertEqual(controller.sidebarModel.pinned.map(\.id), [pinID])
        XCTAssertTrue(controller.sidebarModel.essentials.isEmpty)
        XCTAssertEqual(controller.sidebarModel.normal.map(\.id), [firstID, selectedID])
        XCTAssertEqual(controller.sidebarModel.normal.first { $0.isSelected }?.id, selectedID)
        XCTAssertEqual(controller.session.id, selectedID)

        result = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        result = controller.receiveSpaceSwipe(phase: .changed, deltaX: far, deltaY: 0)
        XCTAssertEqual(result, .tracking(far))
        result = controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0)
        XCTAssertEqual(result.decision, .springBack)
        XCTAssertEqual(controller.spaceKey, .persisted(reading))

        // Opening a tab and switching space twice before either spring lands
        // must settle on the model: full rows, and the last space requested.
        let previousMotion = BrowserAppearanceSettings.shared.motion
        BrowserAppearanceSettings.shared.motion = .full
        Motion.playsInTestHost = true
        let frameMeter = FrameMeter()
        var displayedFrames = 0
        frameMeter.sample = { displayedFrames += 1; return 0 }
        defer {
            frameMeter.stop()
            Motion.playsInTestHost = false
            BrowserAppearanceSettings.shared.motion = previousMotion
        }
        frameMeter.start(on: try XCTUnwrap(controller.window?.contentView))
        func displayFrame() async throws {
            let before = displayedFrames
            CATransaction.flush()
            // Sleeping displays stop display-link callbacks. Keep the chance to
            // interrupt real motion, but let the settle assertions guard the flow
            // when no display is ticking; a missing callback is not a failure.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.1
            while displayedFrames < before + 2 {
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    try await Task.sleep(for: .milliseconds(50))
                    return
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let home = controller.spaceKey
        let opened = try workspace.newTab(from: controller)
        let openedID = opened.session.id
        // This factory suppresses navigation; closing cannot race a first page load.
        XCTAssertTrue(opened.session.webView == nil || opened.session.webView is QuietWebView)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        try await displayFrame()
        let openingRow = try XCTUnwrap(tabRows(in: sidebar).first { $0.representedTabID == openedID })
        if openingRow.layer?.animation(forKey: "sidebarFade") == nil { print("MOTION NOTE: row entrance must still be in flight before close (not in flight; settle assertions still apply)") }
        try workspace.closeTab(openedID)
        // The closed current row leaves without its wash, and holds the gap after it in its own
        // height, so its removal moves nothing (bug, 2026-12-08: after ⌘W the bar shrank under
        // the new current row, and the list snapped 5 pt once the row went).
        XCTAssertFalse(openingRow.drawsWashForTesting, "the closing row keeps its wash")
        let leavingStack = try XCTUnwrap(openingRow.superview as? NSStackView)
        leavingStack.layoutSubtreeIfNeeded()
        let leavingIndex = try XCTUnwrap(leavingStack.arrangedSubviews.firstIndex { $0 === openingRow })
        let below = try XCTUnwrap(leavingStack.arrangedSubviews.dropFirst(leavingIndex + 1).first { !$0.isHidden })
        let heldGap = leavingStack.isFlipped ? below.frame.minY - openingRow.frame.maxY : openingRow.frame.minY - below.frame.maxY
        XCTAssertEqual(heldGap, 0, accuracy: 0.5, "a gap outlives the closing row")
        try await displayFrame()
        if openingRow.layer?.animation(forKey: "sidebarFade") == nil { print("MOTION NOTE: row departure must still be in flight before space switch (not in flight; settle assertions still apply)") }
        try workspace.switchSpace(by: -1, from: controller)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        try await displayFrame()
        let movingStrip = try XCTUnwrap(findAccessibility("sidebarPageStrip", in: sidebar))
        if movingStrip.layer?.animation(forKey: "pageSlide") == nil { print("MOTION NOTE: first space switch must still be in flight (not in flight; settle assertions still apply)") }
        try workspace.switchSpace(by: 1, from: controller)
        try await waitUntil("an interrupted tab row and two space switches to settle", diagnosis: {
            self.sidebarSettleFailures(controller, space: home).joined(separator: "; ")
        }) {
            self.sidebarMotionSettled(controller, space: home)
        }
        let settledSidebar = findAccessibility("sidebar", in: controller.window?.contentView)
        settledSidebar?.layoutSubtreeIfNeeded()
        let rows = tabRows(in: settledSidebar)
        XCTAssertEqual(rows.map { $0.representedTabID }, (controller.sidebarModel.pinned + controller.sidebarModel.normal).map { Optional($0.id) })
        XCTAssertTrue(rows.allSatisfy { $0.frame.height >= 1 && $0.alphaValue >= 0.95 })
        XCTAssertEqual(controller.spaceKey, home)
        XCTAssertFalse(sidebarHasMotion(settledSidebar))
        let strip = try XCTUnwrap(findAccessibility("sidebarPageStrip", in: settledSidebar))
        XCTAssertEqual(strip.frame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(strip.layer.map { Motion.current($0, "transform.translation.x") } ?? 0, 0, accuracy: 0.5)
        XCTAssertFalse(strip.layer?.sublayers?.contains { $0.name == "sidebarOutgoingPage" } ?? false)

        // The installed window monitor owns the same dispatch gate used before AppKit/WebKit.
        let windowMonitor = try XCTUnwrap(controller.spaceSwipeMonitor)
        try workspace.switchSpace(by: -1, from: controller)
        try await waitUntil { self.sidebarMotionSettled(controller, space: .persisted(personal)) }
        controller.activate()
        let sidebarPoint = sidebar.convert(NSPoint(x: sidebar.bounds.midX, y: sidebar.bounds.midY), to: nil)
        XCTAssertEqual(windowMonitor.route(phase: .began, momentumPhase: [], deltaX: 0, deltaY: 0,
            modifiers: [], location: sidebarPoint, hasPreciseDeltas: true), .sidebar)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        browser.beginSheet(sheet, completionHandler: nil)
        XCTAssertTrue(browser.attachedSheet === sheet)
        XCTAssertEqual(windowMonitor.route(phase: .began, momentumPhase: [], deltaX: -30, deltaY: 0,
            modifiers: .command, location: .zero, hasPreciseDeltas: true), .passThrough)
        browser.endSheet(sheet)
        sheet.orderOut(nil)
        try await waitUntil { browser.attachedSheet == nil }
        let privateWorkspace = track(BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [] }, webViewFactory: { QuietWebView(frame: .zero, configuration: $0) })
        }, sidebarWidths: makeWidths()))
        let privateController = try privateWorkspace.newWindow()
        place(privateController)
        let privateMonitor = try XCTUnwrap(privateController.spaceSwipeMonitor)
        XCTAssertEqual(privateMonitor.route(phase: .began, momentumPhase: [], deltaX: -30, deltaY: 0,
            modifiers: .command, location: .zero, hasPreciseDeltas: true), .passThrough)
        privateController.window?.close()
        controller.activate()
        let wheelView = try XCTUnwrap(controller.session.webView as? QuietWebView)
        let surface = controller.pageSurfaceView
        var time = ProcessInfo.processInfo.systemUptime
        @discardableResult
        func pageSample(_ phase: NSEvent.Phase, dx: CGFloat = 0,
                        command: Bool = false, momentum: NSEvent.Phase = []) throws -> NSEvent? {
            time += 0.1
            let location = surface.convert(NSPoint(x: surface.bounds.midX, y: surface.bounds.midY), to: nil)
            // Seed the window association through AppKit's public event constructor.
            let seed = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: location,
                modifierFlags: command ? .command : [], timestamp: time, windowNumber: browser.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            let wheel = try XCTUnwrap(seed.cgEvent)
            wheel.type = .scrollWheel
            let scrollPhase: CGScrollPhase? = switch phase {
            case .mayBegin: .mayBegin
            case .began: .began
            case .changed: .changed
            case .ended: .ended
            case .cancelled: .cancelled
            default: nil
            }
            let momentumPhase: CGMomentumScrollPhase = switch momentum {
            case .began: .begin
            case .changed: .continuous
            case .ended: .end
            default: .none
            }
            wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(scrollPhase?.rawValue ?? 0))
            wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase.rawValue))
            wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
            wheel.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))
            let screenLocation = browser.convertPoint(toScreen: location)
            let mainDisplayTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
            wheel.location = CGPoint(x: screenLocation.x, y: mainDisplayTop - screenLocation.y)
            // Keep the offscreen test window as the target even when other windows overlap it.
            wheel.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(browser.windowNumber))
            wheel.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                       value: Int64(browser.windowNumber))
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            if windowMonitor.isScrollMonitorInstalled {
                XCTAssertTrue(event.window === browser, "The scroll event must reach this window's monitor")
            }
            XCTAssertEqual(event.phase, phase)
            XCTAssertEqual(event.momentumPhase, momentum)
            XCTAssertEqual(event.scrollingDeltaX, dx, accuracy: 0.5)
            XCTAssertEqual(event.modifierFlags.contains(.command), command)
            XCTAssertTrue(event.hasPreciseScrollingDeltas)
            let delivered = windowMonitor.handle(event)
            if let delivered {
                XCTAssertTrue(delivered === event)
                wheelView.scrollWheel(with: delivered)
            }
            return delivered
        }
        let wheelCount = wheelView.wheelEvents
        XCTAssertNil(try pageSample(.mayBegin, command: true))
        XCTAssertNil(try pageSample(.began, dx: -10))
        XCTAssertNil(try pageSample(.changed, dx: -width * 0.3))
        XCTAssertNil(try pageSample(.ended))
        XCTAssertEqual(controller.spaceKey, .persisted(reading))
        for phase in [NSEvent.Phase.began, .changed, .ended] {
            XCTAssertNil(try pageSample([], dx: -width, momentum: phase))
        }
        XCTAssertEqual(wheelView.wheelEvents, wheelCount)
        for phase in [NSEvent.Phase.mayBegin, .began, .changed, .ended] {
            XCTAssertNotNil(try pageSample(phase, dx: -width * 0.3))
        }
        for phase in [NSEvent.Phase.began, .changed, .ended] {
            XCTAssertNotNil(try pageSample([], dx: -width, momentum: phase))
        }
        XCTAssertEqual(wheelView.wheelEvents, wheelCount + 7)
        XCTAssertEqual(controller.spaceKey, .persisted(reading))

        // Two fingers swipe the page; ⌘ and two fingers switch spaces with the sidebar hidden
        // too, hidden or in compact mode. The sidebar stays away
        // (2026-11-18: the old reveal), the card never moves and no event reaches the page.
        Motion.playsInTestHost = false
        controller.toggleSidebarCollapsed()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        Motion.playsInTestHost = true
        let surfaceLayer = try XCTUnwrap(surface.layer)
        let foldOverlay = try XCTUnwrap(controller.foldHost?.overlay)
        for compact in [false, true] {
            if compact {
                Motion.playsInTestHost = false
                controller.toggleSidebarCollapsed()
                controller.toggleCompactMode(nil)
                controller.window?.contentView?.layoutSubtreeIfNeeded()
                Motion.playsInTestHost = true
                XCTAssertEqual(controller.compactMode.state, .hidden)
            }
            XCTAssertTrue(foldOverlay.isHidden)
            // Reading → Personal, then back; ⌘ only at the start still owns the whole gesture.
            let dx = compact ? -width * 0.3 : width * 0.3
            let before = wheelView.wheelEvents
            XCTAssertNil(try pageSample(.began, command: true))
            XCTAssertNil(try pageSample(.changed, dx: dx))
            XCTAssertNil(try pageSample(.ended))
            XCTAssertEqual(controller.spaceKey, .persisted(compact ? reading : personal))
            XCTAssertEqual(wheelView.wheelEvents, before, "no event of a ⌘-swipe reaches the page")
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(foldOverlay.isHidden, "the sidebar stays away")
            XCTAssertNotEqual(controller.compactMode.state, .peeking)
            XCTAssertTrue(CATransform3DIsIdentity(surfaceLayer.transform))
            // Plain two fingers stay the page's back/forward swipe.
            XCTAssertNotNil(try pageSample(.began, dx: dx))
            XCTAssertNotNil(try pageSample(.ended))
            XCTAssertEqual(wheelView.wheelEvents, before + 2)
            XCTAssertEqual(controller.spaceKey, .persisted(compact ? reading : personal))
        }

        let monitorWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        monitorWindow.isReleasedWhenClosed = false
        var eligible = true
        var followed = SpaceSwipeGesture()
        var followResult: SpaceSwipeGesture.Result = .ignore
        var followResults: [SpaceSwipeGesture.Result] = []
        let monitor = SpaceSwipeMonitor(window: monitorWindow, windowEligible: { eligible },
                                        pointerInVisibleSidebar: { $0.x < 100 }, onSidebar: { $0 },
                                        onWindow: { phase, dx, dy, timestamp in
            followResult = followed.send(phase: phase, deltaX: dx, deltaY: dy,
                                         sidebarWidth: 280, timestamp: timestamp)
            followResults.append(followResult)
        })
        XCTAssertTrue(monitor.isScrollMonitorInstalled)
        XCTAssertEqual(monitor.route(phase: .mayBegin, momentumPhase: [], deltaX: 0, deltaY: 0,
                                     modifiers: .command, location: NSPoint(x: 200, y: 50),
                                     hasPreciseDeltas: true), .window)
        XCTAssertTrue(followResults.isEmpty, "mayBegin captures ownership without starting recognition")
        eligible = false
        XCTAssertEqual(monitor.route(phase: .began, momentumPhase: [], deltaX: -30, deltaY: 0,
                                     modifiers: [], location: NSPoint(x: 20, y: 50),
                                     hasPreciseDeltas: true), .window)
        monitor.route(phase: .changed, momentumPhase: [], deltaX: -10, deltaY: 0,
                      modifiers: [], location: NSPoint(x: 200, y: 50), hasPreciseDeltas: true)
        XCTAssertEqual(followResult.decision, .tracking(-40))
        monitor.route(phase: .cancelled, momentumPhase: [], deltaX: 0, deltaY: 0,
                      modifiers: [], location: .zero, hasPreciseDeltas: true)
        XCTAssertEqual(followResult.decision, .springBack)
        eligible = true

        // A zero-delta mayBegin must not turn a short swipe into a three-sample flick.
        let shortSwipe: [(NSEvent.Phase, SpaceSwipeGesture.Phase, CGFloat, TimeInterval)] = [
            (.began, .began, -12, 100.01),
            (.changed, .changed, -12, 100.02),
            (.changed, .changed, -12, 100.03),
            (.ended, .ended, 0, 100.04),
        ]
        var direct = SpaceSwipeGesture()
        let expectedResults = shortSwipe.map { _, phase, dx, timestamp in
            direct.send(phase: phase, deltaX: dx, deltaY: 0, sidebarWidth: 280, timestamp: timestamp)
        }
        XCTAssertEqual(expectedResults.last?.decision, .springBack)
        for includesMayBegin in [false, true] {
            followResults.removeAll()
            if includesMayBegin {
                XCTAssertEqual(monitor.route(phase: .mayBegin, momentumPhase: [], deltaX: 0, deltaY: 0,
                                             modifiers: .command, location: NSPoint(x: 200, y: 50),
                                             hasPreciseDeltas: true, timestamp: 100), .window)
                XCTAssertTrue(followResults.isEmpty)
            }
            for (phase, _, dx, timestamp) in shortSwipe {
                XCTAssertEqual(monitor.route(phase: phase, momentumPhase: [], deltaX: dx, deltaY: 0,
                                             modifiers: phase == .began ? .command : [],
                                             location: NSPoint(x: 200, y: 50), hasPreciseDeltas: true,
                                             timestamp: timestamp), .window)
            }
            XCTAssertEqual(followResults, expectedResults, "mayBegin: \(includesMayBegin)")
            XCTAssertEqual(followResult.decision, .springBack)
            XCTAssertEqual(monitor.route(phase: [], momentumPhase: [], deltaX: 0, deltaY: -20,
                                         modifiers: [], location: NSPoint(x: 200, y: 50),
                                         hasPreciseDeltas: true, timestamp: 100.05), .passThrough,
                           "A precise phase-less event after finger-up must not be swallowed")
            XCTAssertEqual(followResults, expectedResults, "The independent event must not reach the swipe recognizer")
            for momentumPhase in [NSEvent.Phase.began, .changed, .ended] {
                XCTAssertEqual(monitor.route(phase: [], momentumPhase: momentumPhase, deltaX: -20, deltaY: 0,
                                             modifiers: [], location: NSPoint(x: 200, y: 50),
                                             hasPreciseDeltas: true, timestamp: 100.06), .window,
                               "Explicit momentum retains the captured owner after an independent event")
            }
        }
        monitor.route(phase: .began, momentumPhase: [], deltaX: -20, deltaY: 0,
                      modifiers: .command, location: .zero, hasPreciseDeltas: true)
        XCTAssertEqual(followResult.decision, .tracking(-20))
        monitorWindow.close()
        XCTAssertFalse(monitor.isScrollMonitorInstalled)
        monitor.shutdown()
        XCTAssertFalse(monitor.isScrollMonitorInstalled)
        XCTAssertTrue(controller.isScrollMonitorInstalled)
        try pageSample(.began, command: true)
        try pageSample(.changed, dx: -width * 0.3)
        try pageSample(.ended)
        controller.window?.close()
        await pump(2)
        XCTAssertFalse(controller.isScrollMonitorInstalled)
        controller.shutdownSidebar()
        XCTAssertFalse(controller.isScrollMonitorInstalled)
        XCTAssertEqual(Motion.current(surfaceLayer, "transform.translation.x"), 0, accuracy: 0.5)
        XCTAssertNotNil(try pageSample(.ended, command: true))
        XCTAssertEqual(controller.spaceKey, .persisted(reading))
    }

    /// mac-sessions D2 through the window's own key handling (Rain-first, before the page):
    /// ⌘P lists the sessions with their tabs, a search and Return shows that session, ⌘P
    /// again closes; ⇧⌘P lists commands that can run now and runs the chosen one against
    /// this window.
    func testPalettesFindSessionsAndRunCommandsByKey() async throws {
        let readingID = UUID()
        let workspace = track(BrowserWorkspace(sessionFactory: quietFactory,
            spaceLibrary: LibrarySpaceCatalog(
                profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
                groups: [BrowserTabGroup(id: readingID, profileID: BrowserProfile.personalID, name: "Reading")],
                appearances: [SpaceAppearance(groupID: readingID, symbol: "book.fill", color: "orange")]),
            sidebarWidths: makeWidths()))
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let reading = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: readingID)
        let personalTab = UUID(), firstID = UUID(), secondID = UUID()
        try workspace.restore(snapshot: try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [
                try spaceState(space: personal, tabs: [(personalTab, fixture(0))], selected: personalTab),
                try spaceState(space: reading, tabs: [(firstID, fixture(1)), (secondID, fixture(2))], selected: firstID),
            ],
            essentials: []))
        let controller = try XCTUnwrap(workspace.controllers.first)
        place(controller)
        let window = try XCTUnwrap(controller.window)
        if let page = controller.session.webView { window.makeFirstResponder(page) }
        func key(_ characters: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 35))
        }
        let palette = PalettePanelController.shared
        defer { palette.close(refocus: false) }

        XCTAssertTrue(window.performKeyEquivalent(with: try key("p", .command)), "⌘P belongs to Rain, not the page")
        XCTAssertEqual(palette.shownKind, .sessionsAndTabs)
        let sections = palette.state.sections
        XCTAssertEqual(sections.count, 2)
        XCTAssertEqual(sections.last?.title, "Reading")
        XCTAssertEqual(sections.last?.items.count, 3, "the session and its two tabs")
        palette.state.query = "reading"
        guard case let .session(found)? = palette.state.selectedItem else { return XCTFail("Reading is selected") }
        XCTAssertEqual(found.name, "Reading")
        palette.choose(try XCTUnwrap(palette.state.selectedItem))
        XCTAssertFalse(palette.isShown)
        XCTAssertEqual(controller.spaceKey, .persisted(reading), "Return shows that session")

        XCTAssertTrue(window.performKeyEquivalent(with: try key("p", .command)))
        XCTAssertTrue(palette.isShown)
        let panel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? PalettePanel }.first)
        XCTAssertTrue(panel.performKeyEquivalent(with: try key("p", .command)), "⌘P again closes")
        XCTAssertFalse(palette.isShown)

        // ⌘P, then ⇧⌘P inside it: the Command Palette, with its commands found afresh.
        XCTAssertTrue(window.performKeyEquivalent(with: try key("p", .command)))
        let switching = try XCTUnwrap(window.childWindows?.compactMap { $0 as? PalettePanel }.first)
        XCTAssertTrue(switching.performKeyEquivalent(with: try key("P", [.command, .shift])))
        XCTAssertEqual(palette.shownKind, .commands)
        XCTAssertFalse(palette.state.commands.isEmpty, "the switched palette has its commands")
        let commandsPanel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? PalettePanel }.first)
        XCTAssertFalse(palette.handleSurfaceKey(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .option, timestamp: 0, windowNumber: commandsPanel.windowNumber, context: nil,
            characters: "\u{2020}", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17))),
            "⇧⌘P has no scopes: ⌥T is left to type")
        XCTAssertFalse(palette.state.items.contains { if case let .command(c) = $0 { return c.title.hasSuffix("Unsplit") }; return false },
                       "a command that can't run now isn't listed")
        XCTAssertTrue(palette.state.items.contains { if case let .command(c) = $0 { return c.title == "Split ▸ Side by Side" }; return false },
                      "a submenu's commands read with its name")
        palette.state.query = "side by side"
        guard case let .command(command)? = palette.state.selectedItem else { return XCTFail("a command is selected") }
        XCTAssertEqual(command.title, "Split ▸ Side by Side")
        palette.choose(.command(command))
        XCTAssertEqual(controller.currentSplit?.tabIDs, [firstID, secondID], "it ran against this window")

        // The panel's own keys, as real key events: typing searches; ⌥T, ⌥A and ⌥S pick a
        // scope before the field types (mac-controls), ⇥ and ⇧⇥ step through them; ↓ and ↑
        // move, Return opens; Escape clears the search, then closes.
        controller.unsplit(nil)
        try workspace.selectTab(personalTab)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("p", .command)))
        let keyPanel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? PalettePanel }.first)
        func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], base: String? = nil,
                   to panel: PalettePanel? = nil) throws {
            let target = panel ?? keyPanel
            target.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: target.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: base ?? characters, isARepeat: false, keyCode: code)))
        }
        for _ in 0..<20 where !(keyPanel.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(keyPanel.firstResponder is NSTextView, "the search field has the keyboard")
        for (character, code) in [("r", UInt16(15)), ("e", 14), ("a", 0)] { try press(character, code) }
        for _ in 0..<20 where palette.state.query != "rea" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(palette.state.query, "rea")
        try press("\u{2020}", 17, .option, base: "t")
        XCTAssertEqual(palette.state.scope, .tabs)
        XCTAssertEqual(palette.searchField?.stringValue, "rea", "⌥T typed nothing")
        try press("\u{19}", 48, .shift, base: "\u{19}")
        XCTAssertEqual(palette.state.scope, .sessions, "⇧⇥ steps back")
        try press("\u{e5}", 0, .option, base: "a")
        XCTAssertEqual(palette.state.scope, .all)
        try press("\t", 48)
        XCTAssertEqual(palette.state.scope, .sessions)
        try press(String(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!), 125)
        try press(String(UnicodeScalar(UInt16(NSUpArrowFunctionKey))!), 126)
        guard case .session? = palette.state.selectedItem else { return XCTFail("Reading stays selected") }
        try press("\r", 36)
        for _ in 0..<20 where palette.isShown { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(palette.isShown)
        XCTAssertEqual(controller.spaceKey, .persisted(reading))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("p", .command)))
        let escapePanel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? PalettePanel }.first)
        for _ in 0..<20 where !(escapePanel.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(20)) }
        try press("x", 7, to: escapePanel)
        for _ in 0..<20 where palette.state.query != "x" { try await Task.sleep(for: .milliseconds(20)) }
        try press("\u{1b}", 53, to: escapePanel)
        XCTAssertTrue(palette.isShown, "Escape clears the search first")
        XCTAssertEqual(palette.state.query, "")
        XCTAssertEqual(palette.searchField?.stringValue, "")
        try press("\u{1b}", 53, to: escapePanel)
        for _ in 0..<20 where palette.isShown { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(palette.isShown, "then Escape closes")
    }

    /// mac-sessions D3, mac-tab-selection: in the overview, selected tabs (⌘-click) become a new
    /// session in the overview's order, out of the session they came from, and the window shows
    /// it; Escape steps back from naming, then clears the selection; Move to Session sends
    /// selected tabs to another session while the window stays.
    func testOverviewSelectsTabsIntoANewSessionAndMovesThem() async throws {
        let library = BrowserLibraryController(fileURL: try makeDatabase("session-from-tabs"))
        await library.start()
        let workspace = track(BrowserWorkspace(library: library, sessionFactory: quietFactory, sidebarWidths: makeWidths()))
        let window = try workspace.newWindow()
        place(window)
        var tabs = [window.session]
        for _ in 0..<3 { tabs.append(try workspace.newTab(from: window).session) }
        let ids = tabs.map(\.id)
        let source = try XCTUnwrap(window.spaceKey)
        window.showTabs(nil)
        let overview = window.tabOverview
        XCTAssertTrue(overview.isPresented)
        XCTAssertFalse(overview.actionBar.isHidden, "nothing selected: the bar offers Select All")
        XCTAssertEqual(overview.actionBar.mode, .idle)
        for index in [1, 3, 2] { overview.clickCard(ids[index], modifiers: .command) }
        XCTAssertEqual(overview.selectedIDs, [ids[1], ids[2], ids[3]])
        XCTAssertFalse(overview.actionBar.isHidden)
        XCTAssertEqual(overview.actionBar.mode, .many, "a selection turns the bar into its actions")
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.window?.windowNumber ?? 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        overview.actionBar.beginNaming()
        XCTAssertTrue(overview.handleKey(escape))
        XCTAssertFalse(overview.actionBar.isNaming, "Escape leaves the name field first")
        XCTAssertEqual(overview.selectedIDs.count, 3)
        XCTAssertTrue(overview.handleKey(escape))
        XCTAssertTrue(overview.selectedIDs.isEmpty, "then clears the selection")
        XCTAssertTrue(overview.isPresented)
        XCTAssertEqual(overview.actionBar.mode, .idle, "and the bar is idle again")
        // A search with nothing selectable hides the bar; clearing it brings the bar back, and
        // its Select All selects.
        overview.setQuery("no tab is called this")
        for _ in 0..<50 where !overview.actionBar.isHidden { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(overview.actionBar.isHidden, "nothing selectable shown: no bar")
        overview.setQuery("")
        XCTAssertFalse(overview.actionBar.isHidden)
        func subview(_ id: String, in root: NSView) -> NSView? {
            root.accessibilityIdentifier() == id ? root : root.subviews.lazy.compactMap { subview(id, in: $0) }.first
        }
        try XCTUnwrap(subview("tabOverview.actionBar.selectAll", in: overview.actionBar) as? NSButton).performClick(nil)
        XCTAssertEqual(overview.selectedIDs.count, ids.count, "the bar's Select All selects every tab shown")
        XCTAssertEqual(overview.actionBar.mode, .many)
        XCTAssertTrue(overview.handleKey(escape))
        XCTAssertEqual(MenuShortcut.tooltip("Find Next", identifier: "edit.findNext"), "Find Next (⌘G)",
                       "tooltips read their keys from the menus")
        // Icon buttons (mac-controls slice 2) name the key of the menu command they send, and the
        // sidebar's + menu shows its commands' keys.
        let content = try XCTUnwrap(window.window?.contentView)
        XCTAssertEqual(try XCTUnwrap(subview("toolbar.back", in: window.sidebarWindowControls) as? NSButton).toolTip, "Back (⌘[)")
        let footer = try XCTUnwrap(subview("sidebarFooter", in: content) as? SidebarFooterView)
        let create = footer.makeCreateMenu().items
        func keys(_ title: String) throws -> String {
            let item = try XCTUnwrap(create.first { $0.title == title })
            return ShortcutCatalog.glyphs(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask).joined()
        }
        XCTAssertEqual(try keys("New Tab"), "⌘T")
        XCTAssertEqual(try keys("New Session"), "⌃⌘N")
        // A tooltip a site sets itself survives the pointer (it was cleared on first hover).
        func chevron(in root: NSView) -> NSButton? {
            if let button = root as? NSButton, button.identifier?.rawValue == "spaceHeader.menu" { return button }
            return root.subviews.lazy.compactMap { chevron(in: $0) }.first
        }
        let sessionMenu = try XCTUnwrap(chevron(in: content))
        if let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
            sessionMenu.mouseEntered(with: event)
        }
        XCTAssertEqual(sessionMenu.toolTip, "Session Menu")

        // From the keyboard (mac-controls D6, mac-tab-selection D4): the arrows select, ⇧-arrows
        // extend, Space adds or removes the focus card; ⌥-keys are taken before Search Tabs, so
        // it types nothing, but only while their action applies (with nothing selected ⌥S types
        // "ß", with nowhere to move ⌥M types); on a Cyrillic layout ⌥S matches by the key's
        // position; a field outside the overview keeps its keys.
        func option(_ base: String, _ code: UInt16, flags: NSEvent.ModifierFlags = .option,
                    held: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.window?.windowNumber ?? 0, context: nil, characters: "\u{df}",
                charactersIgnoringModifiers: base, isARepeat: held, keyCode: code))
        }
        func highlight(_ id: UUID) throws {
            let target = try XCTUnwrap(overview.cards.firstIndex { $0.item?.id == id })
            while overview.highlightedIndex != target {
                let right = target > overview.highlightedIndex
                let arrow = String(UnicodeScalar(UInt16(right ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey))!)
                XCTAssertTrue(overview.handleKey(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: arrow,
                    charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: right ? 124 : 123))))
            }
        }
        XCTAssertFalse(SurfaceKeys.newSession.matches(try option("s", 1, flags: [.option, .shift])), "⇧⌥S isn't ⌥S")
        XCTAssertFalse(SurfaceKeys.newSession.matches(try option("o", 1)), "a Latin layout matches the letter, not the position")
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        let searchWindow = try XCTUnwrap(window.window)
        searchWindow.makeFirstResponder(overview.search)
        XCTAssertFalse(overview.handleKey(try option("s", 1)), "nothing selected: ⌥S is Search Tabs' to type")
        XCTAssertFalse(overview.handleKey(space), "Space types while Search Tabs is being edited")
        XCTAssertFalse(overview.handleKey(try option("p", 35)), "⌥P is no longer claimed")
        let elsewhere = NSTextField()
        searchWindow.contentView?.addSubview(elsewhere)
        searchWindow.makeFirstResponder(elsewhere)
        XCTAssertFalse(overview.handleKey(try option("a", 0)), "a field outside the overview keeps ⌥A")
        elsewhere.removeFromSuperview()
        searchWindow.makeFirstResponder(nil)
        try highlight(ids[1])
        XCTAssertEqual(overview.selectedIDs, [ids[1]], "an arrow selects the card it lands on")
        let shiftRight = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124))
        XCTAssertTrue(overview.handleKey(shiftRight))
        XCTAssertTrue(overview.handleKey(shiftRight))
        XCTAssertEqual(overview.selectedIDs, [ids[1], ids[2], ids[3]], "⇧-arrows extend from the anchor")
        XCTAssertTrue(overview.handleKey(space))
        XCTAssertEqual(overview.selectedIDs, [ids[1], ids[2]], "Space takes the focus card out")
        XCTAssertTrue(overview.handleKey(space))
        XCTAssertEqual(overview.selectedIDs, [ids[1], ids[2], ids[3]], "and puts it back")
        searchWindow.makeFirstResponder(overview.search)
        XCTAssertTrue(overview.handleKey(try option("a", 0)), "⌥A selects all while Search Tabs is being edited")
        XCTAssertEqual(overview.selectedIDs, ids, "every card shown")
        searchWindow.makeFirstResponder(overview.search)
        overview.clickCard(ids[0], modifiers: .command)
        searchWindow.makeFirstResponder(overview.search)
        XCTAssertEqual(overview.selectedIDs, [ids[1], ids[2], ids[3]])
        XCTAssertFalse(overview.actionBar.canMove)
        XCTAssertFalse(overview.handleKey(try option("m", 46)), "nowhere to move: ⌥M is left to type")
        overview.search.stringValue = "ab"
        searchWindow.sendEvent(try option("\u{44b}", 1))
        XCTAssertTrue(overview.actionBar.isNaming, "a Cyrillic ⌥S names the new session")
        XCTAssertEqual(overview.search.stringValue, "ab", "Search Tabs typed nothing")
        XCTAssertTrue(overview.handleKey(escape))
        XCTAssertFalse(overview.actionBar.isNaming)
        let editor = try XCTUnwrap(overview.search.currentEditor())
        XCTAssertTrue(searchWindow.firstResponder === editor, "the keyboard is back in Search Tabs")
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 0), "with the caret after the query, not selecting it")
        overview.actionBar.beginNaming()
        overview.actionBar.submit(name: "Work")
        for _ in 0..<200 where window.spaceKey == source { try await Task.sleep(for: .milliseconds(20)) }
        let work = try XCTUnwrap(window.spaceKey)
        XCTAssertNotEqual(work, source)
        XCTAssertEqual(window.sidebarModel.spaceName, "Work")
        XCTAssertEqual(window.spaceTabRows.map(\.id), [ids[1], ids[2], ids[3]], "the selected tabs, in the overview's order")
        XCTAssertEqual(workspace.catalogForTesting.space(source)?.tabs.map(\.id), [ids[0]], "they left the session they came from")

        // An essential can't be selected; a split's card moves all its panes.
        let essential = try workspace.addEssential(fromFavorite: try XCTUnwrap(URL(string: "https://essential.example/")), in: window)
        window.showTabs(nil)
        overview.clickCard(essential.id, modifiers: .command)
        XCTAssertTrue(overview.selectedIDs.isEmpty, "essentials belong to no session")
        XCTAssertTrue(overview.handleKey(try option("a", 0)))
        XCTAssertFalse(overview.selectedIDs.isEmpty)
        XCTAssertFalse(overview.selectedIDs.contains(essential.id), "⌥A leaves the essentials out")
        let picked = overview.selectedIDs
        XCTAssertTrue(overview.handleKey(try option("a", 0, held: true)), "a held ⌥A doesn't type \"å\" once all are selected")
        XCTAssertEqual(overview.selectedIDs, picked)
        overview.dismiss()

        // Move to Session: a split's card goes back with both its panes.
        try workspace.selectTab(ids[3])
        let pair = NSMenuItem(title: "Split 2 Tabs", action: #selector(BrowserWindowController.splitSelectedTabs(_:)), keyEquivalent: "")
        pair.representedObject = [ids[3], ids[2]]
        window.splitSelectedTabs(pair)
        XCTAssertEqual(window.currentSplit?.tabIDs, [ids[3], ids[2]])
        window.showTabs(nil)
        overview.clickCard(ids[3])
        let choices = try XCTUnwrap(overview.sessionChoices?())
        XCTAssertEqual(choices.first { $0.isCurrent }?.key, work, "the menu lists the current session, marked")
        XCTAssertTrue(choices.contains { $0.key == source && !$0.isCurrent })
        overview.onMoveToSession?(overview.selectedIDs, source)
        XCTAssertEqual(window.spaceKey, work, "the window stays on its session")
        XCTAssertTrue(window.toast.message.hasPrefix("Moved 2 tabs to "), window.toast.message)
        XCTAssertEqual(workspace.catalogForTesting.space(source)?.tabs.map(\.id), [ids[0], ids[3], ids[2]])
        XCTAssertEqual(workspace.catalogForTesting.space(work)?.tabs.map(\.id), [ids[1]])
    }

    /// mac-session-identity: a session's identity reaches its existing and new tabs (the
    /// loaded web view's user agent), follows a tab moved out, is saved for the session, and
    /// a custom string is checked.
    func testIdentifyAsAppliesToTheSessionsTabsAndPersists() async throws {
        let readingID = UUID()
        let widths = makeWidths()
        let workspace = track(BrowserWorkspace(sessionFactory: quietFactory,
            spaceLibrary: LibrarySpaceCatalog(
                profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
                groups: [BrowserTabGroup(id: readingID, profileID: BrowserProfile.personalID, name: "Reading")],
                appearances: [SpaceAppearance(groupID: readingID, symbol: "book.fill", color: "orange")]),
            sidebarWidths: widths))
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let reading = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: readingID)
        let personalTab = UUID(), firstID = UUID(), secondID = UUID()
        try workspace.restore(snapshot: try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: reading)],
            spaces: [
                try spaceState(space: personal, tabs: [(personalTab, fixture(0))], selected: personalTab),
                try spaceState(space: reading, tabs: [(firstID, fixture(1)), (secondID, fixture(2))], selected: firstID),
            ],
            essentials: []))
        let controller = try XCTUnwrap(workspace.controllers.first)
        place(controller)
        let chrome = SessionIdentity.Preset.chromeWindows.userAgent
        let loaded = try XCTUnwrap(workspace.sessionForTabID(firstID))
        XCTAssertNotNil(loaded.webView, "the selected tab is loaded")
        XCTAssertNil(loaded.webView?.customUserAgent.nilIfEmpty, "Rain's own by default")

        workspace.setIdentity(.preset(.chromeWindows), for: .persisted(reading))
        XCTAssertEqual(loaded.webView?.customUserAgent, chrome, "the loaded tab sends it now")
        XCTAssertEqual(workspace.sessionForTabID(secondID)?.userAgentOverride, chrome, "an unloaded tab takes it when it loads")
        XCTAssertNil(workspace.sessionForTabID(personalTab)?.userAgentOverride, "other sessions keep theirs")
        let added = try workspace.newTab(from: controller).session
        XCTAssertEqual(added.userAgentOverride, chrome, "a new tab in the session")
        let moved = try workspace.moveTab(added.id, to: .persisted(personal))
        XCTAssertNil(moved.userAgentOverride, "a tab moved out takes its new session's identity")

        XCTAssertEqual(SessionIdentityStore(defaults: widths.defaults).identity(for: .persisted(reading)), .preset(.chromeWindows),
                       "saved for the session")
        XCTAssertNil(SessionIdentity.custom(validating: "bad\u{7}agent"))
        XCTAssertNil(SessionIdentity.custom(validating: "   "))
        XCTAssertEqual(SessionIdentity.custom(validating: "  Agent/1.0 ")?.userAgent, "Agent/1.0")
        workspace.setIdentity(.rain, for: .persisted(reading))
        XCTAssertNil(loaded.webView?.customUserAgent.nilIfEmpty)
        XCTAssertEqual(SessionIdentityStore(defaults: widths.defaults).identity(for: .persisted(reading)), .rain)
    }

    func testInlineNewSpaceReturnCreatesAndEscapeCancels() async throws {
        let database = try makeDatabase("inline-space")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: quietFactory,
            sidebarWidths: makeWidths()
        ))
        let window = try workspace.newWindow()
        place(window)
        window.resizeSidebar(to: 280)
        let browser = try XCTUnwrap(window.window)
        browser.layoutIfNeeded()
        browser.contentView?.layoutSubtreeIfNeeded()
        let before = try XCTUnwrap(window.spaceKey)
        let dotsBefore = spaceDotCount(in: browser)

        try await openNewSpaceFromFooter(in: browser)
        XCTAssertNil(browser.attachedSheet)
        browser.contentView?.layoutSubtreeIfNeeded()
        let escaping = try XCTUnwrap(findIdentifier("newSpace.name", in: browser.contentView) as? NSTextField)
        XCTAssertEqual(escaping.placeholderString, "Session name")
        XCTAssertEqual(escaping.stringValue, "")
        let profile = findIdentifier("newSpace.profile", in: browser.contentView)
        XCTAssertNotEqual(profile?.isHiddenOrHasHiddenAncestor, false)
        try await enterText("Nope", in: escaping, window: browser)
        XCTAssertEqual(escaping.currentEditor()?.string, "Nope")
        sendKey("\u{1b}", keyCode: 53, to: browser)
        XCTAssertEqual(window.spaceKey, before)
        XCTAssertFalse(window.sidebarModel.spaces.contains { $0.name == "Nope" })
        try await waitUntil { self.newSpaceIsHidden(in: browser) }
        XCTAssertEqual(spaceDotCount(in: browser), dotsBefore)

        try await openNewSpaceFromFooter(in: browser)
        browser.contentView?.layoutSubtreeIfNeeded()
        let name = try XCTUnwrap(findIdentifier("newSpace.name", in: browser.contentView) as? NSTextField)
        try await enterText("Atlas", in: name, window: browser)
        XCTAssertEqual(name.currentEditor()?.string, "Atlas")
        let orange = try XCTUnwrap(findIdentifier("space.color.orange", in: browser.contentView) as? NSButton)
        orange.performClick(nil)
        // The page's actions show their keys (`mac-controls` D6h). At the narrowest sidebar there's
        // no room for both caps: the pair drops them together, so neither title is cut.
        let cancel = try XCTUnwrap(findIdentifier("newSpace.cancel", in: browser.contentView) as? ChromeBarButton)
        let create = try XCTUnwrap(findIdentifier("newSpace.create", in: browser.contentView) as? ChromeBarButton)
        browser.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(create.isShowingKey && cancel.isShowingKey, "\(cancel.frame) \(create.frame)")
        window.resizeSidebar(to: SidebarWidthPolicy.minimumExpanded)
        browser.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(create.isShowingKey || cancel.isShowingKey)
        for button in [cancel, create] {
            XCTAssertGreaterThanOrEqual(button.frame.width, button.intrinsicContentSize.width - 0.5,
                                        "\(button.title) is cut: \(button.frame)")
        }
        // Return acts from anywhere on the page, as Create's cap says: here from a colour swatch.
        XCTAssertTrue(browser.makeFirstResponder(orange))
        sendKey("\r", keyCode: 36, to: browser)
        try await waitUntil("Return to create Atlas and close the New Space page", diagnosis: {
            "space=\(window.sidebarModel.spaceName) spaces=\(window.sidebarModel.spaces.map(\.name)) "
                + "pageHidden=\(self.newSpaceIsHidden(in: browser)) createEnabled=\(create.isEnabled) "
                + "firstResponder=\(String(describing: browser.firstResponder)) key=\(browser.isKeyWindow)"
        }) {
            window.sidebarModel.spaceName == "Atlas" && self.newSpaceIsHidden(in: browser)
        }
        XCTAssertEqual(window.sidebarModel.spaceColorName, "orange")
        XCTAssertEqual(window.sidebarModel.spaces.filter(\.isCurrent).map(\.name), ["Atlas"])
        XCTAssertTrue(window.sidebarModel.normal.contains { $0.isStartPage })
        XCTAssertEqual(spaceDotCount(in: browser), dotsBefore + 1)
        XCTAssertNotNil(findIdentifier("space.Atlas", in: browser.contentView))
        await pump(3)
        XCTAssertTrue(window.commandBarFieldIsFocused)
        XCTAssertNil(browser.attachedSheet)

        try await checkNewSpaceMenuEntryPoint()
    }

    func testChoosingAnOccupiedSpaceBringsThatWindowForward() async throws {
        let readingID = UUID()
        let workspace = track(makeCatalogWorkspace(groups: [
            BrowserTabGroup(id: readingID, profileID: BrowserProfile.personalID, name: "Reading"),
        ]))
        let owner = try workspace.newWindow()
        let reading = SpaceKey.persisted(.named(profileID: BrowserProfile.personalID, groupID: readingID))
        try workspace.show(space: reading, in: owner)
        let caller = try workspace.newWindow()
        let callerSpace = try XCTUnwrap(caller.spaceKey)
        XCTAssertEqual(owner.spaceKey, reading)
        XCTAssertNotEqual(callerSpace, reading)
        AppActivation.activate()
        try workspace.show(space: reading, in: caller)
        XCTAssertEqual(caller.spaceKey, callerSpace)
        XCTAssertEqual(owner.spaceKey, reading)
        XCTAssertEqual(NSApp.orderedWindows.first, owner.window)
        if NSApp.isActive {
            XCTAssertEqual(owner.window?.isKeyWindow, true)
        }
    }

    func testDeletingProfileBlocksNewTabAndAddressSubmit() async throws {
        let database = try makeDatabase("deleting")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: quietFactory,
            sidebarWidths: makeWidths()
        ))
        let profile = try await workspace.createProfile(name: "Work", symbol: "briefcase.fill", color: "green")
        stores.append(profile.id)

        let other = try await workspace.createProfile(name: "Other", symbol: "folder.fill", color: "orange")
        stores.append(other.id)
        let otherStore = ProfileDataStores.websiteDataStore(for: other.id)
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "example.org", .path: "/", .name: "kept", .value: other.id.uuidString, .secure: "TRUE"
        ]))
        await otherStore.httpCookieStore.setCookie(cookie)
        defer { withExtendedLifetime(otherStore) {} }
        do {
            try await workspace.deleteProfile(id: BrowserProfile.personalID)
            XCTFail("Personal cannot be deleted")
        } catch let error as SpaceCatalogError {
            XCTAssertEqual(error, .personalProfileProtected)
        }
        let privateWorkspace = track(BrowserWorkspace(mode: .privateBrowsing, sidebarWidths: makeWidths()))
        workspace.attachCommandPeer(privateWorkspace)
        let personalID = BrowserProfile.personalID
        // newWindow opens the next unshown space of the key window's profile.
        // Park Personal on a named space so a second window can take Personal's default,
        // then move that window onto Work.
        let personalWindow = try workspace.newWindow()
        try await workspace.createSpace(
            name: "Shelf",
            profileID: personalID,
            symbol: "tray.fill",
            color: "blue",
            in: personalWindow
        )
        let window = try workspace.newWindow()
        let work = SpaceKey.persisted(.default(profileID: profile.id))
        try workspace.show(space: work, in: window)
        let kept = try workspace.newTab(from: window).session.id
        let closed = try workspace.newTab(from: window).session.id
        try workspace.closeTab(closed)
        let personalTab = try workspace.newTab(from: personalWindow).session.id
        XCTAssertTrue(workspace.canReopenClosedTab)

        let profiles = ProfilesWindowController(profiles: workspace.profileList())
        defer { profiles.close() }
        let profilesWindow = try XCTUnwrap(profiles.window)
        profilesWindow.setFrame(NSRect(x: -5200, y: -5200, width: 480, height: 360), display: true)
        profilesWindow.orderFront(nil)
        profilesWindow.ignoresMouseEvents = false
        let table = try XCTUnwrap(findIdentifier("profiles.table", in: profilesWindow.contentView) as? NSTableView)
        profilesWindow.layoutIfNeeded()
        profilesWindow.contentView?.layoutSubtreeIfNeeded()
        for row in 0..<table.numberOfRows {
            _ = table.rowView(atRow: row, makeIfNecessary: true)
        }
        table.layoutSubtreeIfNeeded()
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: profilesWindow, name: "profiles-window", appearance: .aqua))
        let delete = try XCTUnwrap(findIdentifier("profiles.delete", in: profilesWindow.contentView) as? NSButton)
        let progress = try XCTUnwrap(findIdentifier("profiles.progress", in: profilesWindow.contentView) as? NSProgressIndicator)
        XCTAssertFalse(delete.isEnabled)
        let workRow = try XCTUnwrap(workspace.profileList().firstIndex { $0.id == profile.id })
        table.selectRowIndexes(IndexSet(integer: workRow), byExtendingSelection: false)
        XCTAssertTrue(delete.isEnabled)
        workspace.onProfileDeletionActivity = { profiles.setDeletionRunning($0) }
        place(window)
        // Deletion covers the key browser, not whichever browser was last created.
        // Profiles and the folded Personal-window setup changed that origin.
        WindowOrdering.makeKeyAndOrderFront(window.window)
        XCTAssertTrue(workspace.keyController === window)
        window.window?.ignoresMouseEvents = false
        workspace.commandsSuspended = true
        XCTAssertNil(window.window?.attachedSheet)
        XCTAssertEqual(window.window?.ignoresMouseEvents, false)
        workspace.commandsSuspended = false
        // Hold the deletion at its writable check; the store is removed after the rows, so the removal hook can't hold it open any more.
        var holds = 0
        var removals = 0
        let gate = DeletionGate()
        workspace.profileWritableValidation = {
            holds += 1
            await gate.enter()
        }
        workspace.websiteDataRemoval = { _ in removals += 1 }
        let task = Task { @MainActor in
            try await workspace.deleteProfile(id: profile.id)
        }
        await gate.waitUntilEntered()
        defer { gate.open() }
        XCTAssertEqual(holds, 1)
        XCTAssertTrue(privateWorkspace.commandsSuspended)
        XCTAssertFalse(delete.isEnabled)
        XCTAssertFalse(progress.isHidden)
        let profilesSheet = try XCTUnwrap(profilesWindow.attachedSheet)
        XCTAssertEqual(profilesSheet.identifier, ProfileDeletionSheet.identifier)
        XCTAssertFalse(profilesWindow.ignoresMouseEvents)
        let sheet = try XCTUnwrap(window.window?.attachedSheet)
        XCTAssertEqual(sheet.identifier, ProfileDeletionSheet.identifier)
        XCTAssertEqual((findIdentifier("profileDeletion.label", in: sheet.contentView) as? NSTextField)?.stringValue, "Deleting profile…")
        XCTAssertEqual(window.window?.ignoresMouseEvents, false)
        do {
            try await workspace.deleteProfile(id: other.id)
            XCTFail("second deletion must not start another removal")
        } catch let error as WorkspaceError {
            XCTAssertEqual(error, .profileDeleting)
        }
        XCTAssertEqual(holds, 1)
        for operation: () throws -> Void in [
            { _ = try workspace.newWindow() },
            { _ = try privateWorkspace.newWindow() },
            { try workspace.closeTab(kept) },
            { try workspace.selectTab(kept) },
            { try workspace.closeUnpinned(in: window) }
        ] {
            XCTAssertThrowsError(try operation()) { XCTAssertEqual($0 as? WorkspaceError, .suspended) }
        }
        window.onCloseUnpinned?(window)
        XCTAssertNil(window.session.runtime)
        XCTAssertTrue(workspace.profileIsDeleting(profile.id))
        XCTAssertTrue(workspace.commandsSuspended)
        XCTAssertFalse(workspace.allowsShowing(work))
        XCTAssertFalse(workspace.allowsShowing(window.spaceKey))
        let personal = SpaceKey.persisted(.default(profileID: BrowserProfile.personalID))
        XCTAssertFalse(workspace.allowsShowing(personal))
        let before = try workspace.captureSnapshot().spaces.flatMap { $0.tabs.map(\.id) }

        do {
            _ = try workspace.newTab(from: window)
            XCTFail("⌘T should create nothing while the profile is deleting")
        } catch let error as WorkspaceError {
            XCTAssertEqual(error, .suspended)
        }
        do {
            _ = try workspace.reopenClosedTab()
            XCTFail("reopen should keep the record while the profile is deleting")
        } catch let error as WorkspaceError {
            XCTAssertEqual(error, .suspended)
        }
        XCTAssertFalse(workspace.canReopenClosedTab)
        window.session.addressText = "https://during-delete.example.invalid/"
        window.submitAddress()
        XCTAssertNil(window.session.webView)
        let after = try workspace.captureSnapshot().spaces.flatMap { $0.tabs.map(\.id) }
        XCTAssertEqual(after, before)
        do {
            _ = try workspace.moveTab(kept, to: personal)
            XCTFail("moving out of a deleting profile should be refused")
        } catch let error as WorkspaceError {
            XCTAssertEqual(error, .suspended)
        }
        do {
            _ = try workspace.moveTab(personalTab, to: work)
            XCTFail("moving into a deleting profile should be refused")
        } catch let error as WorkspaceError {
            XCTAssertEqual(error, .suspended)
        }
        do {
            try await workspace.createSpace(
                name: "Nope",
                profileID: profile.id,
                symbol: "star.fill",
                color: "blue",
                in: window
            )
            XCTFail("creating a space in a deleting profile should be refused")
        } catch let error as WorkspaceError {
            XCTAssertEqual(error, .suspended)
        }

        gate.open()
        try await task.value
        await workspace.storeRemovalForTesting(profile.id)
        XCTAssertEqual(removals, 1)
        XCTAssertFalse(PendingProfileStoreRemovals.ids.contains(profile.id))
        XCTAssertFalse(workspace.profileIsDeleting(profile.id))
        XCTAssertFalse(workspace.commandsSuspended)
        XCTAssertNil(workspace.orderedSpaces().first { $0.profileID == profile.id })
        XCTAssertFalse(workspace.canReopenClosedTab)

        XCTAssertFalse(privateWorkspace.commandsSuspended)
        XCTAssertEqual(window.spaceKey, .persisted(.default(profileID: BrowserProfile.personalID)))
        XCTAssertNil(window.window?.attachedSheet)
        XCTAssertNil(profilesWindow.attachedSheet)
        XCTAssertTrue(progress.isHidden)
        profiles.replace(workspace.profileList())
        let otherRow = try XCTUnwrap(workspace.profileList().firstIndex { $0.id == other.id })
        table.selectRowIndexes(IndexSet(integer: otherRow), byExtendingSelection: false)
        XCTAssertTrue(delete.isEnabled)
        let cookies = await otherStore.httpCookieStore.allCookies()
        XCTAssertTrue(cookies.contains { $0.name == "kept" && $0.value == cookie.value })
        let reader = try DatabaseQueue(path: database.path, configuration: readerConfiguration())
        try await reader.read { db in
            for table in ["browserProfile", "browserTabGroup"] {
                let column = table == "browserProfile" ? "id" : "profileID"
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE \(column) = ?",
                                               arguments: [profile.id.uuidString]), 0)
            }
        }

    }

    func testProfileDeletionRestoresEveryTabWhenValidationOrRowDeleteFails() async throws {
        let database = try makeDatabase("deletion-restores")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: quietFactory,
            sidebarWidths: makeWidths()
        ))
        let profile = try await workspace.createProfile(name: "Work", symbol: "briefcase.fill", color: "green")
        stores.append(profile.id)
        let personalWindow = try workspace.newWindow()
        try await workspace.createSpace(
            name: "Shelf",
            profileID: BrowserProfile.personalID,
            symbol: "tray.fill",
            color: "blue",
            in: personalWindow
        )
        let deskWindow = try workspace.newWindow()
        let work = SpaceKey.persisted(.default(profileID: profile.id))
        try workspace.show(space: work, in: deskWindow)
        let first = try workspace.newTab(from: deskWindow).session.id
        let second = try workspace.newTab(from: deskWindow).session.id
        var originalStore: WKWebsiteDataStore? = deskWindow.session.browsingContext.websiteDataStore
        try await workspace.createSpace(
            name: "Desk",
            profileID: profile.id,
            symbol: "tray.fill",
            color: "yellow",
            in: deskWindow
        )
        let desk = try XCTUnwrap(deskWindow.spaceKey)
        let deskTab = try workspace.newTab(from: deskWindow).session.id
        let defaultWindow = try workspace.newWindow()
        var defaultTabs = [first, second]
        if defaultWindow.spaceKey == work {
            defaultTabs.append(defaultWindow.session.id)
        } else {
            try workspace.show(space: work, in: defaultWindow)
        }
        defaultTabs.append(try workspace.newTab(from: defaultWindow).session.id)
        XCTAssertEqual(defaultWindow.spaceKey, work)

        workspace.profileWritableValidation = {
            throw ProfileRemovalFailed.unavailable
        }
        var removedStore = false
        workspace.websiteDataRemoval = { _ in
            removedStore = true
        }
        do {
            try await workspace.deleteProfile(id: profile.id)
            XCTFail("a failed writable check should surface")
        } catch is ProfileRemovalFailed {
        }
        XCTAssertFalse(removedStore)
        XCTAssertFalse(workspace.commandsSuspended)
        XCTAssertFalse(workspace.profileIsDeleting(profile.id))
        try await assertProfileRowRemains(database, profileID: profile.id)
        try assertTabsLoad(defaultTabs, in: workspace, window: defaultWindow, space: work)
        try assertTabsLoad([deskTab], in: workspace, window: deskWindow, space: desk)
        XCTAssertTrue(defaultWindow.session.browsingContext.websiteDataStore === originalStore)
        XCTAssertTrue(deskWindow.session.browsingContext.websiteDataStore === originalStore)
        originalStore = nil

        workspace.profileWritableValidation = nil
        workspace.websiteDataRemoval = nil
        workspace.profileRowDeletion = { _ in
            throw ProfileRemovalFailed.unavailable
        }
        do {
            try await workspace.deleteProfile(id: profile.id)
            XCTFail("a failed row delete should surface")
        } catch is ProfileRemovalFailed {
        }
        XCTAssertFalse(workspace.commandsSuspended)
        XCTAssertFalse(workspace.profileIsDeleting(profile.id))
        try await assertProfileRowRemains(database, profileID: profile.id)
        XCTAssertEqual(workspace.orderedSpaces().first { $0.name == "Desk" }?.profileID, profile.id)
        try assertTabsLoad(defaultTabs, in: workspace, window: defaultWindow, space: work)
        try assertTabsLoad([deskTab], in: workspace, window: deskWindow, space: desk)
        XCTAssertEqual(defaultWindow.session.browsingContext.profileID, profile.id)
        XCTAssertTrue(defaultWindow.session.browsingContext.websiteDataStore.isPersistent)
        XCTAssertFalse(
            defaultWindow.session.browsingContext.websiteDataStore
                === ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID)
        )
        XCTAssertEqual(deskWindow.session.browsingContext.profileID, profile.id)
        XCTAssertTrue(deskWindow.session.browsingContext.websiteDataStore.isPersistent)
        XCTAssertFalse(
            deskWindow.session.browsingContext.websiteDataStore
                === ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID)
        )
        XCTAssertEqual(deskWindow.session.id, deskTab)
        XCTAssertEqual(deskWindow.spaceKey, desk)

        // A store WebKit won't release doesn't undo
        // the deletion. The rows go, and the removal waits for the next launch.
        workspace.profileRowDeletion = nil
        workspace.websiteDataRemoval = { _ in throw ProfileRemovalFailed.unavailable }
        try await workspace.deleteProfile(id: profile.id)
        await workspace.storeRemovalForTesting(profile.id)
        XCTAssertFalse(workspace.commandsSuspended)
        XCTAssertFalse(workspace.profileIsDeleting(profile.id))
        XCTAssertNil(workspace.orderedSpaces().first { $0.profileID == profile.id })
        XCTAssertTrue(PendingProfileStoreRemovals.ids.contains(profile.id))
        var launchRemovals: [UUID] = []
        await PendingProfileStoreRemovals.drain { id in
            if id == profile.id { launchRemovals.append(id) } else { throw ProfileRemovalFailed.unavailable }
        }
        XCTAssertEqual(launchRemovals, [profile.id])
        XCTAssertFalse(PendingProfileStoreRemovals.ids.contains(profile.id))

    }

    private func assertTabsLoad(
        _ tabs: [UUID],
        in workspace: BrowserWorkspace,
        window: BrowserWindowController,
        space: SpaceKey
    ) throws {
        XCTAssertEqual(window.spaceKey, space)
        XCTAssertTrue(window.showsCatalogTab)
        XCTAssertTrue(tabs.contains(window.session.id))
        XCTAssertNil(window.session.webView)
        for id in tabs {
            try workspace.selectTab(id)
            XCTAssertEqual(window.session.id, id)
            XCTAssertEqual(window.spaceKey, space)
            XCTAssertTrue(window.showsCatalogTab)
            XCTAssertNotNil(window.session.runtime)
            XCTAssertNotNil(window.session.webView)
        }
    }

    private func assertProfileRowRemains(_ database: URL, profileID: UUID) async throws {
        let reader = try DatabaseQueue(path: database.path, configuration: readerConfiguration())
        let count = try await reader.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM browserProfile WHERE id = ?",
                arguments: [profileID.uuidString]
            )
        }
        XCTAssertEqual(count, 1)
    }

    private func makeDatabase(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-ops-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root.appendingPathComponent("\(name).sqlite")
    }

    private func makeWidths() -> SidebarWidthStore {
        let name = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").spaces.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name) ?? UserDefaults(suiteName: "\(name).fallback")!
        defaults.removePersistentDomain(forName: name)
        suites.append(name)
        return SidebarWidthStore(defaults: defaults)
    }

    private func makeCatalogWorkspace(groups: [BrowserTabGroup]) -> BrowserWorkspace {
        BrowserWorkspace(
            sessionFactory: quietFactory,
            spaceLibrary: LibrarySpaceCatalog(
                profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
                groups: groups,
                appearances: []
            ),
            sidebarWidths: makeWidths()
        )
    }

    private var quietFactory: @MainActor (UUID, URL?) -> BrowserSession {
        { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }
    }

    private var liveFactory: @MainActor (UUID, URL?) -> BrowserSession {
        { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                }
            )
        }
    }

    private func track(_ workspace: BrowserWorkspace) -> BrowserWorkspace {
        workspaces.append(workspace)
        return workspace
    }

    private func place(_ controller: BrowserWindowController) {
        controller.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: true)
        controller.window?.orderFront(nil)
    }

    private func spaceState(
        space: Session2SpaceRef,
        tabs: [(UUID, URL)],
        pinned: [(UUID, URL, URL)] = [],
        selected: UUID
    ) throws -> Session2SpaceState {
        try Session2SpaceState(
            space: space,
            tabs: try tabs.map { try Session2Tab(id: $0.0, url: $0.1) },
            pinnedTabs: try pinned.map { try Session2PinnedTab(id: $0.0, url: $0.1, pinnedURL: $0.2) },
            selectedTabID: selected,
            splits: []
        )
    }

    private func fixture(_ index: Int) -> URL {
        URL(string: "https://space-\(index).example.invalid/\(UUID().uuidString)")!
    }

    private func waitForPage(_ session: BrowserSession, path: String) async throws -> WKWebView {
        let deadline = Date().addingTimeInterval(20)
        var last = ""
        while Date() < deadline {
            if let webView = session.webView {
                let url = webView.url?.absoluteString ?? ""
                let loading = webView.isLoading
                last = "\(url) loading=\(loading) window=\(webView.window != nil)"
                if webView.url?.path == path, !loading {
                    let state = try? await webView.evaluateJavaScript("document.readyState") as? String
                    if state == "complete" { return webView }
                    last = "\(last) ready=\(state ?? "nil")"
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("timed out waiting for \(path): \(last)")
        throw SpaceOperationWait.timedOut
    }

    private func cookieText(_ webView: WKWebView) async throws -> String {
        let value = try await webView.evaluateJavaScript("document.cookie")
        return value as? String ?? ""
    }

    private func readerConfiguration() -> Configuration {
        var config = Configuration()
        config.busyMode = .timeout(5)
        return config
    }

    private nonisolated static func columnNames(_ db: Database, table: String) throws -> [String] {
        try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))").map { row in
            try row.decode(String.self, forColumn: "name")
        }
    }

    private func findAccessibility(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityIdentifier() == identifier { return root }
        for subview in root.subviews {
            if let found = findAccessibility(identifier, in: subview) { return found }
        }
        return nil
    }

    private func findIdentifier(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.identifier?.rawValue == identifier { return root }
        for subview in root.subviews {
            if let found = findIdentifier(identifier, in: subview) { return found }
        }
        return nil
    }

    private func findIdentifierAnywhere(_ identifier: String) -> NSView? {
        for window in NSApp.windows {
            if let found = findIdentifier(identifier, in: window.contentView) { return found }
        }
        return nil
    }

    private func newSpaceIsHidden(in window: NSWindow) -> Bool {
        // The page exposes an accessibility identifier, not an NSView identifier.
        // Missing the page must not make a close wait succeed.
        guard let page = findAccessibility("newSpace.page", in: window.contentView) else { return false }
        return page.isHiddenOrHasHiddenAncestor
    }

    private func spaceDotCount(in window: NSWindow) -> Int {
        guard let footer = findAccessibility("sidebarFooter", in: window.contentView) else { return 0 }
        func count(_ view: NSView) -> Int {
            let here = view.identifier?.rawValue.hasPrefix("space.") == true ? 1 : 0
            return here + view.subviews.reduce(0) { $0 + count($1) }
        }
        return count(footer)
    }

    private func openNewSpaceFromFooter(in window: NSWindow) async throws {
        let button = try XCTUnwrap(findIdentifier("sidebar.create", in: window.contentView) as? NSButton)
        XCTAssertTrue(button.isEnabled)
        let footer = try XCTUnwrap(button.superview as? SidebarFooterView)
        let menu = footer.makeCreateMenu()
        let item = try XCTUnwrap(menu.item(withTitle: "New Session"))
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        try await waitUntil("New Space page to open from the footer") {
            window.contentView?.layoutSubtreeIfNeeded()
            return self.findAccessibility("newSpace.page", in: window.contentView)?.isHiddenOrHasHiddenAncestor == false
        }
        let name = try XCTUnwrap(findIdentifier("newSpace.name", in: window.contentView) as? NSTextField)
        try await focusEditor(name, in: window)
    }

    private func focusEditor(_ field: NSTextField, in window: NSWindow) async throws {
        XCTAssertTrue(window.makeFirstResponder(field))
        try await waitUntil("the Space name field editor to become first responder") {
            guard let editor = field.currentEditor() else { return false }
            return window.firstResponder === editor
        }
    }

    private func enterText(_ text: String, in field: NSTextField, window: NSWindow) async throws {
        try await focusEditor(field, in: window)
        let editor = try XCTUnwrap(field.currentEditor())
        // Menu key equivalents do not run in the inactive host.
        editor.selectAll(nil)
        for character in text {
            let characters = String(character)
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: 0
            ))
            // Text goes straight to this window in the concealed host. Return and
            // Escape use sendKey/NSApp.sendEvent so the local page monitor runs.
            window.sendEvent(event)
        }
        XCTAssertEqual(editor.string, text)
    }

    private func checkNewSpaceMenuEntryPoint() async throws {
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let bridge = try XCTUnwrap(app.bridge)
        await bridge.start()
        // The app menu routes through its own isolated host workspace.
        let existing = bridge.workspace.controllers.first
        let controller = try existing ?? bridge.workspace.newWindow()
        let window = try XCTUnwrap(controller.window)
        let previousWindow = TestHostKeyWindow.current
        defer {
            (findIdentifier("newSpace.cancel", in: window.contentView) as? NSButton)?.performClick(nil)
            if existing == nil { controller.close() }
            WindowOrdering.makeKeyAndOrderFront(previousWindow)
        }
        WindowOrdering.makeKeyAndOrderFront(window)
        let before = bridge.workspace.orderedSpaces().map(\.key)
        let item = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "Session")?.submenu?.items.first {
            $0.action == #selector(AppDelegate.makeNewSpace(_:))
        })
        let action = try XCTUnwrap(item.action)
        // Dispatch the installed menu action; inactive-host key equivalents do not run.
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        try await waitUntil("New Space page to open from the menu") {
            window.contentView?.layoutSubtreeIfNeeded()
            return self.findAccessibility("newSpace.page", in: window.contentView)?.isHiddenOrHasHiddenAncestor == false
        }
        XCTAssertNil(window.attachedSheet)
        let name = try XCTUnwrap(findIdentifier("newSpace.name", in: window.contentView) as? NSTextField)
        try await focusEditor(name, in: window)
        sendKey("\u{1b}", keyCode: 53, to: window)
        try await waitUntil("New Space page to close after menu cancellation") {
            self.newSpaceIsHidden(in: window)
        }
        XCTAssertEqual(bridge.workspace.orderedSpaces().map(\.key), before)
    }

    private func sendKey(_ characters: String, keyCode: UInt16, to window: NSWindow) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keyCode
        ) else {
            XCTFail("Could not create key event")
            return
        }
        NSApp.sendEvent(event)
    }

    /// Depth-first tab rows. The New Tab control and essentials tiles are not rows.
    private func tabRows(in root: NSView?) -> [TabRowView] {
        guard let root else { return [] }
        var found: [TabRowView] = []
        func walk(_ view: NSView) {
            if let row = view as? TabRowView { found.append(row) }
            let children = (view as? NSStackView)?.arrangedSubviews ?? view.subviews
            for child in children { walk(child) }
        }
        walk(root)
        return found
    }

    /// Row FLIP, row fades, and the space-page slide. Other descendant animations may still be running.
    private func sidebarHasMotion(_ root: NSView?) -> Bool {
        guard let root else { return false }
        let keys: Set<String> = ["rowFlip", "sidebarFade", "pageSlide"]
        func walk(_ view: NSView) -> Bool {
            if let names = view.layer?.animationKeys(), names.contains(where: { keys.contains($0) }) { return true }
            return view.subviews.contains { walk($0) }
        }
        return walk(root)
    }

    private func sidebarMotionSettled(_ controller: BrowserWindowController, space: SpaceKey?) -> Bool {
        sidebarSettleFailures(controller, space: space).isEmpty
    }

    private func sidebarSettleFailures(_ controller: BrowserWindowController, space: SpaceKey?) -> [String] {
        let root = findAccessibility("sidebar", in: controller.window?.contentView)
        root?.layoutSubtreeIfNeeded()
        var failures: [String] = []
        let rows = tabRows(in: root)
        let model = (controller.sidebarModel.pinned + controller.sidebarModel.normal).map { Optional($0.id) }
        if rows.map(\.representedTabID) != model {
            failures.append("row stack \(rows.map { String(describing: $0.representedTabID) }) != model \(model)")
        }
        for row in rows where row.frame.height < ChromeTokens.Arc.rowHeight - 0.5 || row.alphaValue < 0.95 || (row.layer?.opacity ?? 1) < 0.95 {
            failures.append("row \(String(describing: row.representedTabID)) height=\(row.frame.height) alpha=\(row.alphaValue) opacity=\(row.layer?.opacity ?? 1)")
        }
        if let strip = findAccessibility("sidebarPageStrip", in: root) {
            let offset = strip.layer.map { Motion.current($0, "transform.translation.x") } ?? 0
            if abs(strip.frame.minX) >= 0.5 || abs(offset) >= 0.5 {
                failures.append("strip frame.x=\(strip.frame.minX) translation=\(offset)")
            }
            if strip.layer?.sublayers?.contains(where: { $0.name == "sidebarOutgoingPage" }) == true {
                failures.append("outgoing snapshot present")
            }
        } else { failures.append("strip missing") }
        func animations(_ layer: CALayer) {
            if let keys = layer.animationKeys(), !keys.isEmpty {
                failures.append("layer \(layer.name ?? String(describing: type(of: layer))) animations=\(keys)")
            }
            for child in layer.sublayers ?? [] { animations(child) }
        }
        // Limit to owned row/strip motion; unrelated favicon spinners can run indefinitely.
        if sidebarHasMotion(root), let layer = root?.layer { animations(layer) }
        if controller.spaceKey != space { failures.append("space \(String(describing: controller.spaceKey)) != \(String(describing: space))") }
        return failures
    }

    private func waitUntil(_ message: String = "space page transition", diagnosis: (() -> String)? = nil,
                           timeout: TimeInterval = 1.6, _ condition: () -> Bool) async throws {
        // The budget is polls, not wall-clock time: a stalled main thread holds every poll back,
        // so a stall can't use it up (mac-arc-polish 3.6: XCTest's hang report once held the main
        // thread 3.7 s right after Return). A condition that never comes true still fails.
        for _ in 0..<max(1, Int(timeout / 0.02)) {
            if condition() { return }
            // A main-queue pump that immediately requeues starves the create task.
            await Task.yield()
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if condition() { return }
        XCTFail("timed out waiting for \(message)\(diagnosis.map { ": " + $0() } ?? "")")
        throw SpaceOperationWait.timedOut
    }

    private func waitForError(in root: NSView?) async throws -> String {
        for _ in 0..<80 {
            root?.layoutSubtreeIfNeeded()
            if let label = findIdentifier("newSpace.error", in: root) as? NSTextField,
               !label.isHidden, !label.stringValue.isEmpty {
                return label.stringValue
            }
            await Task.yield()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for the name error")
        throw SpaceOperationWait.timedOut
    }

    private func pump(_ turns: Int) async {
        for _ in 0..<turns {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private enum SpaceOperationWait: Error {
        case timedOut
    }

    private enum ProfileRemovalFailed: Error {
        case unavailable
    }

}

/// Suspends profile deletion until the test has probed the deleting flag.
/// The entry signal is posted to the next main-queue turn, after the removal
/// continuation is stored. Resuming it inline re-enters the waiter and the
/// continuation state machine fails with `failed(deinit)`.
private final class DeletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var opened = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var openWaiter: CheckedContinuation<Void, Never>?

    func enter() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            entered = true
            let waiter = entryWaiter
            entryWaiter = nil
            if opened {
                lock.unlock()
                continuation.resume()
                waiter?.resume()
                return
            }
            openWaiter = continuation
            lock.unlock()
            guard let waiter else { return }
            DispatchQueue.main.async {
                waiter.resume()
            }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if entered {
                lock.unlock()
                continuation.resume()
                return
            }
            entryWaiter = continuation
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        opened = true
        let waiter = openWaiter
        openWaiter = nil
        lock.unlock()
        waiter?.resume()
    }
}

/// Loopback pages. `/set` plants a cookie. `/read` does not, so a reload cannot inherit it from the response.
private final class CookieFixture: @unchecked Sendable {
    let port: UInt16
    var setCookie = "rainiso" {
        didSet {
            lock.lock()
            cookie = setCookie
            lock.unlock()
        }
    }
    private let fd: Int32
    private var cookie = "rainiso"
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EPERM)
        }
        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        self.fd = fd
        port = UInt16(bigEndian: boundAddress.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        if already { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    private func serve() {
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { return }
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            var yes: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = read(client, &buffer, buffer.count)
            let request = count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : ""
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            lock.lock()
            let token = cookie
            lock.unlock()
            let body = "<!doctype html><html><head><title>fixture</title></head><body>\(path)</body></html>"
            var lines = [
                "HTTP/1.0 200 OK",
                "Content-Type: text/html; charset=utf-8",
                "Content-Length: \(body.utf8.count)",
                "Cache-Control: no-store",
                "Connection: close",
            ]
            if path == "/set" {
                lines.append("Set-Cookie: rain=\(token); Path=/")
            }
            let response = lines.joined(separator: "\r\n") + "\r\n\r\n" + body
            _ = response.withCString { write(client, $0, strlen($0)) }
            close(client)
        }
    }
}


private extension Optional where Wrapped == String {
    var nilIfEmpty: String? { self?.isEmpty == false ? self : nil }
}
private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
