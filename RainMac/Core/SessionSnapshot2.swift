// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Failures from decoding or encoding a schema-2 session snapshot.
/// `SessionStoreError.normalize` folds these so store callers see one error family.
enum Session2Error: Error, Equatable, Sendable {
    /// Not a readable schema-2 object at all: bad JSON, wrong value types, or unknown keys.
    case malformed
    /// The file named a schema version this build does not read.
    case unsupportedVersion(Int)
    /// Encoded form exceeds `SessionSnapshot2.maximumEncodedBytes`.
    case oversize
    /// The structure decoded but violates a schema-2 invariant.
    case invalidSnapshot(SessionSnapshot2.Invalidity)
}

/// Which space a window shows or a space state describes:
/// a named space (a tab group belonging to a profile) or a profile's default space.
enum Session2SpaceRef: Equatable, Hashable, Sendable {
    case named(profileID: UUID, groupID: UUID)
    case `default`(profileID: UUID)

    /// The profile that owns the space, whichever kind it is.
    var profileID: UUID {
        switch self {
        case let .named(profileID, _):
            return profileID
        case let .default(profileID):
            return profileID
        }
    }
}

extension Session2SpaceRef: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["kind", "profileID", "groupID"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "named":
            self = .named(
                profileID: try container.decode(UUID.self, forKey: .profileID),
                groupID: try container.decode(UUID.self, forKey: .groupID)
            )
        case "default":
            guard !container.contains(.groupID) else {
                throw Session2Error.malformed
            }
            self = .default(profileID: try container.decode(UUID.self, forKey: .profileID))
        default:
            throw Session2Error.malformed
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .named(profileID, groupID):
            try container.encode("named", forKey: .kind)
            try container.encode(profileID, forKey: .profileID)
            try container.encode(groupID, forKey: .groupID)
        case let .default(profileID):
            try container.encode("default", forKey: .kind)
            try container.encode(profileID, forKey: .profileID)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, profileID, groupID
    }
}

/// One normal tab in a space: an ID and the last committed URL.
/// `url` is nil when nothing has committed (a restored new tab shows the start page).
struct Session2Tab: Equatable, Sendable {
    let id: UUID
    let url: URL?

    init(id: UUID, url: URL? = nil) throws {
        try Session2URLCoding.check(url)
        self.id = id
        self.url = url
    }
}

extension Session2Tab: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["id", "url"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: container.decode(UUID.self, forKey: .id),
            url: Session2URLCoding.decodeOptional(from: container, key: .url)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        if let url {
            try container.encode(url.absoluteString, forKey: .url)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, url
    }
}

/// A pinned tab: a tab plus the address it was pinned with.
/// `url` is the current committed URL, or nil when the tab is unloaded after a reset;
/// the row then shows `pinnedURL`.
struct Session2PinnedTab: Equatable, Sendable {
    let id: UUID
    let url: URL?
    let pinnedURL: URL

    init(id: UUID, url: URL?, pinnedURL: URL) throws {
        try Session2URLCoding.check(url)
        try Session2URLCoding.check(pinnedURL)
        self.id = id
        self.url = url
        self.pinnedURL = pinnedURL
    }
}

extension Session2PinnedTab: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["id", "url", "pinnedURL"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: container.decode(UUID.self, forKey: .id),
            url: Session2URLCoding.decodeOptional(from: container, key: .url),
            pinnedURL: Session2URLCoding.decodeRequired(from: container, key: .pinnedURL)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        if let url {
            try container.encode(url.absoluteString, forKey: .url)
        }
        try container.encode(pinnedURL.absoluteString, forKey: .pinnedURL)
    }

    private enum CodingKeys: String, CodingKey {
        case id, url, pinnedURL
    }
}

/// One essential in a profile's grid: pinned address and current address.
/// Both are always present: an essential is created from an address, and Close
/// restores the pinned address, so a persisted essential always has a current address.
struct Session2Essential: Equatable, Sendable {
    let id: UUID
    let pinnedURL: URL
    let url: URL

    init(id: UUID, pinnedURL: URL, url: URL) throws {
        try Session2URLCoding.check(pinnedURL)
        try Session2URLCoding.check(url)
        self.id = id
        self.pinnedURL = pinnedURL
        self.url = url
    }
}

extension Session2Essential: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["id", "url", "pinnedURL"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: container.decode(UUID.self, forKey: .id),
            pinnedURL: Session2URLCoding.decodeRequired(from: container, key: .pinnedURL),
            url: Session2URLCoding.decodeRequired(from: container, key: .url)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(pinnedURL.absoluteString, forKey: .pinnedURL)
        try container.encode(url.absoluteString, forKey: .url)
    }

    private enum CodingKeys: String, CodingKey {
        case id, url, pinnedURL
    }
}

/// Two to four tabs of one space shown together, in a device-local layout.
struct Session2Split: Equatable, Sendable {
    enum Layout: String, Codable, Sendable {
        case grid
        case sideBySide
        case stacked
    }

    let id: UUID
    let tabIDs: [UUID]
    let layout: Layout
    /// Pane fractions in `tabIDs` order. Each is finite and ≥ the minimum pane fraction;
    /// together they sum to 1 (within 1e-9, above double accumulation error).
    let fractions: [Double]

    init(id: UUID, tabIDs: [UUID], layout: Layout, fractions: [Double]) throws {
        guard (SessionSnapshot2.minimumSplitTabCount...SessionSnapshot2.maximumSplitTabCount).contains(tabIDs.count) else {
            throw Session2Error.invalidSnapshot(.invalidSplitTabCount)
        }
        guard fractions.count == tabIDs.count else {
            throw Session2Error.invalidSnapshot(.invalidSplitFractions)
        }
        var unique: Set<UUID> = []
        var sum = 0.0
        for (tabID, fraction) in zip(tabIDs, fractions) {
            guard unique.insert(tabID).inserted else {
                throw Session2Error.invalidSnapshot(.duplicateIdentifier)
            }
            guard fraction.isFinite, fraction >= SessionSnapshot2.minimumPaneFraction else {
                throw Session2Error.invalidSnapshot(.invalidSplitFractions)
            }
            sum += fraction
        }
        guard abs(sum - 1.0) <= 1e-9 else {
            throw Session2Error.invalidSnapshot(.invalidSplitFractions)
        }
        self.id = id
        self.tabIDs = tabIDs
        self.layout = layout
        self.fractions = fractions
    }
}

extension Session2Split: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["id", "tabIDs", "layout", "fractions"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: container.decode(UUID.self, forKey: .id),
            tabIDs: container.decode([UUID].self, forKey: .tabIDs),
            layout: container.decode(Layout.self, forKey: .layout),
            fractions: container.decode([Double].self, forKey: .fractions)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(tabIDs, forKey: .tabIDs)
        try container.encode(layout, forKey: .layout)
        try container.encode(fractions, forKey: .fractions)
    }

    private enum CodingKeys: String, CodingKey {
        case id, tabIDs, layout, fractions
    }
}

/// One window. Private windows are never persisted, so this model has no private state.
/// `frame` is nil when no frame was captured (the window system picks a default).
struct Session2Window: Equatable, Sendable {
    let id: UUID
    let frame: SessionWindowFrame?
    let space: Session2SpaceRef
    /// When set, the window's selection is this essential of the space's profile instead of
    /// the space's own `selectedTabID`, which is still kept so leaving the essential
    /// returns to it.
    let selectedEssentialID: UUID?

    init(id: UUID, frame: SessionWindowFrame?, space: Session2SpaceRef, selectedEssentialID: UUID? = nil) {
        self.id = id
        self.frame = frame
        self.space = space
        self.selectedEssentialID = selectedEssentialID
    }
}

extension Session2Window: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["id", "frame", "space", "selectedEssentialID"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let frame: SessionWindowFrame?
        do {
            frame = try container.decodeIfPresent(SessionWindowFrame.self, forKey: .frame)
        } catch let error as SessionStoreError {
            // Only a failed frame range check means invalidFrame; an unknown key inside
            // the frame object stays malformed, as it is elsewhere.
            guard case .invalidSnapshot(.invalidFrame) = error else { throw error }
            throw Session2Error.invalidSnapshot(.invalidFrame)
        }
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            frame: frame,
            space: try container.decode(Session2SpaceRef.self, forKey: .space),
            selectedEssentialID: try container.decodeIfPresent(UUID.self, forKey: .selectedEssentialID)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(frame, forKey: .frame)
        try container.encode(space, forKey: .space)
        try container.encodeIfPresent(selectedEssentialID, forKey: .selectedEssentialID)
    }

    private enum CodingKeys: String, CodingKey {
        case id, frame, space, selectedEssentialID
    }
}

/// Persisted state of one space that has tabs. A space with no tabs has no state entry.
/// Selection and split membership range over normal and pinned tabs of this space.
/// `selectedTabID` is nil when the space has rows but none is selected.
struct Session2SpaceState: Equatable, Sendable {
    let space: Session2SpaceRef
    /// Normal tabs in sidebar order.
    let tabs: [Session2Tab]
    /// Pinned tabs in sidebar order.
    let pinnedTabs: [Session2PinnedTab]
    /// Nil means no row is selected. The window then shows the start page.
    let selectedTabID: UUID?
    let splits: [Session2Split]

    init(
        space: Session2SpaceRef,
        tabs: [Session2Tab],
        pinnedTabs: [Session2PinnedTab],
        selectedTabID: UUID?,
        splits: [Session2Split]
    ) throws {
        guard !tabs.isEmpty || !pinnedTabs.isEmpty else {
            throw Session2Error.invalidSnapshot(.emptySpace)
        }
        var tabIDs: Set<UUID> = []
        for tab in tabs {
            guard tabIDs.insert(tab.id).inserted else {
                throw Session2Error.invalidSnapshot(.duplicateIdentifier)
            }
        }
        for tab in pinnedTabs {
            guard tabIDs.insert(tab.id).inserted else {
                throw Session2Error.invalidSnapshot(.duplicateIdentifier)
            }
        }
        var splitMembership: Set<UUID> = []
        for split in splits {
            for tabID in split.tabIDs {
                guard tabIDs.contains(tabID) else {
                    throw Session2Error.invalidSnapshot(.splitTabNotInSpace)
                }
                guard splitMembership.insert(tabID).inserted else {
                    throw Session2Error.invalidSnapshot(.splitTabInMultipleSplits)
                }
            }
        }
        if let selectedTabID {
            guard tabIDs.contains(selectedTabID) else {
                throw Session2Error.invalidSnapshot(.selectedTabNotInSpace)
            }
        }
        self.space = space
        self.tabs = tabs
        self.pinnedTabs = pinnedTabs
        self.selectedTabID = selectedTabID
        self.splits = splits
    }
}

extension Session2SpaceState: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["space", "tabs", "pinnedTabs", "selectedTabID", "splits"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            space: container.decode(Session2SpaceRef.self, forKey: .space),
            tabs: container.decode([Session2Tab].self, forKey: .tabs),
            pinnedTabs: container.decode([Session2PinnedTab].self, forKey: .pinnedTabs),
            selectedTabID: try container.decodeIfPresent(UUID.self, forKey: .selectedTabID),
            splits: container.decode([Session2Split].self, forKey: .splits)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(space, forKey: .space)
        try container.encode(tabs, forKey: .tabs)
        try container.encode(pinnedTabs, forKey: .pinnedTabs)
        try container.encodeIfPresent(selectedTabID, forKey: .selectedTabID)
        try container.encode(splits, forKey: .splits)
    }

    private enum CodingKeys: String, CodingKey {
        case space, tabs, pinnedTabs, selectedTabID, splits
    }
}

/// The essentials of one profile, in grid order. At most 48; a profile appears at most once.
struct Session2ProfileEssentials: Equatable, Sendable {
    let profileID: UUID
    let essentials: [Session2Essential]

    init(profileID: UUID, essentials: [Session2Essential]) throws {
        guard essentials.count <= SessionSnapshot2.maximumEssentialsPerProfile else {
            throw Session2Error.invalidSnapshot(.tooManyEssentials)
        }
        var seen: Set<UUID> = []
        for essential in essentials {
            guard seen.insert(essential.id).inserted else {
                throw Session2Error.invalidSnapshot(.duplicateIdentifier)
            }
        }
        self.profileID = profileID
        self.essentials = essentials
    }
}

extension Session2ProfileEssentials: Codable {
    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["profileID", "essentials"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            profileID: container.decode(UUID.self, forKey: .profileID),
            essentials: container.decode([Session2Essential].self, forKey: .essentials)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profileID, forKey: .profileID)
        try container.encode(essentials, forKey: .essentials)
    }

    private enum CodingKeys: String, CodingKey {
        case profileID, essentials
    }
}

/// Schema 2 normal-session snapshot for the sidebar UI: windows on spaces, per-space
/// tab state, and per-profile essentials. All limits live on this type.
struct SessionSnapshot2: Codable, Equatable, Sendable {
    enum Invalidity: Equatable, Sendable {
        case tooManyWindows
        /// Tabs across every space plus every essential, not per space.
        case tooManyTabs
        case tooManyEssentials
        /// A space state that declares no normal and no pinned tab.
        case emptySpace
        /// One entity ID (window, tab, pinned tab, essential, or split) declared twice,
        /// or a named space's tab-group ID colliding with an entity ID or claimed by two
        /// different profiles.
        case duplicateIdentifier
        /// Two windows showing the same space; a space is shown in at most one window.
        case duplicateSpaceWindow
        case duplicateSpaceState
        case duplicateEssentialsProfile
        case selectedTabNotInSpace
        /// A window's selected essential is not one of its space's profile's essentials.
        case selectedEssentialNotInProfile
        case splitTabNotInSpace
        case splitTabInMultipleSplits
        case invalidSplitTabCount
        case invalidSplitFractions
        case invalidURL
        case invalidFrame
    }

    static let schemaVersion = 2
    static let maximumWindowCount = 32
    static let maximumTabCount = 256
    static let maximumEssentialsPerProfile = 48
    static let maximumEncodedBytes = 2 * 1024 * 1024
    static let minimumSplitTabCount = 2
    static let maximumSplitTabCount = 4
    static let minimumPaneFraction = 0.07

    /// The fixed Personal profile, same ID as on iOS.
    static let personalProfileID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    // Sidecar-only metadata. Never encoded into the strict schema-2 JSON.
    var interactionStates: [UUID: SessionInteractionState] = [:]
    /// The sessions' folders, kept in `session.json.folders` (mac-sidebar-folders F4).
    var folders = SessionFolders()

    let windows: [Session2Window]
    let spaces: [Session2SpaceState]
    let essentials: [Session2ProfileEssentials]

    init(windows: [Session2Window], spaces: [Session2SpaceState], essentials: [Session2ProfileEssentials]) throws {
        try Self.check(windows: windows, spaces: spaces, essentials: essentials)
        self.windows = windows
        self.spaces = spaces
        self.essentials = essentials
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.schemaVersion else {
            throw Session2Error.unsupportedVersion(version)
        }
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["schemaVersion", "windows", "spaces", "essentials"])
        try self.init(
            windows: container.decode([Session2Window].self, forKey: .windows),
            spaces: container.decode([Session2SpaceState].self, forKey: .spaces),
            essentials: container.decode([Session2ProfileEssentials].self, forKey: .essentials)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schemaVersion, forKey: .schemaVersion)
        try container.encode(windows, forKey: .windows)
        try container.encode(spaces, forKey: .spaces)
        try container.encode(essentials, forKey: .essentials)
    }

    static func decoded(from data: Data) throws -> SessionSnapshot2 {
        if data.count > maximumEncodedBytes {
            throw Session2Error.oversize
        }
        do {
            let value = try JSONDecoder().decode(SessionSnapshot2.self, from: data)
            // What decodes within the limit must also re-encode within it.
            _ = try value.encodedData()
            return value
        } catch let error as Session2Error {
            throw error
        } catch {
            throw Session2Error.malformed
        }
    }

    func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        // Without slash escaping the canonical size never exceeds the on-disk size of
        // what was decoded, so a document within the limit always re-encodes within it.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        if data.count > Self.maximumEncodedBytes {
            throw Session2Error.oversize
        }
        return data
    }

    private static func check(
        windows: [Session2Window],
        spaces: [Session2SpaceState],
        essentials: [Session2ProfileEssentials]
    ) throws {
        if windows.count > maximumWindowCount {
            throw Session2Error.invalidSnapshot(.tooManyWindows)
        }
        var ids: Set<UUID> = []
        var tabCount = 0
        var essentialIDsByProfile: [UUID: Set<UUID>] = [:]
        for entry in essentials {
            guard essentialIDsByProfile[entry.profileID] == nil else {
                throw Session2Error.invalidSnapshot(.duplicateEssentialsProfile)
            }
            var perProfile: Set<UUID> = []
            for essential in entry.essentials {
                tabCount += 1
                if tabCount > maximumTabCount {
                    throw Session2Error.invalidSnapshot(.tooManyTabs)
                }
                guard ids.insert(essential.id).inserted else {
                    throw Session2Error.invalidSnapshot(.duplicateIdentifier)
                }
                perProfile.insert(essential.id)
            }
            essentialIDsByProfile[entry.profileID] = perProfile
        }
        var windowSpaces: Set<Session2SpaceRef> = []
        // Every named-space reference, from windows and from space states, registered by
        // group ID. Repeated references are fine when they agree on the profile.
        var groupOwner: [UUID: UUID] = [:]
        for window in windows {
            guard ids.insert(window.id).inserted else {
                throw Session2Error.invalidSnapshot(.duplicateIdentifier)
            }
            guard windowSpaces.insert(window.space).inserted else {
                throw Session2Error.invalidSnapshot(.duplicateSpaceWindow)
            }
            if let essentialID = window.selectedEssentialID {
                guard essentialIDsByProfile[window.space.profileID]?.contains(essentialID) == true else {
                    throw Session2Error.invalidSnapshot(.selectedEssentialNotInProfile)
                }
            }
            if case let .named(profileID, groupID) = window.space {
                try register(group: groupID, owner: profileID, into: &groupOwner)
            }
        }
        var spaceRefs: Set<Session2SpaceRef> = []
        for space in spaces {
            guard spaceRefs.insert(space.space).inserted else {
                throw Session2Error.invalidSnapshot(.duplicateSpaceState)
            }
            if case let .named(profileID, groupID) = space.space {
                try register(group: groupID, owner: profileID, into: &groupOwner)
            }
            for tab in space.tabs {
                tabCount += 1
                if tabCount > maximumTabCount {
                    throw Session2Error.invalidSnapshot(.tooManyTabs)
                }
                guard ids.insert(tab.id).inserted else {
                    throw Session2Error.invalidSnapshot(.duplicateIdentifier)
                }
            }
            for tab in space.pinnedTabs {
                tabCount += 1
                if tabCount > maximumTabCount {
                    throw Session2Error.invalidSnapshot(.tooManyTabs)
                }
                guard ids.insert(tab.id).inserted else {
                    throw Session2Error.invalidSnapshot(.duplicateIdentifier)
                }
            }
            for split in space.splits {
                guard ids.insert(split.id).inserted else {
                    throw Session2Error.invalidSnapshot(.duplicateIdentifier)
                }
            }
        }
        // A named space's group ID is a document identifier too: it must not collide
        // with any window, tab, pinned tab, split, or essential ID.
        for groupID in groupOwner.keys where ids.contains(groupID) {
            throw Session2Error.invalidSnapshot(.duplicateIdentifier)
        }
    }

    private static func register(group: UUID, owner: UUID, into groupOwner: inout [UUID: UUID]) throws {
        if let existing = groupOwner[group] {
            // A tab group belongs to exactly one profile.
            guard existing == owner else {
                throw Session2Error.invalidSnapshot(.duplicateIdentifier)
            }
        } else {
            groupOwner[group] = owner
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, windows, spaces, essentials
    }
}

/// Committed-URL fields for schema-2 types. Validation matches `SessionTab`:
/// http or https with a non-empty host and no userinfo; the value is not rewritten.
private enum Session2URLCoding {
    static func check(_ url: URL?) throws {
        if let url, !SessionTab.isCommittedWebURL(url) {
            throw Session2Error.invalidSnapshot(.invalidURL)
        }
    }

    static func decodeRequired<K: CodingKey>(from container: KeyedDecodingContainer<K>, key: K) throws -> URL {
        let raw = try container.decode(String.self, forKey: key)
        guard let url = URL(string: raw), SessionTab.isCommittedWebURL(url) else {
            throw Session2Error.invalidSnapshot(.invalidURL)
        }
        return url
    }

    static func decodeOptional<K: CodingKey>(from container: KeyedDecodingContainer<K>, key: K) throws -> URL? {
        guard container.contains(key) else {
            return nil
        }
        if try container.decodeNil(forKey: key) {
            return nil
        }
        return try decodeRequired(from: container, key: key)
    }
}

/// Opaque WebKit bytes; URL and profile bind them to the tab that captured them.
struct SessionInteractionState: Codable, Equatable, Sendable {
    static let maximumTabBytes = 256 * 1024
    static let maximumTotalBytes = 4 * 1024 * 1024
    let data: Data
    let url: URL
    let profileID: UUID
    let touched: Date

    static func bounded(_ states: [UUID: Self]) -> [UUID: Self] {
        var remaining = maximumTotalBytes
        var result: [UUID: Self] = [:]
        for (id, state) in states.sorted(by: {
            $0.value.touched == $1.value.touched
                ? $0.key.uuidString < $1.key.uuidString : $0.value.touched > $1.value.touched
        }) {
            guard !state.data.isEmpty, state.data.count <= maximumTabBytes,
                  SessionTab.isCommittedWebURL(state.url) else { continue }
            // Once the next newest state cannot fit, every older state is evicted.
            guard state.data.count <= remaining else { break }
            remaining -= state.data.count
            result[id] = state
        }
        return result
    }
}
