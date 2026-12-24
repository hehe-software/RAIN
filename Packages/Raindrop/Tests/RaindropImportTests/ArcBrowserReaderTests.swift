// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels
import SQLite3
import XCTest
@testable import RaindropImport

/// A made-up Arc folder, read end to end: two profiles, both container label forms, folders,
/// a split, a cycle, an unknown item kind, bad addresses, history read from a copy while its
/// write-ahead log is still open, a linked file that must not be followed, and the dated
/// backup used when the live sidebar is damaged.
final class ArcBrowserReaderTests: XCTestCase {
    private var root: URL!
    private var scratch: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("arc-reader-\(UUID().uuidString)")
        root = base.appendingPathComponent("Arc")
        scratch = base.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("User Data/Default"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("User Data/Profile 1"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func testReadsSidebarProfilesAndHistory() throws {
        try Self.sidebar.write(to: root.appendingPathComponent("StorableSidebar.json"), atomically: true, encoding: .utf8)
        try #"{"profile":{"info_cache":{"Default":{"name":"Main"},"Profile 1":{"name":" Side "}}}}"#
            .write(to: root.appendingPathComponent("User Data/Local State"), atomically: true, encoding: .utf8)
        // Profile 1's History is a link to a file outside the folder: never followed.
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside.db")
        try Data("not a database".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("User Data/Profile 1/History"), withDestinationURL: outside)
        // Default's History stays open in WAL mode with its rows only in the log.
        let history = try Self.openHistory(at: root.appendingPathComponent("User Data/Default/History"))
        defer { sqlite3_close(history) }

        let data = try ArcBrowserReader.read(ImportFolder(root: root, scratch: scratch))

        XCTAssertEqual(data.browser.id, "arc")
        XCTAssertEqual(data.profiles.map(\.id), ["Default", "Profile 1"])
        XCTAssertEqual(data.profiles.map(\.name), ["Main", "Side"])
        let main = data.profiles[0]
        XCTAssertTrue(main.isDefault)
        XCTAssertEqual(main.spaces.map(\.name), ["Work", ""])
        let work = main.spaces[0]
        XCTAssertEqual(work.emoji, "💼")
        XCTAssertEqual(work.color, ImportedColor(red: 0.71, green: 0.54, blue: 0.67), "the colour of the space's Arc theme")
        // Pinned: a tab, a folder with a nested folder, a split, a renamed tab. The cycle and
        // the second visit to a shared child are cut.
        XCTAssertEqual(work.pinned.flatMap(\.tabs).map(\.url.host), ["a.test", "b.test", "c.test", "d.test", "e.test", "r.test"])
        guard case .folder(let docs) = work.pinned[1], case .folder(let deep) = docs.children[1] else { return XCTFail("folders") }
        XCTAssertEqual(docs.title, "Docs")
        XCTAssertEqual(deep.title, "Deep")
        guard case .split(let split) = work.pinned[2] else { return XCTFail("split") }
        XCTAssertEqual(split.tabs.count, 2)
        XCTAssertEqual(split.sideBySide, true)
        XCTAssertEqual(work.pinned.flatMap(\.tabs).last?.customTitle, "My name")
        // A user name and password in an address never come along.
        XCTAssertNil(work.pinned.flatMap(\.tabs).first?.url.user)
        // Unpinned: tabs in order, an unknown kind's child kept, file: dropped.
        XCTAssertEqual(work.unpinned.flatMap(\.tabs).map(\.url.host), ["f.test", "h.test"])
        XCTAssertEqual(main.favorites.map(\.url.host), ["j.test"])

        let side = data.profiles[1]
        XCTAssertEqual(side.spaces.map(\.name), ["Personal"])
        XCTAssertEqual(side.spaces[0].iconName, "bulb")
        XCTAssertNil(side.spaces[0].color, "no theme, no colour: the planner gives it one")
        XCTAssertEqual(side.favorites.map(\.url.host), ["l.test"])
        XCTAssertNil(side.library, "a linked History is not read")

        let visits = try XCTUnwrap(main.library?.historyByProfile[""])
        XCTAssertEqual(visits.map(\.url.host), ["new.test", "old.test"], "newest first; hidden and non-web rows left out")
        XCTAssertEqual(visits.first?.visitCount, 3)
        XCTAssertEqual(visits.first?.lastVisit.timeIntervalSince1970 ?? 0, 1_700_000_000, accuracy: 1)

        let kinds = Dictionary(data.notes.map { ("\($0.kind.rawValue)/\($0.detail ?? "")", $0.count) }, uniquingKeysWith: +)
        XCTAssertEqual(kinds["unsupportedAddress/"], 1)
        XCTAssertEqual(kinds["unknownItem/easel"], 1)
        // Nothing new was written into Arc's folder (the -shm is the test's own open connection).
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("User Data/Default").path).sorted(),
                       ["History", "History-shm", "History-wal"])
    }

    /// Which folders come closed, for each shape Arc's window state may take: an id then its
    /// state (peeked counts as closed), a bare list, an object keyed by id, any window, empty
    /// lists; and shapes Rain doesn't know, which bring every folder open rather than every
    /// one closed. A dated backup is read only when the live file is missing or isn't JSON.
    func testFoldedStateFromArcsWindows() throws {
        let sidebar = #"""
        {"sidebar": {"containers": [{"global": {}}, {
          "spaces": [{"id": "s", "title": "S", "containerIDs": ["pinned", "c"]}],
          "items": [
            {"id": "c", "data": {"itemContainer": {}}, "childrenIds": ["f1", "f2"]},
            {"id": "f1", "title": "One", "data": {"list": {}}, "childrenIds": []},
            {"id": "f2", "title": "Two", "data": {"list": {}}, "childrenIds": []}
          ]}]}}
        """#
        func folded(_ space: ImportedSpace?) -> String {
            (space?.pinned ?? []).compactMap { node -> String? in
                guard case let .folder(folder) = node else { return nil }
                return folder.isFolded ? "closed" : "open"
            }.joined(separator: " ")
        }
        let cases: [(windows: String, folded: String)] = [
            (#"{"windows": [{"expandedItems": ["f1", {"expanded": {}}, "f2", {"peeked": {"_0": ["t"]}}]}]}"#, "open closed"),
            (#"{"windows": [{"expandedItems": ["f2"]}]}"#, "closed open"),
            (#"{"windows": [{"expandedItems": {"f1": true, "f2": false}}]}"#, "open closed"),
            (#"{"windows": [{"expandedItems": []}, {"expandedItems": ["f2", {}]}]}"#, "closed open"),
            (#"{"windows": [{"expandedItems": []}]}"#, "closed closed"),
            (#"{"windows": []}"#, "open open"),
            (#"{"windows": [{"id": "w"}]}"#, "open open"),
            (#"{"windows": [{"expandedItems": [{"id": "f1"}]}]}"#, "open open"),
            (#"{"windows": [{"expandedItems": {"items": ["f1"]}}]}"#, "open open"),
            (#"{"windows": [{"expandedItems": ["x1", {}]}]}"#, "open open"),
        ]
        for (windows, expected) in cases {
            let state = ArcBrowserReader.parseWindows(try JSONSerialization.jsonObject(with: Data(windows.utf8)))
            var notes = Notes()
            let parsed = ArcBrowserReader.parseSidebar(Data(sidebar.utf8), windows: state, notes: &notes)
            XCTAssertEqual(folded(parsed?.spaces.first?.space), expected, windows)
        }

        // Through the folder: the live window file isn't JSON, so the newest backup is read.
        try sidebar.write(to: root.appendingPathComponent("StorableSidebar.json"), atomically: true, encoding: .utf8)
        try "{".write(to: root.appendingPathComponent("StorableWindows.json"), atomically: true, encoding: .utf8)
        try cases[1].windows.write(to: root.appendingPathComponent("StorableWindows.2026-01-02-00-00-00-000.json"), atomically: true, encoding: .utf8)
        try cases[0].windows.write(to: root.appendingPathComponent("StorableWindows.2026-01-01-00-00-00-000.json"), atomically: true, encoding: .utf8)
        let data = try ArcBrowserReader.read(ImportFolder(root: root, scratch: scratch))
        XCTAssertEqual(folded(data.profiles.first?.spaces.first), "closed open")
    }

    func testDamagedSidebarFallsBackToNewestBackupAndWrongFolderIsRefused() throws {
        XCTAssertThrowsError(try ArcBrowserReader.read(ImportFolder(root: root, scratch: scratch))) {
            XCTAssertEqual($0 as? BrowserFolderError, .wrongFolder)
        }
        try "{ not json".write(to: root.appendingPathComponent("StorableSidebar.json"), atomically: true, encoding: .utf8)
        try Self.sidebar.write(to: root.appendingPathComponent("StorableSidebar.2026-11-20-10-00-00-000.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: root.appendingPathComponent("StorableSidebar.2026-01-01-10-00-00-000.json"), atomically: true, encoding: .utf8)

        let data = try ArcBrowserReader.read(ImportFolder(root: root, scratch: scratch))

        XCTAssertEqual(data.profiles.first?.spaces.first?.name, "Work")
        XCTAssertTrue(data.notes.contains { $0.kind == .usedBackup && $0.detail == "StorableSidebar.2026-11-20-10-00-00-000.json" })
    }

    // MARK: - Fixtures

    /// Item ids: c-* containers, t-* tabs. `newContainerIDs` uses object labels, the second
    /// space string labels. `t-loop` lists the folder above it as a child (a cycle). A partial
    /// container with one space comes first: the reader takes the one with the most spaces.
    static let sidebar = #"""
    {"version": 1, "sidebar": {"containers": [{"global": {}},
      {"spaces": ["s-partial", {"id": "s-partial", "title": "Partial", "profile": {"default": true}, "containerIDs": []}], "items": []},
      {
      "spaces": [
        "s-work", {"id": "s-work", "title": "Work", "profile": {"default": true},
                   "customInfo": {"iconType": {"emoji_v2": "💼"},
                                  "windowTheme": {"primaryColorPalette": {"midTone": {"red": 0.71, "green": 0.54, "blue": 0.67, "alpha": 1, "colorSpace": "extendedSRGB"}}}},
                   "newContainerIDs": [{"unpinned": {"_0": {"shared": {}}}}, "c-work-today", {"pinned": {}}, "c-work-pinned"],
                   "containerIDs": ["unpinned", "c-ignored", "pinned", "c-ignored"]},
        "s-empty", {"id": "s-empty", "title": "  ", "profile": {"default": true}, "containerIDs": ["pinned", "c-empty"]},
        "s-side", {"id": "s-side", "title": "Personal", "profile": {"custom": {"_0": {"directoryBasename": "Profile 1"}}},
                   "customInfo": {"iconType": {"icon": "bulb"}}, "containerIDs": ["pinned", "c-side-pinned", "unpinned", "c-side-today"]}
      ],
      "items": [
        "c-work-pinned", {"id": "c-work-pinned", "data": {"itemContainer": {}}, "childrenIds": ["t-a", "f-docs", "sv", "t-r"]},
        "t-a", {"id": "t-a", "data": {"tab": {"savedURL": "https://user:secret@a.test/", "savedTitle": "A"}}, "childrenIds": []},
        "f-docs", {"id": "f-docs", "title": "Docs", "data": {"list": {}}, "childrenIds": ["t-b", "f-deep"]},
        "t-b", {"id": "t-b", "data": {"tab": {"savedURL": "https://b.test/", "savedTitle": "B"}}, "childrenIds": []},
        "f-deep", {"id": "f-deep", "title": "Deep", "data": {"list": {}}, "childrenIds": ["t-c", "t-loop"]},
        "t-c", {"id": "t-c", "data": {"tab": {"savedURL": "https://c.test/", "savedTitle": "C"}}, "childrenIds": []},
        "t-loop", {"id": "t-loop", "title": "Loop", "data": {"list": {}}, "childrenIds": ["f-docs", "t-c"]},
        "sv", {"id": "sv", "data": {"splitView": {"layoutOrientation": "horizontal", "itemWidthFactors": ["0.5", "0.5"]}}, "childrenIds": ["t-d", "t-e"]},
        "t-d", {"id": "t-d", "data": {"tab": {"savedURL": "https://d.test/", "savedTitle": "D"}}, "childrenIds": []},
        "t-e", {"id": "t-e", "data": {"tab": {"savedURL": "https://e.test/", "savedTitle": "E"}}, "childrenIds": []},
        "t-r", {"id": "t-r", "title": "My name", "data": {"tab": {"savedURL": "https://r.test/", "savedTitle": "R"}}, "childrenIds": []},
        "c-work-today", {"id": "c-work-today", "data": {"itemContainer": {}}, "childrenIds": ["t-f", "t-file", "x-easel"]},
        "t-f", {"id": "t-f", "data": {"tab": {"savedURL": "https://f.test/", "savedTitle": "F"}}, "childrenIds": []},
        "t-file", {"id": "t-file", "data": {"tab": {"savedURL": "file:///etc/hosts", "savedTitle": "hosts"}}, "childrenIds": []},
        "x-easel", {"id": "x-easel", "data": {"easel": {}}, "childrenIds": ["t-h"]},
        "t-h", {"id": "t-h", "data": {"tab": {"savedURL": "https://h.test/", "savedTitle": "H"}}, "childrenIds": []},
        "c-empty", {"id": "c-empty", "data": {"itemContainer": {}}, "childrenIds": []},
        "c-side-pinned", {"id": "c-side-pinned", "data": {"itemContainer": {}}, "childrenIds": ["t-i"]},
        "t-i", {"id": "t-i", "data": {"tab": {"savedURL": "https://i.test/", "savedTitle": "I"}}, "childrenIds": []},
        "c-fav", {"id": "c-fav", "data": {"itemContainer": {}}, "childrenIds": ["t-j"]},
        "t-j", {"id": "t-j", "data": {"tab": {"savedURL": "https://j.test/", "savedTitle": "J"}}, "childrenIds": []},
        "c-fav-side", {"id": "c-fav-side", "data": {"itemContainer": {}}, "childrenIds": ["t-l"]},
        "t-l", {"id": "t-l", "data": {"tab": {"savedURL": "https://l.test/", "savedTitle": "L"}}, "childrenIds": []}
      ],
      "topAppsContainerIDs": [{"default": true}, "c-fav", {"custom": {"_0": {"directoryBasename": "Profile 1"}}}, "c-fav-side"]
    }]}}
    """#

    /// A Chromium-shaped `urls` table in WAL mode, left open so its rows are only in the log.
    static func openHistory(at url: URL) throws -> OpaquePointer? {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let microseconds = { (unix: Double) in Int64((unix + 11_644_473_600) * 1_000_000) }
        let sql = """
        PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0;
        CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, typed_count INTEGER, last_visit_time INTEGER, hidden INTEGER);
        INSERT INTO urls (url, title, visit_count, last_visit_time, hidden) VALUES
          ('https://old.test/', 'Old', 1, \(microseconds(1_600_000_000)), 0),
          ('https://new.test/', 'New', 3, \(microseconds(1_700_000_000)), 0),
          ('https://hidden.test/', 'Hidden', 9, \(microseconds(1_750_000_000)), 1),
          ('javascript:alert(1)', 'Script', 9, \(microseconds(1_760_000_000)), 0);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        return db
    }
}
