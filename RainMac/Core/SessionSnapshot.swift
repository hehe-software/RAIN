// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Failures from reading or publishing a normal-session file.
/// `unsupportedVersion` means the file named a schema this build does not read.
/// `malformed` means it is not a readable versioned object at all.
enum SessionStoreError: Error, Equatable, Sendable {
    case malformed
    case unsupportedVersion(Int)
    case oversize
    case invalidSnapshot(SessionSnapshot.Invalidity)
    /// Schema-2 invariant failure, folded from `Session2Error.invalidSnapshot`.
    case invalidSnapshot2(SessionSnapshot2.Invalidity)
    case readFailed(code: Int)
    case writeFailed(code: Int)
    /// `cancelPending()` dropped the write before the file was replaced.
    case cancelled

    static func normalize(_ error: Error) -> SessionStoreError {
        if let error = error as? SessionStoreError {
            return error
        }
        if let error = error as? Session2Error {
            switch error {
            case .malformed:
                return .malformed
            case .unsupportedVersion(let version):
                return .unsupportedVersion(version)
            case .oversize:
                return .oversize
            case .invalidSnapshot(let reason):
                return .invalidSnapshot2(reason)
            }
        }
        return .writeFailed(code: (error as NSError).code)
    }
}

/// Window origin and size in screen points.
/// Origins are finite and within ±`maximumOriginMagnitude`.
/// Width and height are finite and from `minimumDimension` through `maximumDimension`.
struct SessionWindowFrame: Codable, Equatable, Sendable {
    static let minimumDimension: Double = 1
    static let maximumDimension: Double = 100_000
    static let maximumOriginMagnitude: Double = 1_000_000

    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else {
            throw SessionStoreError.invalidSnapshot(.invalidFrame)
        }
        guard abs(x) <= Self.maximumOriginMagnitude, abs(y) <= Self.maximumOriginMagnitude else {
            throw SessionStoreError.invalidSnapshot(.invalidFrame)
        }
        guard width >= Self.minimumDimension, height >= Self.minimumDimension,
              width <= Self.maximumDimension, height <= Self.maximumDimension else {
            throw SessionStoreError.invalidSnapshot(.invalidFrame)
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["x", "y", "width", "height"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            x: try container.decode(Double.self, forKey: .x),
            y: try container.decode(Double.self, forKey: .y),
            width: try container.decode(Double.self, forKey: .width),
            height: try container.decode(Double.self, forKey: .height)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
    }

    private enum CodingKeys: String, CodingKey {
        case x, y, width, height
    }
}

/// One ordered tab. `url` is nil when nothing has committed.
struct SessionTab: Codable, Equatable, Sendable {
    let id: UUID
    let url: URL?

    init(id: UUID, url: URL? = nil) throws {
        if let url, !Self.isCommittedWebURL(url) {
            throw SessionStoreError.invalidSnapshot(.invalidURL)
        }
        self.id = id
        self.url = url
    }

    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["id", "url"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let url: URL?
        if container.contains(.url) {
            if try container.decodeNil(forKey: .url) {
                url = nil
            } else {
                let raw = try container.decode(String.self, forKey: .url)
                guard let parsed = URL(string: raw), Self.isCommittedWebURL(parsed) else {
                    throw SessionStoreError.invalidSnapshot(.invalidURL)
                }
                url = parsed
            }
        } else {
            url = nil
        }
        self.id = id
        self.url = url
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        if let url {
            try container.encode(url.absoluteString, forKey: .url)
        }
    }

    /// http or https with a non-empty host and no userinfo. The value is not rewritten.
    static func isCommittedWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = url.host(percentEncoded: false), !host.isEmpty else {
            return false
        }
        if let user = url.user(percentEncoded: false), !user.isEmpty {
            return false
        }
        if url.password(percentEncoded: false) != nil {
            return false
        }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case id, url
    }
}

/// One native tab group. Tabs are ordered; selection is a tab in this group.
struct SessionGroup: Codable, Equatable, Sendable {
    let id: UUID
    let frame: SessionWindowFrame?
    let tabs: [SessionTab]
    let selectedTabID: UUID

    init(id: UUID, frame: SessionWindowFrame? = nil, tabs: [SessionTab], selectedTabID: UUID) throws {
        if tabs.isEmpty {
            throw SessionStoreError.invalidSnapshot(.emptyGroup)
        }
        var seen: Set<UUID> = [id]
        var selectedFound = false
        for tab in tabs {
            guard seen.insert(tab.id).inserted else {
                throw SessionStoreError.invalidSnapshot(.duplicateIdentifier)
            }
            if tab.id == selectedTabID {
                selectedFound = true
            }
        }
        guard selectedFound else {
            throw SessionStoreError.invalidSnapshot(.selectedTabNotInGroup)
        }
        self.id = id
        self.frame = frame
        self.tabs = tabs
        self.selectedTabID = selectedTabID
    }

    init(from decoder: Decoder) throws {
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["id", "frame", "tabs", "selectedTabID"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let frame = try container.decodeIfPresent(SessionWindowFrame.self, forKey: .frame)
        let tabs = try container.decode([SessionTab].self, forKey: .tabs)
        let selectedTabID = try container.decode(UUID.self, forKey: .selectedTabID)
        try self.init(id: id, frame: frame, tabs: tabs, selectedTabID: selectedTabID)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(frame, forKey: .frame)
        try container.encode(tabs, forKey: .tabs)
        try container.encode(selectedTabID, forKey: .selectedTabID)
    }

    private enum CodingKeys: String, CodingKey {
        case id, frame, tabs, selectedTabID
    }
}

/// Schema 1 normal-session snapshot. Groups stay in stored order.
/// An empty group list is valid. A group that exists has at least one tab.
struct SessionSnapshot: Codable, Equatable, Sendable {
    enum Invalidity: Equatable, Sendable {
        case tooManyGroups
        case tooManyTabs
        case emptyGroup
        case duplicateIdentifier
        case selectedTabNotInGroup
        case invalidURL
        case invalidFrame
    }

    static let schemaVersion = 1
    static let maximumGroupCount = 32
    /// Tabs across every group, not per group.
    static let maximumTabCount = 256
    static let maximumEncodedBytes = 2 * 1024 * 1024

    let groups: [SessionGroup]

    init(groups: [SessionGroup]) throws {
        try Self.check(groups)
        self.groups = groups
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.schemaVersion else {
            throw SessionStoreError.unsupportedVersion(version)
        }
        try JSONObjectKeys.rejectUnknown(in: decoder, allowed: ["schemaVersion", "groups"])
        let groups = try container.decode([SessionGroup].self, forKey: .groups)
        try self.init(groups: groups)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schemaVersion, forKey: .schemaVersion)
        try container.encode(groups, forKey: .groups)
    }

    static func decoded(from data: Data) throws -> SessionSnapshot {
        if data.count > maximumEncodedBytes {
            throw SessionStoreError.oversize
        }
        do {
            return try JSONDecoder().decode(SessionSnapshot.self, from: data)
        } catch let error as SessionStoreError {
            throw error
        } catch {
            throw SessionStoreError.malformed
        }
    }

    func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(self)
        } catch let error as SessionStoreError {
            throw error
        } catch {
            throw SessionStoreError.normalize(error)
        }
        if data.count > Self.maximumEncodedBytes {
            throw SessionStoreError.oversize
        }
        return data
    }

    private static func check(_ groups: [SessionGroup]) throws {
        if groups.count > maximumGroupCount {
            throw SessionStoreError.invalidSnapshot(.tooManyGroups)
        }
        var seen: Set<UUID> = []
        seen.reserveCapacity(groups.count)
        var tabCount = 0
        for group in groups {
            guard seen.insert(group.id).inserted else {
                throw SessionStoreError.invalidSnapshot(.duplicateIdentifier)
            }
            if group.tabs.isEmpty {
                throw SessionStoreError.invalidSnapshot(.emptyGroup)
            }
            var selectedFound = false
            for tab in group.tabs {
                tabCount += 1
                if tabCount > maximumTabCount {
                    throw SessionStoreError.invalidSnapshot(.tooManyTabs)
                }
                guard seen.insert(tab.id).inserted else {
                    throw SessionStoreError.invalidSnapshot(.duplicateIdentifier)
                }
                if tab.id == group.selectedTabID {
                    selectedFound = true
                }
            }
            if !selectedFound {
                throw SessionStoreError.invalidSnapshot(.selectedTabNotInGroup)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, groups
    }
}

enum JSONObjectKeys {
    static func rejectUnknown(in decoder: Decoder, allowed: Set<String>) throws {
        let container = try decoder.container(keyedBy: Key.self)
        for key in container.allKeys where !allowed.contains(key.stringValue) {
            throw SessionStoreError.malformed
        }
    }

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            intValue = nil
        }

        init?(intValue: Int) {
            stringValue = "\(intValue)"
            self.intValue = intValue
        }
    }
}
