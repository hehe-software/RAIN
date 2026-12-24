// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public enum ImportSource: Sendable, Equatable, Codable {
    /// `browserName` and `browserVersion` come from history JSON metadata.
    /// Both are empty when the archive has no history file.
    case safariArchive(browserName: String, browserVersion: String)
    case bookmarksHTML
    /// A browser's own folder, read by one of the browser readers. `browserID` is
    /// `ImportedBrowser.id`, such as `"arc"`.
    case browserFolder(browserID: String)
}

public enum SkipReason: Sendable, Equatable, Codable {
    /// Lowercased scheme plus a colon, such as `javascript:`. The rest of the URL is not kept.
    case unsupportedScheme(String)
    case invalidURL
    case passwordsNotImported
    case paymentCardsNotImported
    case extensionsNotImported
    case undecodableText
}

public struct SkippedItem: Sendable, Equatable, Codable {
    public let reason: SkipReason
    /// Zip entry name when the skip is about a file. Never the file's contents.
    public let entryName: String?

    public init(reason: SkipReason, entryName: String?) {
        self.reason = reason
        self.entryName = entryName
    }
}

public struct ImportBatch: Sendable, Equatable, Codable {
    public let source: ImportSource
    public let bookmarks: [ImportedBookmark]
    public let readingList: [ImportedReadingListItem]
    /// Keyed by Safari profile name. `""` is the default profile.
    public let historyByProfile: [String: [ImportedHistoryVisit]]
    public let skipped: [SkippedItem]

    public init(
        source: ImportSource,
        bookmarks: [ImportedBookmark],
        readingList: [ImportedReadingListItem],
        historyByProfile: [String: [ImportedHistoryVisit]],
        skipped: [SkippedItem]
    ) {
        self.source = source
        self.bookmarks = bookmarks
        self.readingList = readingList
        self.historyByProfile = historyByProfile
        self.skipped = skipped
    }
}
