// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public struct ImportedReadingListItem: Sendable, Equatable, Codable {
    public let title: String
    public let url: URL
    public let addedAt: Date?
    /// Netscape bookmark files have no summary. Callers may fill this later.
    public let summary: String?

    public init(title: String, url: URL, addedAt: Date?, summary: String?) {
        self.title = title
        self.url = url
        self.addedAt = addedAt
        self.summary = summary
    }
}
