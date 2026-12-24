// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// How the sidebar file is walked (the id-and-object lists, a container label written as a
// string or an object, a profile written as default or custom, addresses without
// passwords) is adapted from Search's `ImportArc.swift`: Search's licence follows.
//
// MIT License
//
// Copyright (c) 2026 Office Commun
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation
import RaindropModels

/// Reads Arc's folder (`~/Library/Application Support/Arc` on a Mac): the sidebar in
/// `StorableSidebar.json` (spaces with their pinned and Today trees, folders, split views and
/// favorites, by profile), which folders are open in `StorableWindows.json`, the profile names
/// in `User Data/Local State`, and each profile's `History`. Nothing signed in, no passwords,
/// no cookies, nothing from Arc's archive.
public enum ArcBrowserReader {
    public static let browser = ImportedBrowser(id: "arc", name: "Arc")
    public static let marker = "StorableSidebar.json"
    static let windowsFile = "StorableWindows.json"

    static let sidebarLimit = 32 << 20
    static let windowsLimit = 16 << 20
    static let itemLimit = 20_000
    static let depthLimit = 32
    static let titleLimit = ChromiumData.titleLimit

    /// Reads the folder the user chose. Falls back to the newest dated sidebar backup when
    /// the live file doesn't read (Arc rewrites it while running), and says so in `notes`.
    public static func read(_ folder: ImportFolder, isCancelled: @Sendable () -> Bool = { false }) throws -> ImportedBrowserData {
        guard folder.contains(marker) else { throw BrowserFolderError.wrongFolder }
        var notes = Notes()
        let windows = windowFolders(folder)
        var parsed: Sidebar?
        if let data = try? folder.read(marker, maxBytes: sidebarLimit) {
            parsed = parseSidebar(data, windows: windows, notes: &notes)
        }
        if parsed == nil {
            let backups = folder.entries(in: "").filter { $0.hasPrefix("StorableSidebar.") && $0.hasSuffix(".json") && $0 != marker }
            for name in backups.sorted().reversed() {
                guard let data = try? folder.read(name, maxBytes: sidebarLimit), let sidebar = parseSidebar(data, windows: windows, notes: &notes) else { continue }
                parsed = sidebar
                notes.add(.usedBackup, detail: name)
                break
            }
        }
        guard let sidebar = parsed else { throw BrowserFolderError.unreadableFile(name: marker) }
        if isCancelled() { throw BrowserFolderError.cancelled }

        let names = profileNames(folder)
        var folders = Set(sidebar.spaces.map(\.profile)).union(sidebar.favorites.keys)
        if folders.isEmpty { folders = ["Default"] }
        let ordered = folders.sorted { ($0 == "Default" ? "" : $0) < ($1 == "Default" ? "" : $1) }
        var profiles: [ImportedProfile] = []
        for profile in ordered {
            if isCancelled() { throw BrowserFolderError.cancelled }
            let history = readHistory(folder, profile: profile, notes: &notes, isCancelled: isCancelled)
            let library = history.map {
                ImportBatch(source: .browserFolder(browserID: browser.id), bookmarks: [], readingList: [], historyByProfile: ["": $0], skipped: [])
            }
            profiles.append(ImportedProfile(
                id: profile,
                name: names[profile] ?? (profile == "Default" ? "Default" : profile),
                isDefault: profile == "Default",
                spaces: sidebar.spaces.filter { $0.profile == profile }.map(\.space),
                favorites: sidebar.favorites[profile] ?? [],
                library: library
            ))
        }
        return ImportedBrowserData(browser: browser, profiles: profiles, notes: notes.list)
    }

    // MARK: - Sidebar

    struct Sidebar {
        var spaces: [(profile: String, space: ImportedSpace)]
        var favorites: [String: [ImportedTab]]
    }

    /// `windows` says which folders Arc's windows have open; nil when Arc's window state didn't
    /// read, and then every folder comes open.
    static func parseSidebar(_ data: Data, windows: WindowFolders? = nil, notes: inout Notes) -> Sidebar? {
        // The container with the most spaces: a file can list a partial container first, which
        // read alone gives one space (the Meridian browser's Arc import met it, patch 0082).
        func spaceCount(_ container: [String: Any]) -> Int {
            ((container["spaces"] as? [Any]) ?? []).filter { $0 is [String: Any] }.count
        }
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let containers = (top["sidebar"] as? [String: Any])?["containers"] as? [Any],
              let main = containers.compactMap({ $0 as? [String: Any] }).filter({ $0["spaces"] != nil })
                  .max(by: { spaceCount($0) < spaceCount($1) })
        else { return nil }

        // `items` and `spaces` are flat lists of an id followed by its object; the objects
        // carry their own `id` too, so taking every object works for both forms.
        var items: [String: [String: Any]] = [:]
        for case let item as [String: Any] in (main["items"] as? [Any]) ?? [] {
            if let id = item["id"] as? String { items[id] = item }
        }
        // Window state that lists ids, none of them this sidebar's folders, has a shape Rain
        // doesn't know: every folder comes open rather than every one closed. Lists that are
        // all empty mean every folder is closed.
        let folderIDs = Set(items.compactMap { id, item in (item["data"] as? [String: Any])?["list"] != nil ? id : nil })
        let expanded = windows.flatMap { $0.listed.isEmpty || !$0.listed.isDisjoint(with: folderIDs) ? $0.open : nil }
        var walker = Walker(items: items, expanded: expanded)

        var spaces: [(profile: String, space: ImportedSpace)] = []
        for case let space as [String: Any] in (main["spaces"] as? [Any]) ?? [] {
            guard let id = space["id"] as? String else { continue }
            let profile = profileFolder(space["profile"])
            let iconType = (space["customInfo"] as? [String: Any])?["iconType"] as? [String: Any]
            let lists = [space["newContainerIDs"] as? [Any], space["containerIDs"] as? [Any]]
            let pinned = lists.lazy.compactMap { container("pinned", in: $0) }.first
            let unpinned = lists.lazy.compactMap { container("unpinned", in: $0) }.first
            spaces.append((profile, ImportedSpace(
                id: id,
                kind: .space,
                name: text(space["title"] as? String, limit: 300) ?? "",
                emoji: text(iconType?["emoji_v2"] as? String, limit: 16),
                iconName: text(iconType?["icon"] as? String, limit: 64),
                color: themeColor(space["customInfo"]),
                pinned: pinned.map { walker.nodes(under: $0, depth: 0) } ?? [],
                unpinned: unpinned.map { walker.nodes(under: $0, depth: 0) } ?? []
            )))
        }

        // Favorites: a profile value followed by its container's id.
        var favorites: [String: [ImportedTab]] = [:]
        let tops = (main["topAppsContainerIDs"] as? [Any]) ?? []
        for (index, entry) in tops.enumerated() where !(entry is String) && index + 1 < tops.count {
            guard let id = tops[index + 1] as? String else { continue }
            favorites[profileFolder(entry), default: []].append(contentsOf: walker.nodes(under: id, depth: 0).flatMap(\.tabs))
        }
        notes.merge(walker.notes)
        return Sidebar(spaces: spaces, favorites: favorites)
    }

    /// Walks items from a container down, each item once, within the depth and count limits.
    struct Walker {
        let items: [String: [String: Any]]
        var expanded: Set<String>?
        var taken = Set<String>()
        var total = 0
        var notes = Notes()

        mutating func nodes(under id: String, depth: Int) -> [ImportedNode] {
            guard let children = items[id]?["childrenIds"] as? [Any] else { return [] }
            guard depth < ArcBrowserReader.depthLimit else {
                notes.add(.overLimit, detail: "depth")
                return []
            }
            var out: [ImportedNode] = []
            for case let childID as String in children {
                guard total < ArcBrowserReader.itemLimit else {
                    notes.add(.overLimit, detail: "items")
                    break
                }
                guard taken.insert(childID).inserted, let item = items[childID], let data = item["data"] as? [String: Any] else { continue }
                total += 1
                if let tab = data["tab"] as? [String: Any] {
                    if let imported = self.tab(id: childID, item: item, tab: tab) { out.append(.tab(imported)) }
                } else if data["list"] != nil {
                    // Empty folders come too. A folder no Arc window lists as open is closed.
                    let inside = nodes(under: childID, depth: depth + 1)
                    let title = ArcBrowserReader.text(item["title"] as? String, limit: ArcBrowserReader.titleLimit) ?? "Folder"
                    let folded = expanded.map { !$0.contains(childID) } ?? false
                    out.append(.folder(ImportedFolder(id: childID, title: title, isFolded: folded, children: inside)))
                } else if let split = data["splitView"] as? [String: Any] {
                    let tabs = nodes(under: childID, depth: depth + 1).flatMap(\.tabs)
                    let orientation = (split["layoutOrientation"] as? String)?.lowercased()
                    let sideBySide: Bool? = orientation.map { $0.contains("horizontal") ? true : $0.contains("vertical") ? false : nil } ?? nil
                    switch tabs.count {
                    case 0: break
                    case 1: out.append(.tab(tabs[0]))
                    default: out.append(.split(ImportedSplit(id: childID, sideBySide: sideBySide, tabs: tabs)))
                    }
                } else {
                    let kind = data.keys.sorted().first ?? "none"
                    notes.add(.unknownItem, detail: String(kind.prefix(40)))
                    // Whatever it is, the tabs inside it still come.
                    out.append(contentsOf: nodes(under: childID, depth: depth + 1))
                }
            }
            return out
        }

        private mutating func tab(id: String, item: [String: Any], tab: [String: Any]) -> ImportedTab? {
            guard let url = ArcBrowserReader.page(tab["savedURL"] as? String) else {
                notes.add(.unsupportedAddress)
                return nil
            }
            let saved = ArcBrowserReader.text(tab["savedTitle"] as? String, limit: ArcBrowserReader.titleLimit)
            let custom = ArcBrowserReader.text(item["title"] as? String, limit: ArcBrowserReader.titleLimit)
            return ImportedTab(id: id, url: url, title: saved, customTitle: custom == saved ? nil : custom)
        }
    }

    /// The id after `label` in a space's list of containers. Arc has written the label as a
    /// string and, lately, as an object keyed by it.
    static func container(_ label: String, in list: [Any]?) -> String? {
        guard let list else { return nil }
        for (index, entry) in list.enumerated() where index + 1 < list.count {
            let matches = (entry as? String) == label || (entry as? [String: Any])?[label] != nil
            if matches, let id = list[index + 1] as? String { return id }
        }
        return nil
    }

    /// A space's colour from its Arc theme (`customInfo.windowTheme`): the theme's mid tone,
    /// else its shade, else its single background colour. A space without a theme, or with
    /// one Rain can't read, gets none, and the planner gives it a Rain colour and says so.
    static func themeColor(_ customInfo: Any?) -> ImportedColor? {
        let paths = [
            ["windowTheme", "primaryColorPalette", "midTone"],
            ["windowTheme", "primaryColorPalette", "shaded"],
            ["windowTheme", "background", "single", "_0", "style", "color", "_0", "blendedSingleColor", "_0", "color"],
        ]
        for path in paths {
            let found = path.reduce(customInfo as Any?) { ($0 as? [String: Any])?[$1] }
            guard let color = found as? [String: Any],
                  let red = (color["red"] as? NSNumber)?.doubleValue,
                  let green = (color["green"] as? NSNumber)?.doubleValue,
                  let blue = (color["blue"] as? NSNumber)?.doubleValue,
                  red.isFinite, green.isFinite, blue.isFinite
            else { continue }
            return ImportedColor(red: red, green: green, blue: blue)
        }
        return nil
    }

    // MARK: - Window state

    /// What Arc's windows say about folders: the ones open in some window, and every id any
    /// window lists at all (open, peeked or otherwise).
    struct WindowFolders: Equatable {
        var open: Set<String> = []
        var listed: Set<String> = []
    }

    /// Arc's window state (`StorableWindows.json`, `windows[].expandedItems`), from the live
    /// file, or from its newest dated backup only when the live file is missing or isn't JSON.
    /// Nil when no file reads, or when it has a shape Rain doesn't know: then every folder
    /// comes open.
    static func windowFolders(_ folder: ImportFolder) -> WindowFolders? {
        let backups = folder.entries(in: "").filter { $0.hasPrefix("StorableWindows.") && $0.hasSuffix(".json") && $0 != windowsFile }
        for name in [windowsFile] + backups.sorted().reversed() {
            guard let data = try? folder.read(name, maxBytes: windowsLimit),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            return parseWindows(object)
        }
        return nil
    }

    /// Arc writes each window's open folders as a folder's id followed by its state, as it
    /// writes its other id-keyed lists (one study of Arc's files saw `{"peeked": {"_0": [tab
    /// ids]}}`: a closed folder keeping its open tab in sight, so closed). A folder no window
    /// lists is closed. A bare list of ids, or an object keyed by id, reads too. Nil when no
    /// window carries the list, or a list holds no ids, or it is neither a list nor an object.
    static func parseWindows(_ object: Any) -> WindowFolders? {
        guard let windows = (object as? [String: Any])?["windows"] as? [Any] else { return nil }
        var found = WindowFolders()
        var carried = 0
        for case let window as [String: Any] in windows {
            guard let items = window["expandedItems"] else { continue }
            carried += 1
            switch items {
            case let list as [Any]:
                guard list.isEmpty || list.contains(where: { $0 is String }) else { return nil }
                var index = 0
                while index < list.count {
                    guard let id = list[index] as? String else { index += 1; continue }
                    let state = index + 1 < list.count && !(list[index + 1] is String) ? list[index + 1] : nil
                    found.listed.insert(id)
                    if isOpen(state) { found.open.insert(id) }
                    index += state == nil ? 1 : 2
                }
            case let byID as [String: Any]:
                for (id, state) in byID {
                    found.listed.insert(id)
                    if isOpen(state) { found.open.insert(id) }
                }
            default:
                return nil
            }
        }
        return carried > 0 ? found : nil
    }

    /// Open, unless the state says peeked, collapsed or false.
    private static func isOpen(_ state: Any?) -> Bool {
        switch state {
        case let number as NSNumber: number.boolValue
        case let object as [String: Any]: object["peeked"] == nil && object["collapsed"] == nil
        default: true
        }
    }

    /// `"Default"`, or the profile folder a space or favorites belong to:
    /// `{"default": …}` or `{"custom": {"_0": {"directoryBasename": …}}}`.
    static func profileFolder(_ value: Any?) -> String {
        guard let custom = (value as? [String: Any])?["custom"] as? [String: Any] else { return "Default" }
        let inner = (custom["_0"] as? [String: Any]) ?? custom
        guard let folder = inner["directoryBasename"] as? String, !folder.isEmpty, safeFolderName(folder) else { return "Default" }
        return folder
    }

    // MARK: - Profiles, history and values (shared with the other Chromium browsers)

    static func profileNames(_ folder: ImportFolder) -> [String: String] {
        ChromiumData.profileNames(folder, localState: "User Data/Local State")
    }

    static func readHistory(_ folder: ImportFolder, profile: String, notes: inout Notes, isCancelled: @Sendable () -> Bool) -> [ImportedHistoryVisit]? {
        guard safeFolderName(profile) else { return nil }
        return ChromiumData.readHistory(folder, path: "User Data/\(profile)/History", notes: &notes, isCancelled: isCancelled)
    }

    static func page(_ text: String?) -> URL? { ChromiumData.page(text) }
    static func text(_ value: String?, limit: Int) -> String? { ChromiumData.text(value, limit: limit) }
    static func safeFolderName(_ name: String) -> Bool { ChromiumData.safeFolderName(name) }
}

/// Counted notes, merged by kind and detail.
struct Notes {
    private var counts: [String: (kind: ImportNote.Kind, detail: String?, count: Int)] = [:]
    private var order: [String] = []

    mutating func add(_ kind: ImportNote.Kind, detail: String? = nil, count: Int = 1) {
        let key = kind.rawValue + "\u{1}" + (detail ?? "")
        if counts[key] == nil { order.append(key) }
        counts[key, default: (kind, detail, 0)].count += count
    }

    mutating func merge(_ other: Notes) {
        for key in other.order { if let entry = other.counts[key] { add(entry.kind, detail: entry.detail, count: entry.count) } }
    }

    var list: [ImportNote] { order.compactMap { counts[$0].map { ImportNote(kind: $0.kind, count: $0.count, detail: $0.detail) } } }
}
