// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// `page` (web addresses only, without any user name or password) and the profile names read
// from `Local State` are adapted from Search's `ImportArc.swift`, moved here from
// `ArcBrowserReader.swift` to be shared: Search's licence follows.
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

/// What every Chromium browser keeps the same way, Arc included: profile names in
/// `Local State`, and each profile's `History` database. Shared by the browser readers.
enum ChromiumData {
    static let localStateLimit = 16 << 20
    static let historyLimit = 512 << 20
    static let historyRows = 10_000
    static let titleLimit = 2_048
    static let urlLimit = 8 * 1024

    /// The browser's names for its profiles, by folder ("Profile 1" → "Work"), from the
    /// `Local State` file at `path`. Only names are read.
    static func profileNames(_ folder: ImportFolder, localState path: String) -> [String: String] {
        guard let data = try? folder.read(path, maxBytes: localStateLimit),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (top["profile"] as? [String: Any])?["info_cache"] as? [String: Any]
        else { return [:] }
        var names: [String: String] = [:]
        for (profile, info) in cache {
            if let name = text((info as? [String: Any])?["name"] as? String, limit: 60) { names[profile] = name }
        }
        return names
    }

    /// The newest pages of a profile's `History` database at `path`, read from a copy.
    static func readHistory(_ folder: ImportFolder, path: String, notes: inout Notes, isCancelled: @Sendable () -> Bool) -> [ImportedHistoryVisit]? {
        guard folder.contains(path) else { return nil }
        do {
            let db = try ImportSQLite(copying: path, from: folder, maxBytes: historyLimit)
            guard db.hasTable("urls") else { return nil }
            var visits: [ImportedHistoryVisit] = []
            try db.rows("SELECT url, title, visit_count, last_visit_time FROM urls WHERE hidden = 0 ORDER BY last_visit_time DESC LIMIT \(historyRows)") { row in
                if visits.count % 1_000 == 0, isCancelled() { return false }
                guard let url = page(row.text(0)) else { return true }
                visits.append(ImportedHistoryVisit(
                    url: url,
                    title: text(row.text(1), limit: titleLimit),
                    visitCount: max(1, Int(clamping: row.int64(2))),
                    lastVisit: chromiumDate(row.int64(3))
                ))
                return true
            }
            if isCancelled() { return nil }
            return visits
        } catch {
            notes.add(.unreadableFile, detail: "History")
            return nil
        }
    }

    /// Chromium times are microseconds since 1601-01-01 UTC.
    static func chromiumDate(_ microseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(microseconds) / 1_000_000 - 11_644_473_600)
    }

    /// A web address, http or https only, without any user name or password in it.
    static func page(_ text: String?) -> URL? {
        guard let text, text.utf8.count <= urlLimit, var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https", parts.host?.isEmpty == false
        else { return nil }
        parts.user = nil
        parts.password = nil
        return parts.url
    }

    static func text(_ value: String?, limit: Int) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    /// A profile folder name can't climb out of its root.
    static func safeFolderName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && !name.contains("/") && name != "." && name != ".."
    }
}
