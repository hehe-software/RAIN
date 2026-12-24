// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Netscape bookmarks HTML for one profile.
///
/// `browserBookmark` rows have no parent id and no folder table. A title is the
/// bookmark's title, even when it contains `" / "` (that text is how import keeps
/// a path readable). Export does not turn it into `<H3>` folders. Reading List
/// lives in `browserReadingList`; its reserved folder is not a bookmarks folder.
enum BookmarkHTMLExporter {
    static let suggestedFilename = "Rain Bookmarks.html"

    static func html(bookmarks: [BrowserLibraryStore.Bookmark]) -> String {
        var lines = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>",
        ]
        for bookmark in bookmarks where isExportable(bookmark.url) {
            lines.append(
                "<DT><A HREF=\"\(escape(bookmark.url.absoluteString))\"\(addDate(bookmark.created))>\(escape(bookmark.title))</A>"
            )
        }
        lines.append("</DL><p>")
        return lines.joined(separator: "\n") + "\n"
    }

    static func write(_ bookmarks: [BrowserLibraryStore.Bookmark], to url: URL) throws {
        try Data(html(bookmarks: bookmarks).utf8).write(to: url, options: .atomic)
    }

    /// http and https with a host and no embedded credentials. Everything else is left out.
    private static func isExportable(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parts.host,
              !host.isEmpty,
              parts.user == nil,
              parts.password == nil
        else { return false }
        return true
    }

    /// `Int64.init` traps when `seconds` is non-finite or outside the type.
    /// `Double(Int64.max)` rounds up to 2^63, which does not convert back, so the upper bound is exclusive.
    private static func addDate(_ date: Date) -> String {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite,
              seconds >= Double(Int64.min),
              seconds < Double(Int64.max)
        else { return "" }
        return " ADD_DATE=\"\(Int64(seconds))\""
    }

    private static func escape(_ text: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&quot;"
            case "'": escaped += "&#39;"
            default: escaped.append(character)
            }
        }
        return escaped
    }
}

/// Which profile File ▸ Export Bookmarks writes, and how the menu names it.
enum BookmarkExportProfile {
    /// The Bookmarks window's followed profile, otherwise the most recent browser profile.
    /// Nil when neither is a profile. Personal is returned only when that scope or window is Personal.
    static func profileID(followedScope: LibraryPanelScope, mostRecentProfileID: UUID?) -> UUID? {
        switch followedScope {
        case .profile(let id):
            return id
        case .privateWindow:
            return mostRecentProfileID
        }
    }

    /// "Export Bookmarks…" until more than one profile exists, then "Export Bookmarks (Work)…".
    static func menuTitle(profileName: String?, profileCount: Int) -> String {
        guard let name = namedProfile(profileName, profileCount: profileCount) else {
            return "Export Bookmarks…"
        }
        return "Export Bookmarks (\(name))…"
    }

    /// Nil until more than one profile exists. The save panel shows this line.
    static func panelMessage(profileName: String?, profileCount: Int) -> String? {
        guard let name = namedProfile(profileName, profileCount: profileCount) else { return nil }
        return "Bookmarks from \(name)."
    }

    private static func namedProfile(_ name: String?, profileCount: Int) -> String? {
        guard profileCount > 1, let name, !name.isEmpty else { return nil }
        return name
    }
}
