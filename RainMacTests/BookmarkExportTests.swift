// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import XCTest
@testable import RainMac

/// Export writes Netscape HTML. The existing importer reads that file back into a profile.
final class BookmarkExportTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookmark-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testExportRoundTripKeepsTitlesURLsAndFolders() async throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3>Work</H3>
            <DL><p>
                <DT><H3>Specs</H3>
                <DL><p>
                    <DT><A HREF="https://example.com/a?x=1&amp;y=2" ADD_DATE="1700000002">Alpha &amp; Specs</A>
                </DL><p>
                <DT><A HREF="https://example.com/b" ADD_DATE="1700000003">Beta</A>
            </DL><p>
            <DT><A HREF="http://example.com/root" ADD_DATE="1700000004">Root &lt;page&gt;</A>
            <DT><H3>Fish &amp; Chips</H3>
            <DL><p>
                <DT><A HREF="https://example.com/fish" ADD_DATE="1700000005">&quot;Daily&quot;</A>
            </DL><p>
            <DT><A HREF="https://example.com/design" ADD_DATE="1700000006">Design / Engineering</A>
            <DT><A HREF="https://example.com/later" ADD_DATE="1700000007">com.apple.ReadingList / Page</A>
            <DT><A HREF="https://example.com/huge" ADD_DATE="1e30">Huge</A>
        </DL><p>
        """
        let sourceFile = root.appendingPathComponent("source.html")
        try Data(html.utf8).write(to: sourceFile)
        let sourceParsed = try ImportSanitizer.importHTML(at: sourceFile)
        let source = try await BrowserLibraryStore.open(at: root.appendingPathComponent("source.sqlite"))
        let work = try await source.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        _ = try await source.importBatch(
            sourceParsed.batch,
            into: work.id,
            kinds: BrowserImportKinds(bookmarks: true, readingList: false, history: false)
        )
        let stored = try await source.bookmarks(profileID: work.id)
        let poisoned = BrowserLibraryStore.Bookmark(
            id: UUID(),
            url: URL(string: "javascript:alert(1)")!,
            title: "Bad",
            sortOrder: stored.count,
            created: Date()
        )

        let exported = root.appendingPathComponent("Rain Bookmarks.html")
        try BookmarkHTMLExporter.write(stored + [poisoned], to: exported)
        let exportedText = String(decoding: try Data(contentsOf: exported), as: UTF8.self)
        XCTAssertFalse(exportedText.contains("javascript:"))
        XCTAssertFalse(exportedText.contains("Bad"))
        XCTAssertFalse(exportedText.contains("<H3"))
        XCTAssertFalse(exportedText.contains("1e30"))
        XCTAssertEqual(
            stored.first { $0.url.absoluteString == "https://example.com/design" }?.title,
            "Design / Engineering"
        )
        let huge = try XCTUnwrap(stored.first { $0.url.absoluteString == "https://example.com/huge" })
        XCTAssertGreaterThan(huge.created.timeIntervalSince1970, Double(Int64.max))
        let hugeLine = try XCTUnwrap(exportedText.split(separator: "\n").first { $0.contains("example.com/huge") })
        XCTAssertFalse(hugeLine.contains("ADD_DATE"))

        let parsed = try ImportSanitizer.importHTML(at: exported)
        XCTAssertTrue(parsed.batch.bookmarks.allSatisfy { $0.folderPath.isEmpty })
        XCTAssertEqual(parsed.batch.bookmarks.map(\.title), stored.map(\.title))
        XCTAssertEqual(
            parsed.batch.bookmarks.map(\.url.absoluteString),
            stored.map(\.url.absoluteString)
        )
        XCTAssertEqual(
            parsed.batch.bookmarks.filter { $0.url.absoluteString == "https://example.com/design" }.map(\.title),
            ["Design / Engineering"]
        )
        XCTAssertTrue(parsed.batch.readingList.isEmpty)

        let infinite = BrowserLibraryStore.Bookmark(
            id: UUID(),
            url: URL(string: "https://example.com/infinite")!,
            title: "Infinite",
            sortOrder: 0,
            created: Date(timeIntervalSince1970: .infinity)
        )
        let infiniteHTML = BookmarkHTMLExporter.html(bookmarks: [infinite])
        XCTAssertTrue(infiniteHTML.contains("Infinite"))
        XCTAssertFalse(infiniteHTML.contains("ADD_DATE"))

        let copyStore = try await BrowserLibraryStore.open(at: root.appendingPathComponent("copy.sqlite"))
        let copy = try await copyStore.createProfile(name: "Copy", symbol: "doc.on.doc", color: "blue")
        _ = try await copyStore.importBatch(
            parsed.batch,
            into: copy.id,
            kinds: BrowserImportKinds(bookmarks: true, readingList: false, history: false)
        )
        let imported = try await copyStore.bookmarks(profileID: copy.id)
        XCTAssertEqual(imported.map(\.title), stored.map(\.title))
        XCTAssertEqual(imported.map(\.url.absoluteString), stored.map(\.url.absoluteString))
        XCTAssertEqual(imported.map(\.sortOrder), stored.map(\.sortOrder))
        let personal = try await copyStore.bookmarks()
        XCTAssertEqual(personal.count, 0)
    }

    func testExportProfileIsTheFollowedScopeOrTheMostRecentBrowser() {
        let work = UUID()
        let personal = BrowserProfile.personalID
        XCTAssertEqual(
            BookmarkExportProfile.profileID(followedScope: .profile(work), mostRecentProfileID: personal),
            work
        )
        XCTAssertEqual(
            BookmarkExportProfile.profileID(followedScope: .profile(personal), mostRecentProfileID: work),
            personal
        )
        XCTAssertEqual(
            BookmarkExportProfile.profileID(followedScope: .privateWindow, mostRecentProfileID: work),
            work
        )
        XCTAssertNil(BookmarkExportProfile.profileID(followedScope: .privateWindow, mostRecentProfileID: nil))
        XCTAssertEqual(
            BookmarkExportProfile.menuTitle(profileName: "Work", profileCount: 2),
            "Export Bookmarks (Work)…"
        )
        XCTAssertEqual(
            BookmarkExportProfile.menuTitle(profileName: "Personal", profileCount: 1),
            "Export Bookmarks…"
        )
        XCTAssertEqual(
            BookmarkExportProfile.panelMessage(profileName: "Work", profileCount: 2),
            "Bookmarks from Work."
        )
        XCTAssertNil(BookmarkExportProfile.panelMessage(profileName: "Personal", profileCount: 1))
    }
}
