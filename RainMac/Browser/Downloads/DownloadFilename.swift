// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Suggested download names, flattened so the saved file stays inside the destination directory.
enum DownloadFilename {
    /// Leaves room for a collision suffix (` 2`) inside a typical file-system name limit.
    static let maximumUTF8Bytes = 200

    /// Drops path separators and leading dots, then caps the length. An empty result becomes `download`.
    static func sanitized(_ suggested: String) -> String {
        var text = suggested.replacingOccurrences(of: "\\", with: "/")
        text = text.replacingOccurrences(of: "\0", with: "")
        if let slash = text.lastIndex(of: "/") {
            text = String(text[text.index(after: slash)...])
        }
        text = String(text.unicodeScalars.filter { scalar in
            scalar.value >= 32 && scalar.value != 127 && scalar != "/"
        })
        while text.first == "." || text.first == " " {
            text.removeFirst()
        }
        while text.last == " " || text.last == "." {
            text.removeLast()
        }
        if text.isEmpty {
            text = "download"
        }
        return capped(text, limit: maximumUTF8Bytes)
    }

    /// `name.ext` then `name 2.ext`, `name 3.ext`, using the last path extension.
    static func unique(preferred: String, isTaken: (String) -> Bool) -> String {
        let base = sanitized(preferred)
        if !isTaken(base) {
            return base
        }
        let parts = split(base)
        var number = 2
        while number < 10_000 {
            let candidate = fit(stem: parts.stem, suffix: " \(number)", ext: parts.ext)
            if !isTaken(candidate) {
                return candidate
            }
            number += 1
        }
        return fit(stem: parts.stem, suffix: " \(UUID().uuidString)", ext: parts.ext)
    }

    /// The file URL for `name` inside `directory`, or nil when it would escape that directory.
    static func fileURL(name: String, in directory: URL) -> URL? {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.hasPrefix(".") else {
            return nil
        }
        let folder = directory.standardizedFileURL
        let file = folder.appendingPathComponent(name, isDirectory: false).standardizedFileURL
        let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        guard file.deletingLastPathComponent().path == folder.path, file.path.hasPrefix(prefix) else {
            return nil
        }
        return file
    }

    private static func split(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return (name, "")
        }
        let ext = String(name[dot...])
        let stem = String(name[..<dot])
        guard !stem.isEmpty else { return (name, "") }
        return (stem, ext)
    }

    private static func fit(stem: String, suffix: String, ext: String) -> String {
        let limit = maximumUTF8Bytes
        var stem = stem
        let reserved = suffix.utf8.count + ext.utf8.count
        let stemLimit = max(1, limit - reserved)
        stem = capped(stem, limit: stemLimit)
        if stem.isEmpty {
            stem = "download"
        }
        return stem + suffix + ext
    }

    private static func capped(_ name: String, limit: Int) -> String {
        guard name.utf8.count > limit else { return name }
        var result = ""
        result.reserveCapacity(name.count)
        for character in name {
            let next = result + String(character)
            if next.utf8.count > limit {
                break
            }
            result = next
        }
        return result.isEmpty ? "download" : result
    }
}
