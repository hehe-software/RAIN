// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// The sessions' folders, in a file beside `session.json` (mac-sidebar-folders F4).
/// `session.json` stays schema 2 and lists every tab flat, so a build that doesn't know
/// this file still has every tab. Read leniently: unknown keys are ignored, a bad entry is
/// skipped, and anything unreadable, oversize or newer means no folders, never a lost tab.
struct SessionFolders: Equatable, Sendable {
    static let version = 1
    static let maximumBytes = 256 * 1024

    var spaces: [Session2SpaceRef: TabOutline] = [:]

    var isEmpty: Bool { spaces.values.allSatisfy { !$0.hasFolders } }

    // MARK: On disk: {"version": 1, "spaces": [{"space": ref, "nodes": [node]}]},
    // a node {"tab": id} or {"folder": {"id", "title", "folded", "nodes"}}.

    private struct File: Codable {
        var version: Int
        var spaces: [Lenient<Entry>]
    }

    private struct Entry: Codable {
        var space: Session2SpaceRef
        var nodes: [Lenient<Node>]
    }

    private struct Node: Codable {
        var tab: UUID?
        var folder: Folder?
    }

    private struct Folder: Codable {
        var id: UUID
        var title: String
        var folded: Bool?
        var nodes: [Lenient<Node>]?
    }

    /// A value that may fail to decode on its own, leaving the rest of the list.
    private struct Lenient<Value: Codable>: Codable {
        let value: Value?
        init(_ value: Value) { self.value = value }
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }

    func encoded() throws -> Data {
        func written(_ node: OutlineNode) -> Node {
            switch node {
            case let .tab(id): return Node(tab: id, folder: nil)
            case let .folder(folder, children):
                return Node(tab: nil, folder: Folder(id: folder.id, title: folder.title, folded: folder.isFolded,
                                                     nodes: children.map { Lenient(written($0)) }))
            }
        }
        let entries = spaces
            .filter { $0.value.hasFolders }
            .sorted { $0.key.sortKey < $1.key.sortKey }
            .map { Lenient(Entry(space: $0.key, nodes: $0.value.nodes.map { Lenient(written($0)) })) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(File(version: Self.version, spaces: entries))
    }

    /// The folders in `data`, or nil when it can't be trusted at all: unreadable, oversize,
    /// or written by a newer version.
    static func decoded(_ data: Data) -> SessionFolders? {
        guard data.count <= maximumBytes, let file = try? JSONDecoder().decode(File.self, from: data),
              file.version == version else { return nil }
        func outline(_ nodes: [Lenient<Node>]?, depth: Int) -> [OutlineNode] {
            (nodes ?? []).compactMap(\.value).compactMap { node in
                if let id = node.tab { return .tab(id) }
                guard let folder = node.folder, depth < 16 else { return nil }
                return .folder(TabFolder(id: folder.id, title: TabOutline.title(folder.title), isFolded: folder.folded ?? false),
                               outline(folder.nodes, depth: depth + 1))
            }
        }
        var result = SessionFolders()
        for entry in file.spaces.compactMap(\.value) where result.spaces[entry.space] == nil {
            result.spaces[entry.space] = TabOutline(nodes: outline(entry.nodes, depth: 0))
        }
        return result
    }

    /// Whether the file names a newer version: kept aside, not overwritten.
    static func isNewer(_ data: Data) -> Bool {
        struct Version: Decodable { var version: Int }
        guard let found = try? JSONDecoder().decode(Version.self, from: data) else { return false }
        return found.version > version
    }
}

private extension Session2SpaceRef {
    /// A stable order for the file, so an unchanged outline writes the same bytes.
    var sortKey: String {
        switch self {
        case let .default(profileID): "0." + profileID.uuidString
        case let .named(profileID, groupID): "1." + profileID.uuidString + "." + groupID.uuidString
        }
    }
}
