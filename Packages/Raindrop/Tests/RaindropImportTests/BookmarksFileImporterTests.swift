// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropImport
import RaindropModels
import XCTest

final class BookmarksFileImporterTests: XCTestCase {
    func testImportsChromeFile() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/chrome-bookmarks.html")
        let batch = try BookmarksFileImporter.importFile(at: url)
        guard case .bookmarksHTML = batch.source else {
            return XCTFail("expected bookmarksHTML, got \(batch.source)")
        }
        XCTAssertEqual(batch.bookmarks.map(\.title), ["Specs", "API", "Root"])
        XCTAssertTrue(batch.historyByProfile.isEmpty)
        XCTAssertTrue(batch.readingList.isEmpty)
    }

    func testMissingFile() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("raindrop-missing-\(UUID().uuidString).html")
        XCTAssertThrowsError(try BookmarksFileImporter.importFile(at: url)) { error in
            XCTAssertEqual(error as? ImportError, .unreadableFile)
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }
}
