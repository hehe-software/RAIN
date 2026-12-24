// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public struct ImportedBookmark: Sendable, Equatable, Codable {
    public let title: String
    public let url: URL
    /// Folder titles from the outermost folder to the one that holds this bookmark.
    /// Empty for a bookmark at the root of the file.
    public let folderPath: [String]
    /// `ADD_DATE` as seconds since the Unix epoch, when the file had one.
    public let addedAt: Date?

    public init(title: String, url: URL, folderPath: [String], addedAt: Date?) {
        self.title = title
        self.url = url
        self.folderPath = folderPath
        self.addedAt = addedAt
    }
}
