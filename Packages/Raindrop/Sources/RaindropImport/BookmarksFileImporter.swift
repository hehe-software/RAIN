// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels

public enum BookmarksFileImporter {
    /// Imports one Netscape bookmarks HTML file.
    ///
    /// The file is refused when it is larger than `SafariArchiveImporter.maxUncompressedBytesPerEntry`,
    /// the same cap an archive entry has.
    public static func importFile(at url: URL) throws -> ImportBatch {
        let data: Data
        do {
            let byteCount = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if let byteCount, byteCount > SafariArchiveImporter.maxUncompressedBytesPerEntry {
                throw ImportError.entryTooLarge(limit: SafariArchiveImporter.maxUncompressedBytesPerEntry)
            }
            data = try Data(contentsOf: url)
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.unreadableFile
        }
        if data.count > SafariArchiveImporter.maxUncompressedBytesPerEntry {
            throw ImportError.entryTooLarge(limit: SafariArchiveImporter.maxUncompressedBytesPerEntry)
        }
        guard var text = String(data: data, encoding: .utf8) else {
            throw ImportError.unreadableFile
        }
        if text.hasPrefix("\u{feff}") {
            text.removeFirst()
        }
        let parsed = NetscapeBookmarksParser.parse(text)
        return ImportBatch(
            source: .bookmarksHTML,
            bookmarks: parsed.bookmarks,
            readingList: parsed.readingList,
            historyByProfile: [:],
            skipped: parsed.skipped
        )
    }
}
