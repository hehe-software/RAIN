// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels

/// Reads a Chromium browser's folder (Chrome, Brave, Vivaldi, Edge and the like): profile
/// names from `Local State`, and each profile's bookmarks and history. Nothing signed in,
/// no passwords, no cookies: those files are never opened.
public enum ChromiumBrowserReader {
    public static let marker = "Local State"

    static let bookmarksLimit = 32 << 20
    static let itemLimit = 20_000
    static let depthLimit = 32

    /// Reads the folder the user chose as `browser`'s. A profile with neither bookmarks nor
    /// history is left out.
    public static func read(_ folder: ImportFolder, browser: ImportedBrowser, isCancelled: @Sendable () -> Bool = { false }) throws -> ImportedBrowserData {
        guard folder.contains(marker) else { throw BrowserFolderError.wrongFolder }
        var notes = Notes()
        let names = ChromiumData.profileNames(folder, localState: marker)
        // The profiles Local State names that have bookmarks or history here, and any Default
        // or Profile N folder. (`contains` checks files, so a profile is found by its files.)
        var ids = Set(names.keys.filter { id in
            ChromiumData.safeFolderName(id) && (folder.contains("\(id)/Bookmarks") || folder.contains("\(id)/History"))
        })
        for entry in folder.entries(in: "") where (entry == "Default" || entry.hasPrefix("Profile ")) && ChromiumData.safeFolderName(entry) {
            ids.insert(entry)
        }
        let ordered = ids.sorted { a, b in
            if a == "Default" || b == "Default" { return a == "Default" && b != "Default" }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
        var profiles: [ImportedProfile] = []
        for id in ordered {
            if isCancelled() { throw BrowserFolderError.cancelled }
            let bookmarks = readBookmarks(folder, profile: id, notes: &notes)
            let history = ChromiumData.readHistory(folder, path: "\(id)/History", notes: &notes, isCancelled: isCancelled) ?? []
            guard !bookmarks.isEmpty || !history.isEmpty else { continue }
            profiles.append(ImportedProfile(
                id: id,
                name: names[id] ?? id,
                isDefault: id == "Default",
                spaces: [],
                favorites: [],
                library: ImportBatch(
                    source: .browserFolder(browserID: browser.id),
                    bookmarks: bookmarks,
                    readingList: [],
                    historyByProfile: history.isEmpty ? [:] : ["": history],
                    skipped: []
                )
            ))
        }
        if isCancelled() { throw BrowserFolderError.cancelled }
        return ImportedBrowserData(browser: browser, profiles: profiles, notes: notes.list)
    }

    /// A profile's bookmarks. The bar's are at the top level; the other roots' ("Other
    /// bookmarks", "Mobile bookmarks") carry the root's name as their first folder.
    static func readBookmarks(_ folder: ImportFolder, profile: String, notes: inout Notes) -> [ImportedBookmark] {
        let path = "\(profile)/Bookmarks"
        guard folder.contains(path) else { return [] }
        guard let data = try? folder.read(path, maxBytes: bookmarksLimit),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = top["roots"] as? [String: Any]
        else {
            notes.add(.unreadableFile, detail: "Bookmarks")
            return []
        }
        var out: [ImportedBookmark] = []
        var seen = 0
        var cut = false
        func walk(_ node: [String: Any], path: [String], depth: Int) {
            guard let children = node["children"] as? [Any] else { return }
            guard depth < depthLimit else {
                notes.add(.overLimit, detail: "depth")
                return
            }
            for case let child as [String: Any] in children {
                guard seen < itemLimit else {
                    if !cut { notes.add(.overLimit, detail: "items"); cut = true }
                    return
                }
                seen += 1
                switch child["type"] as? String {
                case "url":
                    guard let url = ChromiumData.page(child["url"] as? String) else {
                        notes.add(.unsupportedAddress)
                        continue
                    }
                    out.append(ImportedBookmark(
                        title: ChromiumData.text(child["name"] as? String, limit: ChromiumData.titleLimit) ?? "",
                        url: url,
                        folderPath: path,
                        addedAt: date(child["date_added"])
                    ))
                case "folder":
                    let name = ChromiumData.text(child["name"] as? String, limit: ChromiumData.titleLimit) ?? "Folder"
                    walk(child, path: path + [name], depth: depth + 1)
                default:
                    continue
                }
            }
        }
        for (key, named) in [("bookmark_bar", false), ("other", true), ("synced", true)] {
            guard let root = roots[key] as? [String: Any] else { continue }
            let name = named ? ChromiumData.text(root["name"] as? String, limit: ChromiumData.titleLimit) : nil
            walk(root, path: name.map { [$0] } ?? [], depth: 0)
        }
        return out
    }

    /// `date_added`: microseconds since 1601, as a string. Nil when missing or zero.
    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, let microseconds = Int64(text), microseconds > 0 else { return nil }
        return ChromiumData.chromiumDate(microseconds)
    }
}
