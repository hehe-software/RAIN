// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropImport
import RaindropModels
import XCTest

final class NetscapeBookmarksParserTests: XCTestCase {
    func testChromeNestedFolders() throws {
        let parsed = NetscapeBookmarksParser.parse(try Fixture.text("chrome-bookmarks.html"))
        XCTAssertEqual(parsed.bookmarks.map(\.title), ["Specs", "API", "Root"])
        XCTAssertEqual(parsed.bookmarks.map(\.folderPath), [["Work"], ["Work", "Nested"], []])
        XCTAssertEqual(parsed.bookmarks.map(\.addedAt), [
            Date(timeIntervalSince1970: 1_700_000_002),
            Date(timeIntervalSince1970: 1_700_000_004),
            Date(timeIntervalSince1970: 1_700_000_005),
        ])
        XCTAssertTrue(parsed.readingList.isEmpty)
        XCTAssertFalse(surface(batch(parsed)).contains("SENTINEL-COMMENT-do-not-import"))
    }

    func testFirefoxIgnoresIconAndMissingClose() throws {
        let parsed = NetscapeBookmarksParser.parse(try Fixture.text("firefox-bookmarks.html"))
        XCTAssertEqual(parsed.bookmarks.map(\.title), ["Firefox Site", "Missing close"])
        XCTAssertEqual(parsed.bookmarks.map(\.folderPath), [["Bookmarks Toolbar"], ["Bookmarks Toolbar"]])
        XCTAssertEqual(parsed.bookmarks.map(\.addedAt), [
            Date(timeIntervalSince1970: 1_700_000_102),
            Date(timeIntervalSince1970: 1_700_000_104),
        ])
        XCTAssertEqual(parsed.bookmarks.map { $0.url.absoluteString.contains("favicon") }, [false, false])
        let text = surface(batch(parsed))
        XCTAssertFalse(text.contains("SHOULD-NOT-LEAK-ICON-DATA"))
        XCTAssertFalse(parsed.bookmarks.contains { $0.addedAt == Date(timeIntervalSince1970: 1_700_000_103) })
    }

    func testSafariReadingList() throws {
        let parsed = NetscapeBookmarksParser.parse(try Fixture.text("safari-bookmarks.html"))
        XCTAssertEqual(parsed.bookmarks.map(\.title), ["Apple"])
        XCTAssertEqual(parsed.bookmarks.map(\.folderPath), [["Favorites"]])
        XCTAssertEqual(
            parsed.readingList.map(\.url.absoluteString),
            [
                "https://example.com/read-later",
                "https://example.com/nested-read",
                "https://example.com/read-by-title",
            ]
        )
        XCTAssertEqual(parsed.readingList.map(\.addedAt), [
            Date(timeIntervalSince1970: 1_700_000_200),
            nil,
            nil,
        ])
        XCTAssertTrue(parsed.readingList.allSatisfy { $0.summary == nil })
        XCTAssertFalse(parsed.bookmarks.contains { $0.folderPath.contains("com.apple.ReadingList") })
        XCTAssertFalse(parsed.bookmarks.contains { $0.folderPath.contains("Reading List") })
    }

    func testEdgeLowercaseTags() throws {
        let parsed = NetscapeBookmarksParser.parse(try Fixture.text("edge-bookmarks.html"))
        XCTAssertEqual(parsed.bookmarks.count, 1)
        let bookmark = try XCTUnwrap(parsed.bookmarks.first)
        XCTAssertEqual(bookmark.title, "Edge One")
        XCTAssertEqual(bookmark.folderPath, ["Favorites bar"])
        XCTAssertEqual(bookmark.url.scheme?.lowercased(), "https")
        XCTAssertEqual(bookmark.url.host(), "example.com")
        XCTAssertEqual(bookmark.addedAt, Date(timeIntervalSince1970: 1_700_000_300))
    }

    func testEntitiesInTitlesAndHrefs() throws {
        let parsed = NetscapeBookmarksParser.parse(try Fixture.text("entities-bookmarks.html"))
        let bookmark = try XCTUnwrap(parsed.bookmarks.first)
        XCTAssertEqual(bookmark.folderPath, ["Fish & Chips"])
        XCTAssertEqual(bookmark.title, "Fish & Chips <best> \"yes\" A\u{00A0}B")
        XCTAssertEqual(bookmark.url.host(), "example.com")
        let components = try XCTUnwrap(URLComponents(url: bookmark.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.query, "x=1&y=2")
    }

    func testSkippedSchemesDoNotKeepThePayload() throws {
        let parsed = NetscapeBookmarksParser.parse(try Fixture.text("schemes-bookmarks.html"))
        XCTAssertEqual(parsed.bookmarks.map(\.title), ["Kept"])
        XCTAssertEqual(parsed.skipped.map(\.reason), [
            .unsupportedScheme("javascript:"),
            .unsupportedScheme("data:"),
            .unsupportedScheme("file:"),
            .unsupportedScheme("place:"),
        ])
        let text = surface(batch(parsed))
        for sentinel in [
            "SENTINEL-JS-do-not-keep",
            "SENTINEL-DATA-do-not-keep",
            "SENTINEL-FILE-do-not-keep",
            "SENTINEL-PLACE-do-not-keep",
        ] {
            XCTAssertFalse(text.contains(sentinel), sentinel)
        }
    }

    private func batch(_ parsed: ParsedNetscapeBookmarks) -> ImportBatch {
        ImportBatch(
            source: .bookmarksHTML,
            bookmarks: parsed.bookmarks,
            readingList: parsed.readingList,
            historyByProfile: [:],
            skipped: parsed.skipped
        )
    }
}
