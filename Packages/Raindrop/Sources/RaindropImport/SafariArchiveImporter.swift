// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels
import ZIPFoundation

/// Reads a Safari "Export Browsing Data" ZIP from a file URL.
///
/// The archive bytes stay in memory (`Archive(data:)`). Entry contents are inflated
/// into `Data` through ZIPFoundation's consumer. Nothing is extracted to disk.
///
/// Passwords and payment cards are never decoded.
public enum SafariArchiveImporter {
    /// Central-directory entries, including files this importer will not parse.
    public static let maxArchiveEntries = 100
    /// Declared compressed or uncompressed size of any one entry. 50 × 1024 × 1024.
    public static let maxUncompressedBytesPerEntry = 50 * 1024 * 1024
    /// Declared uncompressed size of every entry that will be inflated. 200 × 1024 × 1024.
    public static let maxTotalUncompressedBytes = 200 * 1024 * 1024
    /// Objects in `history` arrays, before merge and before dropping load-failure rows.
    public static let maxHistoryItems = 500_000

    public static func importArchive(at url: URL) throws -> ImportBatch {
        let fileData: Data
        do {
            fileData = try Data(contentsOf: url)
        } catch {
            throw ImportError.unreadableFile
        }
        let archive: Archive
        do {
            archive = try Archive(data: fileData, accessMode: .read)
        } catch {
            throw ImportError.corruptArchive
        }
        let entries = Array(archive)
        try validateHeaderSizes(entries)

        var skipped: [SkippedItem] = []
        var html: [Entry] = []
        var json: [Entry] = []
        for entry in entries where entry.type == .file {
            let base = lastComponent(entry.path)
            switch fileExtension(base) {
            case "csv":
                // The entry is not inflated. `Passwords.csv` and any other CSV.
                skipped.append(SkippedItem(reason: .passwordsNotImported, entryName: base))
            case "html":
                html.append(entry)
            case "json":
                if isPaymentCardsFileName(base) {
                    // en_US name. Do not inflate, even to read `data_type`.
                    skipped.append(SkippedItem(reason: .paymentCardsNotImported, entryName: base))
                } else {
                    json.append(entry)
                }
            default:
                break
            }
        }
        html.sort { $0.path < $1.path }
        json.sort { $0.path < $1.path }

        var bookmarks: [ImportedBookmark] = []
        var readingList: [ImportedReadingListItem] = []
        for entry in html {
            let bytes = try extractFully(entry, from: archive)
            guard var text = String(data: bytes, encoding: .utf8) else {
                skipped.append(SkippedItem(reason: .undecodableText, entryName: lastComponent(entry.path)))
                continue
            }
            if text.hasPrefix("\u{feff}") { text.removeFirst() }
            let parsed = NetscapeBookmarksParser.parse(text)
            bookmarks.append(contentsOf: parsed.bookmarks)
            readingList.append(contentsOf: parsed.readingList)
            skipped.append(contentsOf: parsed.skipped)
        }

        var historyEntries: [Entry] = []
        for entry in json {
            switch try classifyJSON(entry, from: archive) {
            case "history":
                historyEntries.append(entry)
            case "payment_cards":
                skipped.append(SkippedItem(
                    reason: .paymentCardsNotImported,
                    entryName: lastComponent(entry.path)
                ))
            case "extensions":
                skipped.append(SkippedItem(
                    reason: .extensionsNotImported,
                    entryName: lastComponent(entry.path)
                ))
            default:
                break
            }
        }

        let profiles = profileNames(for: historyEntries.map(\.path))
        var accumulators: [String: ProfileHistory] = [:]
        var browserName = ""
        var browserVersion = ""
        var historyItems = 0
        for entry in historyEntries {
            let name = lastComponent(entry.path)
            let bytes = try extractFully(entry, from: archive)
            let file = try decodeHistory(bytes, fileName: name)
            if browserName.isEmpty, let value = file.metadata.browserName, !value.isEmpty {
                browserName = value
            }
            if browserVersion.isEmpty, let value = file.metadata.browserVersion, !value.isEmpty {
                browserVersion = value
            }
            historyItems += file.history.count
            if historyItems > maxHistoryItems {
                throw ImportError.tooManyHistoryItems(limit: maxHistoryItems)
            }
            let profile = profiles[entry.path] ?? ""
            var bucket = accumulators[profile] ?? ProfileHistory()
            for item in file.history {
                guard let url = URL(string: item.url),
                      let scheme = url.scheme?.lowercased(),
                      !scheme.isEmpty
                else {
                    skipped.append(SkippedItem(reason: .invalidURL, entryName: nil))
                    continue
                }
                guard scheme == "http" || scheme == "https" else {
                    skipped.append(SkippedItem(reason: .unsupportedScheme(scheme + ":"), entryName: nil))
                    continue
                }
                guard url.host() != nil else {
                    skipped.append(SkippedItem(reason: .invalidURL, entryName: nil))
                    continue
                }
                // Omitted from `skipped` on purpose: a history file can be mostly failures,
                // and listing each one would copy the file into the batch.
                if item.loadFailure == true { continue }
                bucket.add(ImportedHistoryVisit(
                    url: url,
                    title: item.title,
                    visitCount: Self.clampedInt(item.visitsCount.value),
                    lastVisit: Date(timeIntervalSince1970: Double(item.timeUsec.value) / 1_000_000)
                ))
            }
            accumulators[profile] = bucket
        }

        var historyByProfile: [String: [ImportedHistoryVisit]] = [:]
        for (profile, bucket) in accumulators where !bucket.order.isEmpty {
            historyByProfile[profile] = bucket.visits()
        }

        return ImportBatch(
            source: .safariArchive(browserName: browserName, browserVersion: browserVersion),
            bookmarks: bookmarks,
            readingList: readingList,
            historyByProfile: historyByProfile,
            skipped: skipped
        )
    }
}

// MARK: - Limits

extension SafariArchiveImporter {
    /// Both sizes are the central-directory fields. This runs before any `extract`.
    static func validateHeaderSizes(_ entries: [Entry]) throws {
        if entries.count > maxArchiveEntries {
            throw ImportError.tooManyEntries(limit: maxArchiveEntries)
        }
        let perEntry = UInt64(maxUncompressedBytesPerEntry)
        let totalCap = UInt64(maxTotalUncompressedBytes)
        var planned: UInt64 = 0
        for entry in entries {
            let compressed = entry.compressedSize
            let uncompressed = entry.uncompressedSize
            if uncompressed > perEntry || compressed > perEntry {
                throw ImportError.entryTooLarge(limit: maxUncompressedBytesPerEntry)
            }
            guard willInflate(entry) else { continue }
            if uncompressed > totalCap &- planned {
                throw ImportError.uncompressedTooLarge(limit: maxTotalUncompressedBytes)
            }
            planned += uncompressed
        }
    }

    /// CSV and `PaymentCards.json` are not inflated. Other JSON may be, because
    /// `data_type` is what tells history from a localized payment-card file.
    static func willInflate(_ entry: Entry) -> Bool {
        guard entry.type == .file else { return false }
        let base = lastComponent(entry.path)
        switch fileExtension(base) {
        case "html":
            return true
        case "json":
            return !isPaymentCardsFileName(base)
        default:
            return false
        }
    }

    static func isPaymentCardsFileName(_ base: String) -> Bool {
        base.lowercased().hasSuffix("paymentcards.json")
    }
}

// MARK: - Inflation

extension SafariArchiveImporter {
    /// How far back a `"data_type"` token is allowed to straddle chunk boundaries.
    static let metadataWindowBytes = 64 * 1024

    private final class InflateState {
        var output = Data()
        var window = Data()
        var dataType: String?
        var entryRead: UInt64 = 0

        func add(_ chunk: Data) throws {
            let count = UInt64(chunk.count)
            let cap = UInt64(SafariArchiveImporter.maxUncompressedBytesPerEntry)
            if count > cap || entryRead > cap &- count {
                throw ImportError.entryTooLarge(limit: SafariArchiveImporter.maxUncompressedBytesPerEntry)
            }
            entryRead += count
        }
    }

    /// Stops an inflate once `data_type` is known. Not an `ImportError`.
    private struct HaltInflate: Error {}

    /// Reads only until `metadata.data_type` is known. The window is discarded
    /// before return, so a payment-card or extension file is not decoded and its
    /// bytes are not kept. History is re-read by `extractFully`.
    static func classifyJSON(_ entry: Entry, from archive: Archive) throws -> String? {
        let state = InflateState()
        do {
            _ = try archive.extract(entry) { chunk in
                try state.add(chunk)
                state.window.append(chunk)
                if let type = firstDataType(in: state.window) {
                    state.dataType = type
                    state.window.removeAll()
                    throw HaltInflate()
                }
                if state.window.count > metadataWindowBytes {
                    state.window.removeFirst(state.window.count - metadataWindowBytes)
                }
            }
        } catch let error as ImportError {
            throw error
        } catch is HaltInflate {
        } catch {
            throw ImportError.corruptArchive
        }
        state.window.removeAll()
        return state.dataType
    }

    static func extractFully(_ entry: Entry, from archive: Archive) throws -> Data {
        let state = InflateState()
        let reserve = min(entry.uncompressedSize, UInt64(maxUncompressedBytesPerEntry))
        if reserve < UInt64(Int.max) {
            state.output.reserveCapacity(Int(reserve))
        }
        do {
            _ = try archive.extract(entry) { chunk in
                try state.add(chunk)
                state.output.append(chunk)
            }
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.corruptArchive
        }
        return state.output
    }

    /// First `"data_type": "..."` in `data`. Returns nil when the token is cut off
    /// at the end of the buffer so the caller can wait for the next chunk.
    static func firstDataType(in data: Data) -> String? {
        let needle = Data("\"data_type\"".utf8)
        var search = data.startIndex
        while let range = data.range(of: needle, in: search..<data.endIndex) {
            var index = range.upperBound
            while index < data.endIndex, isJSONSpace(data[index]) { index += 1 }
            guard index < data.endIndex else { return nil }
            guard data[index] == UInt8(ascii: ":") else {
                search = range.upperBound
                continue
            }
            index += 1
            while index < data.endIndex, isJSONSpace(data[index]) { index += 1 }
            guard index < data.endIndex else { return nil }
            guard data[index] == UInt8(ascii: "\"") else {
                search = range.upperBound
                continue
            }
            index += 1
            let valueStart = index
            var tooLong = false
            while index < data.endIndex, data[index] != UInt8(ascii: "\"") {
                if data.distance(from: valueStart, to: index) > 64 {
                    tooLong = true
                    break
                }
                index += 1
            }
            if tooLong {
                search = range.upperBound
                continue
            }
            // The closing quote is not in this chunk yet.
            if index >= data.endIndex { return nil }
            return String(data: data[valueStart..<index], encoding: .utf8)
        }
        return nil
    }

    private static func isJSONSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}

// MARK: - History JSON

extension SafariArchiveImporter {
    struct HistoryFile: Decodable {
        var metadata: Metadata
        var history: [Item]

        struct Metadata: Decodable {
            var browserName: String?
            var browserVersion: String?
            var dataType: String

            enum CodingKeys: String, CodingKey {
                case browserName = "browser_name"
                case browserVersion = "browser_version"
                case dataType = "data_type"
            }
        }

        struct Item: Decodable {
            var url: String
            var title: String?
            var timeUsec: FlexInt
            var visitsCount: FlexInt
            var loadFailure: Bool?

            enum CodingKeys: String, CodingKey {
                case url
                case title
                case timeUsec = "time_usec"
                case visitsCount = "visits_count"
                case loadFailure = "latest_visit_was_load_failure"
            }
        }
    }

    struct FlexInt: Decodable {
        let value: Int64

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let int = try? container.decode(Int64.self) {
                value = int
                return
            }
            if let double = try? container.decode(Double.self),
               double.isFinite,
               double >= Double(Int64.min),
               double <= Double(Int64.max)
            {
                value = Int64(double)
                return
            }
            if let string = try? container.decode(String.self), let int = Int64(string) {
                value = int
                return
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "expected an integer"
            )
        }
    }

    static func decodeHistory(_ data: Data, fileName: String) throws -> HistoryFile {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes = Data(bytes.dropFirst(3))
        }
        do {
            return try JSONDecoder().decode(HistoryFile.self, from: bytes)
        } catch {
            throw ImportError.invalidHistory(fileName: fileName)
        }
    }

    struct ProfileHistory {
        var order: [String] = []
        var items: [String: ImportedHistoryVisit] = [:]

        mutating func add(_ visit: ImportedHistoryVisit) {
            let key = URLNormalizer.dedupeKey(visit.url)
            guard var existing = items[key] else {
                order.append(key)
                items[key] = visit
                return
            }
            let count = max(existing.visitCount, visit.visitCount)
            if visit.lastVisit >= existing.lastVisit {
                existing = ImportedHistoryVisit(
                    url: visit.url,
                    title: visit.title,
                    visitCount: count,
                    lastVisit: visit.lastVisit
                )
            } else {
                existing = ImportedHistoryVisit(
                    url: existing.url,
                    title: existing.title,
                    visitCount: count,
                    lastVisit: existing.lastVisit
                )
            }
            items[key] = existing
        }

        func visits() -> [ImportedHistoryVisit] {
            order.compactMap { items[$0] }
        }
    }
}

// MARK: - Profile names

extension SafariArchiveImporter {
    /// Apple puts the profile name on the history file as a suffix and does not
    /// say how the suffix is spelled. Names are also localized (`Verlauf.json`).
    ///
    /// One file is the default profile (`""`). When one stem is a prefix of the
    /// others, that stem is the base name and the default profile. Otherwise the
    /// split is the last separator in the longest common prefix.
    static func profileNames(for paths: [String]) -> [String: String] {
        let items = paths.map { path -> (path: String, stem: String) in
            var stem = lastComponent(path)
            if stem.lowercased().hasSuffix(".json") {
                stem.removeLast(".json".count)
            }
            return (path, stem)
        }
        if items.count <= 1 {
            return Dictionary(uniqueKeysWithValues: items.map { ($0.path, "") })
        }
        let stems = items.map(\.stem)
        let bases = stems.filter { base in
            !base.isEmpty && stems.allSatisfy { $0.hasPrefix(base) }
        }
        if let base = bases.min(by: { $0.count < $1.count }) {
            var result: [String: String] = [:]
            for item in items {
                if item.stem.count == base.count {
                    result[item.path] = ""
                } else {
                    result[item.path] = cleanProfile(String(item.stem.dropFirst(base.count)))
                }
            }
            return result
        }
        let base = cutToSeparator(longestCommonPrefix(stems))
        var result: [String: String] = [:]
        for item in items {
            let rest: String
            if !base.isEmpty, item.stem.hasPrefix(base) {
                rest = String(item.stem.dropFirst(base.count))
            } else {
                rest = item.stem
            }
            result[item.path] = cleanProfile(rest)
        }
        return result
    }

    private static func longestCommonPrefix(_ strings: [String]) -> String {
        guard var prefix = strings.first else { return "" }
        for string in strings.dropFirst() {
            while !string.hasPrefix(prefix) {
                prefix.removeLast()
                if prefix.isEmpty { return "" }
            }
        }
        return prefix
    }

    private static func cutToSeparator(_ prefix: String) -> String {
        guard let index = prefix.lastIndex(where: isProfileSeparator) else { return "" }
        return String(prefix[..<index])
    }

    private static func cleanProfile(_ raw: String) -> String {
        var value = Substring(raw)
        while let first = value.first, isProfileSeparator(first) {
            value = value.dropFirst()
        }
        if value.first == "(", value.last == ")", value.count >= 2 {
            value = value.dropFirst().dropLast()
            while let first = value.first, isProfileSeparator(first) {
                value = value.dropFirst()
            }
            while let last = value.last, isProfileSeparator(last) {
                value = value.dropLast()
            }
        }
        return String(value)
    }

    private static func isProfileSeparator(_ character: Character) -> Bool {
        character == " " || character == "_" || character == "-" || character == "." || character == "\u{00A0}"
    }
}

// MARK: - Paths

extension SafariArchiveImporter {
    static func clampedInt(_ value: Int64) -> Int {
        if value > Int64(Int.max) { return Int.max }
        if value < Int64(Int.min) { return Int.min }
        return Int(value)
    }

    static func lastComponent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    static func fileExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: ".") else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }
}
