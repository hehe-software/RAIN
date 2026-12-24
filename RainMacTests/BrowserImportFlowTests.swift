// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import RaindropImport
import RaindropModels
import SQLite3
import WebKit
import XCTest
@testable import RainMac

/// Import From Browser end to end on made-up Arc and Chrome folders: read, the review the
/// sheet shows, apply against the live workspace, the saved session and its folders, import
/// again, then Remove This Import after the user has used it. Everything goes through real code:
/// Raindrop's readers and planner, the sheet's planning and text, the library store, the
/// space catalog and the workspace. The person's real browser folders are never read.
@MainActor
final class BrowserImportFlowTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private var roots: [URL] = []
    private var workspaces: [BrowserWorkspace] = []
    private var suites: [String] = []

    override func tearDown() async throws {
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing, removing: [])
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for root in roots { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    /// Arc's folders come as Rain's sidebar folders (mac-sidebar-folders F13): nested, folded
    /// as no Arc window has them open, empty ones too, a split inside one, a fourth level put
    /// into the third; a folder's tabs are ordinary tabs, not pinned rows.
    func testArcImportAddsSessionsWithoutChangingTheWindowAndRemovesExactlyWhatItAdded() async throws {
        let root = try makeRoot()
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(library: library, sessionFactory: quietFactory, sidebarWidths: makeWidths())
        workspaces.append(workspace)
        let window = try workspace.newWindow()
        let personal = BrowserProfile.personalID

        // The user already has a session named Work, and one of Arc's Today pages in the Reading List.
        try await workspace.createSpace(name: "Work", profileID: personal, symbol: "book.fill", color: "orange", in: window, withFirstTab: true)
        let shown = try XCTUnwrap(window.spaceKey)
        let selected = workspace.catalogForTesting.space(shown)?.selectedTabID
        XCTAssertNotNil(selected)
        let own = try await library.addToReadingList(url: URL(string: "https://u1.test/")!, title: "Mine", privacy: .normal, profileID: personal)

        // Read. Arc's archive is never read (Rain doesn't auto-archive).
        let arc = root.appendingPathComponent("Arc")
        try writeArcFolder(at: arc)
        let scratch = root.appendingPathComponent("scratch")
        let data = try ArcBrowserReader.read(ImportFolder(root: arc, scratch: scratch))
        XCTAssertTrue("\(data)".contains("https://a.test/"), "the read data lists its addresses")
        XCTAssertFalse("\(data)".contains("archived.test"), "nothing comes from Arc's archive")

        // The review, as the sheet shows it.
        XCTAssertEqual(BrowserFolderImportController.offers(data, source: BrowserImportSources.arc),
                       .init(todayTabs: true, bookmarks: false, history: true, passwordsStay: true),
                       "Arc keeps its passwords too: the review says how to move them to Apple Passwords")
        let importer = BrowserFolderImportController()
        let context = BrowserFolderImportController.Context(workspace: workspace, library: library, profileID: personal, parent: nil, importFile: {})
        let choices = BrowserFolderImportController.initialChoices(data, records: [], profiles: workspace.profileList(), into: personal)
        XCTAssertEqual(choices.map(\.destination), [.existing(personal)], "Arc's default profile goes into the window's profile")
        let review = importer.plans(choices, data: data, records: [], options: .init(), context: context)
        let plan = try XCTUnwrap(review.plans.first ?? nil)
        XCTAssertEqual(plan.sessions.map(\.name), ["Work (imported)", "Empty"])
        XCTAssertEqual(plan.sessions.map(\.color).first, "pink", "the colour of the space's Arc theme")
        XCTAssertEqual(BrowserImportNoteText.headline(plan),
                       "Adds 2 sessions, 1 pinned tab, 5 tabs, 4 folders, 1 tab pinned to all sessions, 3 pages to the Reading List, 3 history pages.")
        let live = workspace.catalogForTesting.totalTabCount
        XCTAssertEqual(review.free, SessionSnapshot2.maximumTabCount - live - 7, "what stays free after the pinned tab, 5 tabs and 1 tile")
        XCTAssertEqual(BrowserImportNoteText.lines(plan.notes + data.notes, browserName: "Arc"), [
            "1 session is renamed: the name was taken, missing or too long",
            "3 of Today’s tabs go to the Reading List",
            "1 folder is flattened: the tabs stay in order",  // the fourth level
            "1 emoji or icon becomes a Rain symbol",
            "1 session gets a Rain colour",
            "Not imported: archived tabs, sign-ins, passwords, extensions, Little Arc and Boosts",
        ])

        // Import, as the sheet's Import button runs it.
        let applied = await importer.importChoices(choices, data: data, records: [], options: .init(), context: context)
        XCTAssertTrue(applied.failures.isEmpty)
        let row = try XCTUnwrap(applied.rows.first)
        let outcome = row.outcome

        XCTAssertEqual(window.spaceKey, shown, "the window keeps showing its session")
        XCTAssertEqual(workspace.catalogForTesting.space(shown)?.selectedTabID, selected, "and its selected tab")
        let names = workspace.orderedSpaces().filter { $0.profileID == personal }.map(\.name)
        XCTAssertEqual(Array(names.suffix(3)), ["Work", "Work (imported)", "Empty"], "after the existing sessions, in Arc's order")
        let catalog = workspace.catalogForTesting
        let imported = try XCTUnwrap(catalog.orderedSpaces().first { $0.name == "Work (imported)" })
        XCTAssertEqual(layout(imported), "a | Docs[b Specs*[e Old*[f]] c d]",
                       "Arc's loose pinned tab is a pinned row; its folders hold ordinary tabs in Arc's order, nested, folded where no Arc window has them open (peeked counts as closed), the fourth level in the third")
        let empty = try XCTUnwrap(catalog.orderedSpaces().first { $0.name == "Empty" })
        XCTAssertEqual(layout(empty), " | Later[]", "a session holding only an empty folder")
        XCTAssertEqual(imported.pinnedTabs.map(\.session.title), ["A"], "showing Arc's titles while asleep")
        XCTAssertEqual(imported.tabs.map(\.session.title), ["B", "E", "F", "C", "D"])
        XCTAssertTrue((imported.pinnedTabs + imported.tabs).allSatisfy { $0.session.runtime == nil }, "imported tabs are asleep")
        XCTAssertEqual(imported.splits.first?.tabIDs, Array(imported.tabs.map(\.id).suffix(2)), "a split inside a folder stays a split")
        XCTAssertEqual(outcome.folders, 4)
        XCTAssertEqual(imported.symbol, "briefcase.fill")
        XCTAssertEqual(catalog.profile(id: personal)?.essentials.compactMap(\.pinnedURL?.host), ["fav.test"])
        XCTAssertEqual(outcome.library.readingListAdded, 2, "u2 and u3 are new")
        XCTAssertEqual(outcome.library.readingListAlreadyThere, 1, "u1 was the user's own")
        XCTAssertEqual(outcome.library.history.imported, 3)
        XCTAssertEqual(BrowserImportNoteText.summary(row),
                       "Personal: 2 sessions, 1 pinned tab, 5 tabs, 4 folders, 1 tab pinned to all sessions, 2 Reading List items, 3 history pages. 1 page was already in your Reading List.")
        let reading = try await library.readingList(profileID: personal)
        XCTAssertEqual(reading.map(\.url.host), ["u2.test", "u3.test", "u1.test"], "Arc's order, newest first, above the user's own")

        // A relaunch: a new workspace over the same library restores the session saved through
        // the store, with its folders file. The empty session comes back from its library row,
        // the rest from the session file.
        let sessionURL = root.appendingPathComponent("session.json")
        let store = SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL)
        try await store.schedule(try workspace.captureSnapshot())
        try await store.flush()
        let loaded = try await SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL).load()
        let saved = try XCTUnwrap(loaded)
        let relaunched = BrowserWorkspace(library: library, sessionFactory: quietFactory, sidebarWidths: makeWidths())
        relaunched.defersRestorePresentation = true
        try relaunched.restore(snapshot: saved)
        let back = try XCTUnwrap(relaunched.catalogForTesting.orderedSpaces().first { $0.name == "Work (imported)" })
        XCTAssertEqual(back.pinnedTabs.map(\.id), imported.pinnedTabs.map(\.id), "still pinned rows")
        XCTAssertEqual(back.tabs.map(\.id), imported.tabs.map(\.id))
        XCTAssertEqual(back.splits.map(\.tabIDs), imported.splits.map(\.tabIDs))
        XCTAssertEqual(back.outline, imported.outline, "the folders, nested, folded and empty, come back")
        XCTAssertTrue(relaunched.catalogForTesting.orderedSpaces().contains { $0.name == "Empty" && $0.isEmpty && $0.outline == empty.outline })
        // The session file keeps no titles: at launch a row takes the title history has for its
        // address, and the import brought Arc's history.
        await relaunched.applyRestoredTitles()
        XCTAssertEqual(back.pinnedTabs.first?.session.title, "A in history")
        var gone = [relaunched]
        await UIReviewSnapshots.release(&gone, removing: [])

        // Import again: both spaces are already in Rain, the favorite is already a tile.
        let records = try await library.browserImportRecords(profileID: personal)
        XCTAssertEqual(records.first?.state, .done)
        XCTAssertEqual(records.first?.items[.folder]?.count, 4, "the record names the folders it made")
        let again = try XCTUnwrap(importer.plans(choices, data: data, records: records, options: .init(), context: context).plans.first ?? nil)
        XCTAssertTrue(again.sessions.isEmpty, "no session, folder or tab twice")
        XCTAssertTrue(again.tiles.isEmpty)
        XCTAssertTrue(again.notes.contains { $0.kind == .spaceAlreadyImported && $0.count == 2 })

        // A second window shows an imported tab. The user moves an imported folder tab out, and
        // puts a tab of their own into an imported folder.
        let second = try workspace.newWindow()
        try workspace.show(space: imported.key, in: second)
        XCTAssertEqual(second.session.id, imported.pinnedTabs[0].id)
        let moved = imported.tabs[0].id
        _ = try workspace.moveTab(moved, to: shown)
        let mine = try catalog.newTab(in: imported.key, url: URL(string: "https://mine.test/")!)
        let docs = try XCTUnwrap(imported.outline.folders.first { $0.title == "Docs" })
        try catalog.moveTab(mine.id, intoFolder: docs.id)

        let removal = try await workspace.removeImport(try XCTUnwrap(records.first))

        XCTAssertNil(catalog.findTab(moved), "an imported tab goes wherever it is now")
        XCTAssertNotNil(catalog.findTab(mine.id), "the user's own tab stays")
        XCTAssertEqual(second.session.id, mine.id, "the window that showed an imported tab now shows a live one")
        XCTAssertEqual(removal.sessionsKept, ["Work (imported)"])
        XCTAssertEqual(removal.sessionsRemoved, 1, "the session left with only the import's empty folder goes")
        XCTAssertEqual(removal.tabsClosed, 7, "six tabs and one tile")
        XCTAssertEqual(removal.foldersRemoved, 4)
        XCTAssertEqual(layout(imported), " | mine", "its folders go; the user's tab in one takes its place")
        XCTAssertEqual(removal.readingListRemoved, 2)
        XCTAssertEqual(catalog.profile(id: personal)?.essentials.count, 0)
        let list = try await library.readingList(profileID: personal)
        XCTAssertEqual(list.map(\.id), [own.id], "the user's own Reading List item stays")
        XCTAssertFalse(workspace.orderedSpaces().contains { $0.name == "Empty" })
        XCTAssertEqual(window.spaceKey, shown)
        let after = try await library.browserImportRecords(profileID: personal)
        XCTAssertEqual(after.first?.state, .removed)
    }

    /// mac-browser-import design 8: a Chromium browser's bookmarks (folder path in the title)
    /// and history, the review's toggles and passwords row, and Remove This Import taking
    /// back only the bookmarks it added.
    func testChromiumImportBringsBookmarksAndHistoryAndRemovesOnlyWhatItAdded() async throws {
        let root = try makeRoot()
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(library: library, sessionFactory: quietFactory, sidebarWidths: makeWidths())
        workspaces.append(workspace)
        _ = try workspace.newWindow()
        let personal = BrowserProfile.personalID
        // The person already has one of Chrome's bookmarks.
        let own = try await library.addBookmark(url: URL(string: "https://other.test/")!, title: "Mine", privacy: .normal, profileID: personal)

        let chrome = root.appendingPathComponent("Chrome")
        try FileManager.default.createDirectory(at: chrome.appendingPathComponent("Default"), withIntermediateDirectories: true)
        try #"{"profile":{"info_cache":{"Default":{"name":"Person 1"}}}}"#.write(to: chrome.appendingPathComponent("Local State"), atomically: true, encoding: .utf8)
        try #"""
        {"roots": {
          "bookmark_bar": {"type": "folder", "name": "Bookmarks bar", "children": [
            {"type": "url", "name": "Bar", "url": "https://bar.test/"},
            {"type": "folder", "name": "Work", "children": [{"type": "url", "name": "Deep", "url": "https://deep.test/"}]}
          ]},
          "other": {"type": "folder", "name": "Other bookmarks", "children": [
            {"type": "url", "name": "Other", "url": "https://other.test/"}
          ]}
        }}
        """#.write(to: chrome.appendingPathComponent("Default/Bookmarks"), atomically: true, encoding: .utf8)
        try Data("secret".utf8).write(to: chrome.appendingPathComponent("Default/Login Data"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(chrome.appendingPathComponent("Default/History").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER, hidden INTEGER);
            INSERT INTO urls (url, title, visit_count, last_visit_time, hidden) VALUES ('https://h1.test/', 'H1', 2, \(Int64((1_700_000_000 + 11_644_473_600) * 1_000_000)), 0);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let source = try XCTUnwrap(BrowserImportSources.source(forID: "chrome"))
        let data = try ChromiumBrowserReader.read(ImportFolder(root: chrome, scratch: root.appendingPathComponent("scratch")),
                                                  browser: ImportedBrowser(id: source.id, name: source.name))
        // The review offers only what Chrome has, and says where its passwords go.
        XCTAssertEqual(BrowserFolderImportController.offers(data, source: source),
                       .init(todayTabs: false, bookmarks: true, history: true, passwordsStay: true))
        let profile = try XCTUnwrap(data.profiles.first)
        let importer = BrowserFolderImportController()
        let context = BrowserFolderImportController.Context(workspace: workspace, library: library, profileID: personal, parent: nil, importFile: {})
        let choice = BrowserFolderImportController.ProfileChoice(source: profile, destination: .existing(personal))
        var noBookmarks = BrowserFolderImportController.Options()
        noBookmarks.bookmarks = false
        let without = try XCTUnwrap(importer.plans([choice], data: data, records: [], options: noBookmarks, context: context).plans.first ?? nil)
        XCTAssertEqual(without.library?.bookmarks.count ?? 0, 0, "Bring bookmarks off: none planned")
        let plan = try XCTUnwrap(importer.plans([choice], data: data, records: [], options: .init(), context: context).plans.first ?? nil)
        XCTAssertTrue(plan.sessions.isEmpty && plan.tiles.isEmpty)
        XCTAssertEqual(BrowserImportNoteText.headline(plan), "Adds up to 3 bookmarks, 1 history page.")
        // With both toggles off there is nothing to bring: no plan, so Import stays off.
        var nothing = noBookmarks
        nothing.history = false
        XCTAssertNil(importer.plans([choice], data: data, records: [], options: nothing, context: context).plans.first ?? nil)

        let applied = await importer.importChoices([choice], data: data, records: [], options: .init(), context: context)
        let outcome = try XCTUnwrap(applied.rows.first?.outcome)
        XCTAssertEqual(outcome.library.bookmarksAdded, 2)
        XCTAssertEqual(outcome.library.bookmarksAlreadyThere, 1, "other.test was the person's own")
        XCTAssertEqual(outcome.library.history.imported, 1)
        let marks = try await library.bookmarks(profileID: personal)
        XCTAssertEqual(Set(marks.map(\.title)), ["Mine", "Bar", "Work / Deep"], "flat, with the folder path in the title")

        let records = try await library.browserImportRecords(profileID: personal)
        let record = try XCTUnwrap(records.first)
        let removal = try await workspace.removeImport(record)
        XCTAssertEqual(removal.bookmarksRemoved, 2)
        let left = try await library.bookmarks(profileID: personal)
        XCTAssertEqual(left.map(\.id), [own.id], "only the bookmarks the import added go")
    }

    /// The review's warning: importing history can push the profile's own oldest pages past
    /// the 10,000-page limit. Newer imported pages push own pages out; older ones don't.
    func testReviewCountsOwnHistoryPushedOutByTheCap() async throws {
        let root = try makeRoot()
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let personal = BrowserProfile.personalID
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let own = (0..<BrowserLibraryStore.maximumHistoryResultCount).map {
            ImportedHistoryVisit(url: URL(string: "https://own\($0).test/")!, title: nil, visitCount: 1, lastVisit: base.addingTimeInterval(Double($0)))
        }
        _ = try await library.importFromBrowser(
            ImportBatch(source: .bookmarksHTML, bookmarks: [], readingList: [], historyByProfile: ["": own], skipped: []),
            into: personal,
            kinds: BrowserImportKinds(bookmarks: false, readingList: false, history: true),
            rejections: []
        )
        let newer = (0..<5).map { ImportedHistoryVisit(url: URL(string: "https://new\($0).test/")!, title: nil, visitCount: 1, lastVisit: base.addingTimeInterval(100_000)) }
        let older = (0..<5).map { ImportedHistoryVisit(url: URL(string: "https://old\($0).test/")!, title: nil, visitCount: 1, lastVisit: base.addingTimeInterval(-100_000)) }
        let revisit = [ImportedHistoryVisit(url: URL(string: "https://own0.test/")!, title: nil, visitCount: 1, lastVisit: base.addingTimeInterval(200_000))]

        let pushedByNewer = await library.historyPushedOut(by: newer, profileID: personal)
        let pushedByOlder = await library.historyPushedOut(by: older, profileID: personal)
        let pushedByRevisit = await library.historyPushedOut(by: revisit, profileID: personal)
        XCTAssertEqual(pushedByNewer, 5)
        XCTAssertEqual(pushedByOlder, 0, "older imported pages fall out themselves")
        XCTAssertEqual(pushedByRevisit, 0, "a page already in history adds no row")
    }

    // MARK: - Helpers

    private func writeArcFolder(at arc: URL) throws {
        try FileManager.default.createDirectory(at: arc.appendingPathComponent("User Data/Default"), withIntermediateDirectories: true)
        let sidebar = #"""
        {"sidebar": {"containers": [{"global": {}}, {
          "spaces": [
            {"id": "s-work", "title": "Work", "profile": {"default": true},
             "customInfo": {"iconType": {"emoji_v2": "💼"},
                            "windowTheme": {"primaryColorPalette": {"midTone": {"red": 0.71, "green": 0.54, "blue": 0.67, "alpha": 1, "colorSpace": "extendedSRGB"}}}},
             "containerIDs": ["pinned", "c-pin", "unpinned", "c-today"]},
            {"id": "s-empty", "title": "Empty", "profile": {"default": true}, "containerIDs": ["pinned", "c-none"]}
          ],
          "items": [
            {"id": "c-pin", "data": {"itemContainer": {}}, "childrenIds": ["t-a", "f-docs"]},
            {"id": "t-a", "data": {"tab": {"savedURL": "https://a.test/", "savedTitle": "A"}}, "childrenIds": []},
            {"id": "f-docs", "title": "Docs", "data": {"list": {}}, "childrenIds": ["t-b", "f-specs", "sv"]},
            {"id": "t-b", "data": {"tab": {"savedURL": "https://b.test/", "savedTitle": "B"}}, "childrenIds": []},
            {"id": "f-specs", "title": "Specs", "data": {"list": {}}, "childrenIds": ["t-e", "f-old"]},
            {"id": "t-e", "data": {"tab": {"savedURL": "https://e.test/", "savedTitle": "E"}}, "childrenIds": []},
            {"id": "f-old", "title": "Old", "data": {"list": {}}, "childrenIds": ["f-deep"]},
            {"id": "f-deep", "title": "Deep", "data": {"list": {}}, "childrenIds": ["t-f"]},
            {"id": "t-f", "data": {"tab": {"savedURL": "https://f.test/", "savedTitle": "F"}}, "childrenIds": []},
            {"id": "f-later", "title": "Later", "data": {"list": {}}, "childrenIds": []},
            {"id": "sv", "data": {"splitView": {"layoutOrientation": "horizontal"}}, "childrenIds": ["t-c", "t-d"]},
            {"id": "t-c", "data": {"tab": {"savedURL": "https://c.test/", "savedTitle": "C"}}, "childrenIds": []},
            {"id": "t-d", "data": {"tab": {"savedURL": "https://d.test/", "savedTitle": "D"}}, "childrenIds": []},
            {"id": "c-today", "data": {"itemContainer": {}}, "childrenIds": ["t-u1", "t-u2", "t-u3"]},
            {"id": "t-u1", "data": {"tab": {"savedURL": "https://u1.test/", "savedTitle": "U1"}}, "childrenIds": []},
            {"id": "t-u2", "data": {"tab": {"savedURL": "https://u2.test/", "savedTitle": "U2"}}, "childrenIds": []},
            {"id": "t-u3", "data": {"tab": {"savedURL": "https://u3.test/", "savedTitle": "U3"}}, "childrenIds": []},
            {"id": "c-none", "data": {"itemContainer": {}}, "childrenIds": ["f-later"]},
            {"id": "c-fav", "data": {"itemContainer": {}}, "childrenIds": ["t-fav"]},
            {"id": "t-fav", "data": {"tab": {"savedURL": "https://fav.test/", "savedTitle": "Fav"}}, "childrenIds": []}
          ],
          "topAppsContainerIDs": [{"default": true}, "c-fav"]
        }]}}
        """#
        try sidebar.write(to: arc.appendingPathComponent("StorableSidebar.json"), atomically: true, encoding: .utf8)
        // Which folders each Arc window has open, in the shape one study of Arc's files saw:
        // an id, then its state, where `peeked` is a closed folder keeping its open tab in
        // sight. How Arc writes an open folder's state isn't known; `{"expanded": {}}` is made
        // up. A folder no window lists is closed.
        let windows = #"""
        {"version": 1, "windows": [
          {"id": "w1", "expandedItems": ["f-docs", {"expanded": {}}, "f-specs", {"peeked": {"_0": ["t-e"]}}]},
          {"id": "w2", "expandedItems": ["f-later", {"expanded": {}}]}
        ]}
        """#
        try windows.write(to: arc.appendingPathComponent("StorableWindows.json"), atomically: true, encoding: .utf8)
        // Arc's archive, as Arc keeps it next to the sidebar.
        let archive = #"{"items": [{"id": "t-old", "data": {"tab": {"savedURL": "https://archived.test/", "savedTitle": "Old"}}}]}"#
        try archive.write(to: arc.appendingPathComponent("StorableArchiveItems.json"), atomically: true, encoding: .utf8)
        try archive.write(to: arc.appendingPathComponent("StorableArchive.2026-11-13-02-52-49-676.json"), atomically: true, encoding: .utf8)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(arc.appendingPathComponent("User Data/Default/History").path, &db), SQLITE_OK)
        let time = { (unix: Double) in Int64((unix + 11_644_473_600) * 1_000_000) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER, hidden INTEGER);
            INSERT INTO urls (url, title, visit_count, last_visit_time, hidden) VALUES
              ('https://h1.test/', 'H1', 2, \(time(1_700_000_000)), 0), ('https://h2.test/', 'H2', 1, \(time(1_600_000_000)), 0),
              ('https://a.test/', 'A in history', 1, \(time(1_650_000_000)), 0);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    /// A session's tab list on one line, by host: its pinned rows, then its folders (`*` when
    /// folded) and tabs.
    private func layout(_ space: SpaceState) -> String {
        func host(_ id: UUID) -> String {
            let tab = (space.pinnedTabs + space.tabs).first { $0.id == id }
            return tab?.session.committedURL?.host?.replacingOccurrences(of: ".test", with: "") ?? "?"
        }
        func render(_ nodes: [OutlineNode]) -> String {
            nodes.map { node in
                switch node {
                case let .tab(id): host(id)
                case let .folder(folder, children): "\(folder.title)\(folder.isFolded ? "*" : "")[\(render(children))]"
                }
            }.joined(separator: " ")
        }
        let rest = space.outline.hasFolders ? render(space.outline.nodes) : space.tabs.map { host($0.id) }.joined(separator: " ")
        return space.pinnedTabs.map { host($0.id) }.joined(separator: " ") + " | " + rest
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func makeWidths() -> SidebarWidthStore {
        let name = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").import.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        suites.append(name)
        return SidebarWidthStore(defaults: defaults)
    }

    private var quietFactory: @MainActor (UUID, URL?) -> BrowserSession {
        { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { QuietWebView(frame: .zero, configuration: $0) }
            )
        }
    }
}
