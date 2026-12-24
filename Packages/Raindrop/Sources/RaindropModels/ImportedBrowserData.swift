// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// What a browser's own folder holds, read: its profiles, each with its spaces (or windows),
/// favorites and library data. A sibling of `ImportBatch`, which stays the shape of file
/// imports. Never carries passwords, cookies or sign-ins.
public struct ImportedBrowserData: Sendable, Equatable, Codable {
    public static let currentVersion = 1

    public let version: Int
    public let browser: ImportedBrowser
    public let profiles: [ImportedProfile]
    /// What the reader left behind, counted. Never URLs or titles.
    public let notes: [ImportNote]

    public init(browser: ImportedBrowser, profiles: [ImportedProfile], notes: [ImportNote]) {
        self.version = Self.currentVersion
        self.browser = browser
        self.profiles = profiles
        self.notes = notes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "newer import data")
        }
        self.version = version
        browser = try container.decode(ImportedBrowser.self, forKey: .browser)
        profiles = try container.decode([ImportedProfile].self, forKey: .profiles)
        notes = try container.decode([ImportNote].self, forKey: .notes)
    }
}

public struct ImportedBrowser: Sendable, Equatable, Codable {
    /// A stable identifier, such as `"arc"` or `"chrome"`.
    public let id: String
    /// The name the browser shows for itself, such as `"Arc"`.
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct ImportedProfile: Sendable, Equatable, Codable {
    /// The browser's own folder name for the profile, such as `"Default"` or `"Profile 1"`.
    public let id: String
    public let name: String
    public let isDefault: Bool
    public let spaces: [ImportedSpace]
    /// Shown above every space of the profile (Arc's favorites, Zen's essentials).
    public let favorites: [ImportedTab]
    /// Bookmarks, Reading List and history, when the browser keeps them.
    public let library: ImportBatch?

    public init(
        id: String,
        name: String,
        isDefault: Bool,
        spaces: [ImportedSpace],
        favorites: [ImportedTab],
        library: ImportBatch?
    ) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
        self.spaces = spaces
        self.favorites = favorites
        self.library = library
    }
}

public struct ImportedSpace: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        /// A named space (Arc, Zen).
        case space
        /// An open window of a browser without spaces.
        case window
    }

    /// The browser's own identifier, so a later import can tell it was already brought in.
    public let id: String
    public let kind: Kind
    public let name: String
    public let emoji: String?
    /// The browser's own icon name, such as Arc's `"bulb"`.
    public let iconName: String?
    public let color: ImportedColor?
    /// Kept by the browser until the user removes them: Arc's pinned tabs.
    public let pinned: [ImportedNode]
    /// Open for now: Arc's Today tabs, a window's tabs.
    public let unpinned: [ImportedNode]

    public init(
        id: String,
        kind: Kind,
        name: String,
        emoji: String?,
        iconName: String?,
        color: ImportedColor?,
        pinned: [ImportedNode],
        unpinned: [ImportedNode]
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.emoji = emoji
        self.iconName = iconName
        self.color = color
        self.pinned = pinned
        self.unpinned = unpinned
    }
}

public indirect enum ImportedNode: Sendable, Equatable, Codable {
    case tab(ImportedTab)
    case folder(ImportedFolder)
    case split(ImportedSplit)

    /// Every tab under this node, in order.
    public var tabs: [ImportedTab] {
        switch self {
        case .tab(let tab): [tab]
        case .folder(let folder): folder.children.flatMap(\.tabs)
        case .split(let split): split.tabs
        }
    }
}

public struct ImportedFolder: Sendable, Equatable, Codable {
    public let id: String
    public let title: String
    /// Closed in the browser's sidebar. False when the browser doesn't say.
    public let isFolded: Bool
    /// Empty for an empty folder, which is kept.
    public let children: [ImportedNode]

    public init(id: String, title: String, isFolded: Bool = false, children: [ImportedNode]) {
        self.id = id
        self.title = title
        self.isFolded = isFolded
        self.children = children
    }

    private enum CodingKeys: String, CodingKey { case id, title, isFolded, children }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        // Data written before folders kept their folded state has none: open.
        isFolded = try container.decodeIfPresent(Bool.self, forKey: .isFolded) ?? false
        children = try container.decode([ImportedNode].self, forKey: .children)
    }
}

public struct ImportedSplit: Sendable, Equatable, Codable {
    public let id: String
    /// True when the panes are side by side, false when stacked, nil when unknown.
    public let sideBySide: Bool?
    public let tabs: [ImportedTab]

    public init(id: String, sideBySide: Bool?, tabs: [ImportedTab]) {
        self.id = id
        self.sideBySide = sideBySide
        self.tabs = tabs
    }
}

public struct ImportedTab: Sendable, Equatable, Codable {
    public let id: String
    /// http or https only, with any user name or password removed.
    public let url: URL
    public let title: String?
    /// A name the user gave the tab in the browser, when it differs from the page's title.
    public let customTitle: String?

    public init(id: String, url: URL, title: String?, customTitle: String?) {
        self.id = id
        self.url = url
        self.title = title
        self.customTitle = customTitle
    }
}

/// sRGB, each component 0...1.
public struct ImportedColor: Sendable, Equatable, Codable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }
}

/// One kind of thing a reader or planner changed or left behind, counted.
public struct ImportNote: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        /// Not http or https (`file:`, the browser's own pages, extensions).
        case unsupportedAddress
        /// An item kind the reader doesn't know; `detail` holds its key.
        case unknownItem
        /// Over a size, count or depth limit.
        case overLimit
        /// A file that wasn't there or didn't read.
        case unreadableFile
        /// The live file didn't read and a dated backup was used; `detail` is its name.
        case usedBackup
        case renamedSession
        case colorAssigned
        case symbolMapped
        /// A folder whose contents take its place: past the destination's depth or count,
        /// bound for the Reading List, or a destination without folders.
        case folderFlattened
        case customTitleDropped
        case movedToReadingList
        case splitTrimmed
        case splitDropped
        case favoriteAlreadyTiled
        case favoriteOverTileLimit
        case emptySpaceSkipped
        case spaceAlreadyImported
        case spaceLeftOut
    }

    public let kind: Kind
    public let count: Int
    /// A key name or a session name, never a URL.
    public let detail: String?

    public init(kind: Kind, count: Int, detail: String? = nil) {
        self.kind = kind
        self.count = count
        self.detail = detail
    }
}
