// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

enum LibrarySection: String, CaseIterable {
    case downloads, history, bookmarks, readingList, servers, activity

    var title: String {
        switch self {
        case .downloads: "Downloads"
        case .history: "History"
        case .bookmarks: "Bookmarks"
        case .readingList: "Reading List"
        case .servers: "Local Servers"
        case .activity: "Tab Activity"
        }
    }

    var symbol: String {
        switch self {
        case .downloads: "arrow.down.circle"
        case .history: "clock"
        case .bookmarks: "bookmark"
        case .readingList: "eyeglasses"
        case .servers: "server.rack"
        case .activity: "moon.zzz"
        }
    }

    var accessibilityIdentifier: String { rawValue + "List" }
    var defaultLayout: LibraryLayout { self == .history || self == .readingList ? .list : .cards }
    var supportsSort: Bool { self != .history && self != .servers && self != .activity }
    var hasLayouts: Bool { self != .servers && self != .activity }
    /// Not a list of links: Tab Activity draws its own table (mac-tab-activity D1).
    var drawsOwnContent: Bool { self == .servers || self == .activity }
    /// Sections that keep nothing: they work in private windows and without the library database.
    var isStoreless: Bool { self == .downloads || self == .servers }
}

enum LibraryLayout: String { case cards, list }
enum LibrarySort: String, CaseIterable {
    case original = "Default Order", title = "Name", newest = "Newest First"
}
