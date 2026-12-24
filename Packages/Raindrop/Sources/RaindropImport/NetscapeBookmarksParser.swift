// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels

public struct ParsedNetscapeBookmarks: Sendable, Equatable {
    public let bookmarks: [ImportedBookmark]
    public let readingList: [ImportedReadingListItem]
    public let skipped: [SkippedItem]

    public init(
        bookmarks: [ImportedBookmark],
        readingList: [ImportedReadingListItem],
        skipped: [SkippedItem]
    ) {
        self.bookmarks = bookmarks
        self.readingList = readingList
        self.skipped = skipped
    }
}

/// Tolerant scan of a Netscape bookmarks file.
///
/// The file is HTML, not XML: tags vary in case, `</DT>` is often missing,
/// and Firefox may attach a large `ICON`. This parser never uses WebKit or `XMLParser`.
public enum NetscapeBookmarksParser {
    public static func parse(_ html: String) -> ParsedNetscapeBookmarks {
        var parser = Parser(html: html)
        return parser.parse()
    }
}

private struct Folder {
    var name: String?
    var isReadingList: Bool
}

private struct Parser {
    let html: String
    var index: String.Index
    var pending: Folder?
    var stack: [Folder] = []
    var bookmarks: [ImportedBookmark] = []
    var readingList: [ImportedReadingListItem] = []
    var skipped: [SkippedItem] = []

    init(html: String) {
        self.html = html
        self.index = html.startIndex
    }

    mutating func parse() -> ParsedNetscapeBookmarks {
        while index < html.endIndex {
            if html[index] != "<" {
                skipUntilTag()
                continue
            }
            if consumePrefix("<!--") {
                skipComment()
                continue
            }
            if consumePrefix("<!") || consumePrefix("<?") {
                skipUntil(">")
                continue
            }
            guard let tag = readTag() else { break }
            switch tag.name {
            case "dl":
                if tag.isClosing {
                    pending = nil
                    if !stack.isEmpty { stack.removeLast() }
                } else if let folder = pending {
                    stack.append(folder)
                    pending = nil
                } else {
                    stack.append(Folder(name: nil, isReadingList: stack.contains { $0.isReadingList }))
                }
            case "h3" where !tag.isClosing:
                let title = readText()
                let identified = tag.attributes["id"] == Self.readingListID || title == Self.readingListID
                let inherited = stack.contains { $0.isReadingList }
                pending = Folder(name: title, isReadingList: identified || inherited)
            case "a" where !tag.isClosing:
                // An `<H3>` that never got its `<DL>` does not wrap the next link.
                pending = nil
                let title = readText()
                recordLink(href: tag.attributes["href"], addedAt: tag.attributes["add_date"], title: title)
            default:
                break
            }
        }
        return ParsedNetscapeBookmarks(
            bookmarks: bookmarks,
            readingList: readingList,
            skipped: skipped
        )
    }

    private static let readingListID = "com.apple.ReadingList"
    private static let keptAttributes: Set<String> = ["href", "add_date", "id"]

    private mutating func recordLink(href: String?, addedAt rawDate: String?, title: String) {
        guard let href else {
            skipped.append(SkippedItem(reason: .invalidURL, entryName: nil))
            return
        }
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            skipped.append(SkippedItem(reason: .invalidURL, entryName: nil))
            return
        }
        guard scheme == "http" || scheme == "https" else {
            // Keep the scheme only. A `javascript:` or `data:` payload can be large.
            skipped.append(SkippedItem(reason: .unsupportedScheme(scheme + ":"), entryName: nil))
            return
        }
        guard url.host() != nil else {
            skipped.append(SkippedItem(reason: .invalidURL, entryName: nil))
            return
        }
        let addedAt = Self.date(fromUnixSeconds: rawDate)
        if stack.contains(where: \.isReadingList) {
            readingList.append(ImportedReadingListItem(
                title: title,
                url: url,
                addedAt: addedAt,
                summary: nil
            ))
            return
        }
        let path = stack.compactMap { folder -> String? in
            guard let name = folder.name, !name.isEmpty else { return nil }
            return name
        }
        bookmarks.append(ImportedBookmark(
            title: title,
            url: url,
            folderPath: path,
            addedAt: addedAt
        ))
    }

    private static func date(fromUnixSeconds raw: String?) -> Date? {
        guard let raw, let seconds = TimeInterval(raw), seconds.isFinite else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private mutating func skipUntilTag() {
        guard let next = html[index...].firstIndex(of: "<") else {
            index = html.endIndex
            return
        }
        index = next
    }

    private mutating func skipComment() {
        if let range = html.range(of: "-->", range: index..<html.endIndex) {
            index = range.upperBound
        } else {
            index = html.endIndex
        }
    }

    private mutating func skipUntil(_ marker: Character) {
        guard let next = html[index...].firstIndex(of: marker) else {
            index = html.endIndex
            return
        }
        index = html.index(after: next)
    }

    private mutating func consumePrefix(_ prefix: String) -> Bool {
        guard html[index...].hasPrefix(prefix) else { return false }
        index = html.index(index, offsetBy: prefix.count)
        return true
    }

    private struct Tag {
        var name: String
        var isClosing: Bool
        var attributes: [String: String]
    }

    private mutating func readTag() -> Tag? {
        guard index < html.endIndex, html[index] == "<" else { return nil }
        index = html.index(after: index)
        var isClosing = false
        if index < html.endIndex, html[index] == "/" {
            isClosing = true
            index = html.index(after: index)
        }
        let nameStart = index
        while index < html.endIndex, html[index].isLetter || html[index].isNumber {
            index = html.index(after: index)
        }
        guard nameStart < index else { return nil }
        let name = html[nameStart..<index].lowercased()
        var attributes: [String: String] = [:]
        while index < html.endIndex {
            skipSpace()
            guard index < html.endIndex else { break }
            let character = html[index]
            if character == ">" {
                index = html.index(after: index)
                break
            }
            if character == "/" {
                index = html.index(after: index)
                continue
            }
            if character == "<" { break }
            let attributeStart = index
            while index < html.endIndex, isAttributeName(html[index]) {
                index = html.index(after: index)
            }
            guard attributeStart < index else {
                index = html.index(after: index)
                continue
            }
            let attribute = html[attributeStart..<index].lowercased()
            skipSpace()
            var value = ""
            if index < html.endIndex, html[index] == "=" {
                index = html.index(after: index)
                skipSpace()
                let store = Self.keptAttributes.contains(attribute)
                value = readAttributeValue(store: store)
            }
            if Self.keptAttributes.contains(attribute) {
                attributes[attribute] = value
            }
        }
        return Tag(name: name, isClosing: isClosing, attributes: attributes)
    }

    /// `ICON` in a Firefox export can be a multi-megabyte data URL. Values we do not
    /// keep are scanned and discarded, not stored.
    private mutating func readAttributeValue(store: Bool) -> String {
        guard index < html.endIndex else { return "" }
        let quote = html[index]
        if quote == "\"" || quote == "'" {
            index = html.index(after: index)
            let start = index
            while index < html.endIndex, html[index] != quote {
                index = html.index(after: index)
            }
            let value = store ? decodeEntities(html[start..<index]) : ""
            if index < html.endIndex { index = html.index(after: index) }
            return value
        }
        let start = index
        while index < html.endIndex {
            let character = html[index]
            if character.isWhitespace || character == ">" { break }
            index = html.index(after: index)
        }
        return store ? decodeEntities(html[start..<index]) : ""
    }

    private mutating func readText() -> String {
        let start = index
        while index < html.endIndex, html[index] != "<" {
            index = html.index(after: index)
        }
        return decodeEntities(html[start..<index])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private mutating func skipSpace() {
        while index < html.endIndex, html[index].isWhitespace {
            index = html.index(after: index)
        }
    }

    private func isAttributeName(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "-" || character == ":"
    }
}

private let namedEntities: [String: Character] = [
    "amp": "&",
    "lt": "<",
    "gt": ">",
    "quot": "\"",
    "apos": "'",
    "nbsp": "\u{00A0}",
]

private func decodeEntities(_ raw: Substring) -> String {
    guard raw.contains("&") else { return String(raw) }
    var output = ""
    output.reserveCapacity(raw.count)
    var index = raw.startIndex
    while index < raw.endIndex {
        if raw[index] == "&" {
            let afterAmpersand = raw.index(after: index)
            let limit = raw.index(afterAmpersand, offsetBy: 32, limitedBy: raw.endIndex) ?? raw.endIndex
            if let semicolon = raw[afterAmpersand..<limit].firstIndex(of: ";"),
               semicolon > afterAmpersand
            {
                let body = raw[afterAmpersand..<semicolon]
                if let character = decodeEntityBody(body) {
                    output.append(character)
                    index = raw.index(after: semicolon)
                    continue
                }
            }
        }
        output.append(raw[index])
        index = raw.index(after: index)
    }
    return output
}

private func decodeEntityBody(_ body: Substring) -> Character? {
    if body.first == "#" {
        let digits = body.dropFirst()
        let scalar: UInt32?
        if digits.first == "x" || digits.first == "X" {
            scalar = UInt32(digits.dropFirst(), radix: 16)
        } else {
            scalar = UInt32(digits, radix: 10)
        }
        guard let scalar, let unicode = UnicodeScalar(scalar) else { return nil }
        return Character(unicode)
    }
    return namedEntities[body.lowercased()]
}
