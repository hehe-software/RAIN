// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels
import SQLite3
import XCTest
@testable import RaindropImport

/// A made-up Chrome folder, read end to end: two named profiles, a guest profile and a
/// password database left alone, bookmarks across the three roots with nested folders and
/// a script address, and history read from a copy.
final class ChromiumBrowserReaderTests: XCTestCase {
    private var root: URL!
    private var scratch: URL!
    private let chrome = ImportedBrowser(id: "chrome", name: "Google Chrome")

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("chromium-reader-\(UUID().uuidString)")
        root = base.appendingPathComponent("Chrome")
        scratch = base.appendingPathComponent("scratch")
        for profile in ["Default", "Profile 2", "Profile 10", "Guest Profile"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(profile), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func testReadsProfilesBookmarksAndHistoryAndNothingElse() throws {
        try #"{"profile":{"info_cache":{"Default":{"name":"Person 1"},"Profile 10":{"name":" Work "},"Profile 2":{"name":"Empty"},"../outside":{"name":"Climb"}}}}"#
            .write(to: root.appendingPathComponent("Local State"), atomically: true, encoding: .utf8)
        try Self.bookmarks.write(to: root.appendingPathComponent("Default/Bookmarks"), atomically: true, encoding: .utf8)
        try Self.bookmarks.write(to: root.appendingPathComponent("Guest Profile/Bookmarks"), atomically: true, encoding: .utf8)
        // A password database is there; the reader never opens it.
        try Data("secret".utf8).write(to: root.appendingPathComponent("Default/Login Data"))
        let history = try ArcBrowserReaderTests.openHistory(at: root.appendingPathComponent("Profile 10/History"))
        defer { sqlite3_close(history) }

        let data = try ChromiumBrowserReader.read(ImportFolder(root: root, scratch: scratch), browser: chrome)

        XCTAssertEqual(data.browser, chrome)
        XCTAssertEqual(data.profiles.map(\.id), ["Default", "Profile 10"], "Default first, numbers in order; empty and guest profiles left out")
        XCTAssertEqual(data.profiles.map(\.name), ["Person 1", "Work"])
        XCTAssertEqual(data.profiles.map(\.isDefault), [true, false])
        XCTAssertTrue(data.profiles.allSatisfy { $0.spaces.isEmpty && $0.favorites.isEmpty })

        let marks = try XCTUnwrap(data.profiles[0].library?.bookmarks)
        XCTAssertEqual(marks.map(\.url.absoluteString), ["https://bar.test/", "https://deep.test/", "https://other.test/", "https://phone.test/"])
        XCTAssertEqual(marks.map(\.folderPath), [[], ["Work", "Docs"], ["Other bookmarks"], ["Mobile bookmarks"]])
        XCTAssertEqual(marks[0].title, "Bar")
        XCTAssertEqual(try XCTUnwrap(marks[0].addedAt).timeIntervalSince1970, 1_700_000_000, accuracy: 1)
        XCTAssertNil(marks[1].addedAt)
        XCTAssertTrue(data.notes.contains { $0.kind == .unsupportedAddress }, "the script address is counted, not kept")

        let visits = try XCTUnwrap(data.profiles[1].library?.historyByProfile[""])
        XCTAssertEqual(visits.map(\.url.absoluteString), ["https://new.test/", "https://old.test/"])
        XCTAssertEqual(data.profiles[1].library?.source, .browserFolder(browserID: "chrome"))
        // Only database copies are made, and only of History: never the password database.
        let copies = (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []
        XCTAssertTrue(copies.allSatisfy { $0.hasPrefix("db-") }, "\(copies)")
        for copy in copies.filter({ !$0.contains("-wal") && !$0.contains("-journal") && !$0.contains("-shm") }) {
            let head = try Data(contentsOf: scratch.appendingPathComponent(copy)).prefix(6)
            XCTAssertNotEqual(head, Data("secret".utf8), "Login Data was copied")
        }

        // Another browser's folder is refused before anything is read.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Local State"))
        XCTAssertThrowsError(try ChromiumBrowserReader.read(ImportFolder(root: root, scratch: scratch), browser: chrome)) {
            XCTAssertEqual($0 as? BrowserFolderError, .wrongFolder)
        }
    }

    static let bookmarks = #"""
    {"roots": {
      "bookmark_bar": {"type": "folder", "name": "Bookmarks bar", "children": [
        {"type": "url", "name": " Bar ", "url": "https://bar.test/", "date_added": "13344473600000000"},
        {"type": "folder", "name": "Work", "children": [
          {"type": "folder", "name": "Docs", "children": [
            {"type": "url", "name": "Deep", "url": "https://deep.test/", "date_added": "0"},
            {"type": "url", "name": "Script", "url": "javascript:alert(1)"}
          ]}
        ]}
      ]},
      "other": {"type": "folder", "name": "Other bookmarks", "children": [
        {"type": "url", "name": "Other", "url": "https://other.test/"}
      ]},
      "synced": {"type": "folder", "name": "Mobile bookmarks", "children": [
        {"type": "url", "name": "Phone", "url": "https://phone.test/"}
      ]}
    }, "version": 1}
    """#
}
