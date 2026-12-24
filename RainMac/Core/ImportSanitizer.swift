// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropImport
import RaindropModels
import ZIPFoundation

/// Validates an import before Raindrop sees it, then rebuilds a temporary archive
/// that contains only the entries `SafariArchiveImporter` consumes.
///
/// Allowlist, taken from `SafariArchiveImporter` (it does not publish a stem list):
/// - Bookmarks and Reading List are one ZIP entry. The importer reads every file whose
///   last path component has extension `html` (`fileExtension`, case `html`). A file is
///   copied only when its first inflated bytes are a Netscape bookmarks doctype, and a
///   profile folder may contain one such file. Reading List is the folder whose `<H3>`
///   id or title is `com.apple.ReadingList`, not a separate entry. The en_US name is
///   `Bookmarks.html`.
/// - History is a `.json` file that is not `*paymentcards.json`. The only concrete stems
///   in the importer's comments and fixtures are `History` and `Verlauf`. A per-profile
///   file keeps that stem and adds a suffix after one separator from `profileNames`
///   (` `, `_`, `-`, `.`, or U+00A0), for example `History_Work.json` and `Verlauf_Arbeit.json`.
/// Every other entry is counted by name and never read, inflated, or copied. That includes
/// passwords, payment cards, credentials, and keychain files in the spellings listed below.
/// Nothing past an excluded entry's local header is read. Overlap uses the central-directory
/// sizes only. Bit 3 with a zero or unusable central size rejects the archive with no payload
/// read. An allowlisted HTML entry is gated on its first 512 bytes before its descriptor or
/// the rest of its payload is read. A history descriptor is checked only when that entry is
/// about to be inflated.
enum ImportSanitizer {
    static let maxFileBytes = 512 * 1024 * 1024
    static let maxCentralRecords = 1_000
    static let inflationTotalCap = 256 * 1024 * 1024
    static let inflationEntryCap = 64 * 1024 * 1024
    static let inflateChunkBytes = 64 * 1024
    static let bookmarkPrefixBytes = 512
    static let maxBookmarkBytes = 16 * 1024 * 1024
    static let maxBookmarkDepth = 64
    static let maxBookmarkRows = 100_000
    /// `folderDepth × linkCount`, the path slots Raindrop retains for one file.
    static let maxBookmarkPathSlots = 5_000_000
    static let maxFolderNameBytes = 4_096
    static let maxHistoryRows = 200_000
    /// Integers Raindrop converts through `Double` are exact only inside this magnitude.
    static let safeIntegerMagnitude = Double(1 << 53)

    /// History stems named by `SafariArchiveImporter` and its fixtures. Other localized
    /// stems are not read until Raindrop publishes them.
    static let historyStems = ["history", "verlauf"]

    static func importZIP(
        at url: URL,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled },
        readLog: ImportReadLog? = nil
    ) throws -> BrowserImportParse {
        try check(isCancelled)
        let file = try ImportFile(url: url, limit: maxFileBytes, log: readLog)
        let entries = try index(file, isCancelled: isCancelled)
        var budget = InflationBudget()
        var payloads: [(name: String, data: Data)] = []
        var rejections: [BrowserImportKind: Int] = [:]
        var skippedByName = 0
        var historyRows = 0
        var bookmarkFolders = Set<String>()
        for entry in entries {
            try check(isCancelled)
            guard entry.role == .bookmarks || entry.role == .history else {
                skippedByName += 1
                continue
            }
            guard entry.method == 0 || entry.method == 8 else { throw ImportSanitizerError.unsupportedMethod }
            if entry.role == .bookmarks {
                let prefix = try inflatedPrefix(entry, from: file, bytes: bookmarkPrefixBytes, isCancelled: isCancelled)
                guard hasNetscapeDoctype(prefix) else {
                    skippedByName += 1
                    continue
                }
                guard bookmarkFolders.insert(profileFolder(entry.rebuildName)).inserted else {
                    throw ImportSanitizerError.unsafeArchive
                }
            }
            try validateDescriptorIfNeeded(entry, from: file)
            let payload = try inflate(entry, from: file, budget: &budget, isCancelled: isCancelled)
            switch entry.role {
            case .bookmarks:
                let scan = try scanBookmarks(payload, isCancelled: isCancelled)
                merge(&rejections, scan)
            case .history:
                switch try classifyHistory(payload, isCancelled: isCancelled) {
                case .history(let rejected, let rows):
                    let (totalRows, overflow) = historyRows.addingReportingOverflow(rows)
                    if overflow || totalRows > maxHistoryRows { throw ImportSanitizerError.tooManyHistoryRows }
                    historyRows = totalRows
                    rejections[.history, default: 0] += rejected
                case .skip:
                    skippedByName += 1
                    continue
                }
            case .skip:
                continue
            }
            payloads.append((entry.rebuildName, payload))
        }
        let batch: ImportBatch
        if payloads.isEmpty {
            batch = ImportBatch(
                source: .safariArchive(browserName: "", browserVersion: ""),
                bookmarks: [],
                readingList: [],
                historyByProfile: [:],
                skipped: []
            )
        } else {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("rain-import-\(UUID().uuidString).zip")
            defer { try? FileManager.default.removeItem(at: temp) }
            try writeArchive(payloads, to: temp, isCancelled: isCancelled)
            batch = try SafariArchiveImporter.importArchive(at: temp)
        }
        return BrowserImportParse(
            batch: batch,
            rejections: rejectionList(rejections),
            skippedByName: skippedByName
        )
    }

    static func importHTML(
        at url: URL,
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws -> BrowserImportParse {
        try check(isCancelled)
        let file = try ImportFile(url: url, limit: maxBookmarkBytes, log: nil, oversize: .bookmarksTooLarge)
        let prefixCount = min(bookmarkPrefixBytes, file.size)
        let prefix = try file.read(at: 0, count: prefixCount)
        guard hasNetscapeDoctype(prefix) else { throw ImportSanitizerError.notBookmarks }
        let payload = try file.read(at: 0, count: file.size)
        let scan = try scanBookmarks(payload, isCancelled: isCancelled)
        let batch = try BookmarksFileImporter.importFile(at: url)
        return BrowserImportParse(batch: batch, rejections: rejectionList(scan), skippedByName: 0)
    }

    /// Streaming bookmark limits. Stops at the first exceeded cap.
    static func scanBookmarks(_ data: Data, isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) throws -> [BrowserImportKind: Int] {
        if data.count > maxBookmarkBytes { throw ImportSanitizerError.bookmarksTooLarge }
        var scanner = BookmarkScanner(html: String(decoding: data, as: UTF8.self), isCancelled: isCancelled)
        try scanner.scan()
        return scanner.rejections
    }
}

enum ImportSanitizerError: LocalizedError, Equatable {
    case fileTooLarge
    case tooManyEntries
    case unsafeArchive
    case unsupportedMethod
    case inflationBudget
    case bookmarksTooDeep
    case tooManyBookmarkRows
    case bookmarkPathsTooLarge
    case bookmarksTooLarge
    case folderNameTooLong
    case historyNumber
    case tooManyHistoryRows
    case notBookmarks
    case unreadable

    var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            return "The file is larger than 512 MB."
        case .tooManyEntries:
            return "The archive has more than 1,000 entries."
        case .unsafeArchive:
            return "The archive structure isn't safe to import."
        case .unsupportedMethod:
            return "The archive uses a compression method Rain doesn't read."
        case .inflationBudget:
            return "The archive expands past the import size limit."
        case .bookmarksTooDeep:
            return "The bookmarks file is nested too deeply."
        case .tooManyBookmarkRows:
            return "The bookmarks file has more than 100,000 links."
        case .bookmarkPathsTooLarge:
            return "The bookmarks file has too many folder paths."
        case .bookmarksTooLarge:
            return "The bookmarks file is larger than 16 MB."
        case .folderNameTooLong:
            return "A bookmark folder name is longer than 4,096 bytes."
        case .historyNumber:
            return "A history number isn't a whole number in the import range."
        case .tooManyHistoryRows:
            return "The history file has more than 200,000 rows."
        case .notBookmarks:
            return "The file isn't a Netscape bookmarks file."
        case .unreadable:
            return "The file couldn't be read."
        }
    }
}

/// Ranges a sanitizer read from the original file. Tests use it to prove a payload was not opened.
final class ImportReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ranges: [Range<Int>] = []
    private var largest = 0

    func add(offset: Int, count: Int) {
        guard count > 0 else { return }
        lock.lock()
        ranges.append(offset..<(offset + count))
        if count > largest { largest = count }
        lock.unlock()
    }

    var largestRead: Int {
        lock.lock()
        defer { lock.unlock() }
        return largest
    }

    func overlaps(_ range: Range<Int>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for existing in ranges where existing.overlaps(range) {
            return true
        }
        return false
    }
}

private struct InflationBudget {
    var total = 0
    var entry = 0

    mutating func beginEntry() {
        entry = 0
    }

    /// Declared sizes must fit the per-entry cap and the remaining shared budget
    /// before any payload byte is read. Does not reserve those bytes.
    func preflight(compressed: Int, uncompressed: Int) throws {
        guard compressed >= 0, uncompressed >= 0 else { throw ImportSanitizerError.unreadable }
        if compressed > ImportSanitizer.inflationEntryCap || uncompressed > ImportSanitizer.inflationEntryCap {
            throw ImportSanitizerError.inflationBudget
        }
        let (withCompressed, compressedOverflow) = total.addingReportingOverflow(compressed)
        let (withUncompressed, uncompressedOverflow) = total.addingReportingOverflow(uncompressed)
        if compressedOverflow || uncompressedOverflow
            || withCompressed > ImportSanitizer.inflationTotalCap
            || withUncompressed > ImportSanitizer.inflationTotalCap {
            throw ImportSanitizerError.inflationBudget
        }
    }

    mutating func add(_ count: Int) throws {
        guard count >= 0 else { throw ImportSanitizerError.unreadable }
        let (newEntry, entryOverflow) = entry.addingReportingOverflow(count)
        let (newTotal, totalOverflow) = total.addingReportingOverflow(count)
        if entryOverflow || totalOverflow
            || newEntry > ImportSanitizer.inflationEntryCap
            || newTotal > ImportSanitizer.inflationTotalCap {
            throw ImportSanitizerError.inflationBudget
        }
        entry = newEntry
        total = newTotal
    }
}

private enum EntryRole {
    case bookmarks
    case history
    case skip
}

private struct IndexedEntry {
    var role: EntryRole
    var rebuildName: String
    var method: Int
    var localOffset: Int
    var payloadStart: Int
    var compressedSize: Int
    var uncompressedSize: Int
    var hasDescriptor: Bool
    var zip64Sizes: Bool
}

private final class ImportFile {
    let size: Int
    private let handle: FileHandle
    private let log: ImportReadLog?

    init(url: URL, limit: Int, log: ImportReadLog?, oversize: ImportSanitizerError = .fileTooLarge) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let number = attributes[.size] as? NSNumber else { throw ImportSanitizerError.unreadable }
        let bytes = number.int64Value
        guard bytes >= 0, bytes <= Int64(limit) else { throw oversize }
        guard let size = Int(exactly: bytes), size > 0 else { throw ImportSanitizerError.unreadable }
        self.size = size
        self.handle = try FileHandle(forReadingFrom: url)
        self.log = log
    }

    deinit {
        try? handle.close()
    }

    func read(at offset: Int, count: Int, logged: Bool = true) throws -> Data {
        guard offset >= 0, count >= 0, offset <= size else { throw ImportSanitizerError.unreadable }
        let (end, overflow) = offset.addingReportingOverflow(count)
        guard !overflow, end <= size else { throw ImportSanitizerError.unreadable }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw ImportSanitizerError.unreadable }
        if logged { log?.add(offset: offset, count: data.count) }
        return data
    }
}

private func check(_ isCancelled: () -> Bool) throws {
    if isCancelled() { throw CancellationError() }
}

private func index(_ file: ImportFile, isCancelled: () -> Bool) throws -> [IndexedEntry] {
    let directory = try centralDirectory(file)
    var entries: [IndexedEntry] = []
    var seenOffsets = Set<Int>()
    var seenNames = Set<String>()
    var ranges: [Range<Int>] = []
    var cursor = directory.offset
    let end = try zipAdd(directory.offset, directory.size)
    guard end <= file.size else { throw ImportSanitizerError.unreadable }
    var count = 0
    while true {
        try check(isCancelled)
        let (signatureEnd, signatureOverflow) = cursor.addingReportingOverflow(4)
        if signatureOverflow || signatureEnd > end || signatureEnd > file.size { break }
        let signature = try file.read(at: cursor, count: 4)
        guard zip32(signature, 0) == 0x02014b50 else { break }
        if count == ImportSanitizer.maxCentralRecords { throw ImportSanitizerError.tooManyEntries }
        guard (try? zipBound(cursor, 46, file.size)) != nil else { throw ImportSanitizerError.unreadable }
        let header = try file.read(at: cursor, count: 46)
        let flags = zip16(header, 8)
        let method = zip16(header, 10)
        var uncompressed = zip32(header, 24)
        var compressed = zip32(header, 20)
        var localOffset = zip32(header, 42)
        let nameLength = zip16(header, 28)
        let extraLength = zip16(header, 30)
        let commentLength = zip16(header, 32)
        let external = zip32(header, 38)
        guard nameLength > 0, nameLength <= 4_096, extraLength >= 0, extraLength <= 8_192, commentLength >= 0 else {
            throw ImportSanitizerError.unsafeArchive
        }
        let nameStart = try zipAdd(cursor, 46)
        let extraStart = try zipAdd(nameStart, nameLength)
        let commentStart = try zipAdd(extraStart, extraLength)
        let recordEnd = try zipAdd(commentStart, commentLength)
        guard recordEnd <= file.size else { throw ImportSanitizerError.unsafeArchive }
        let nameData = try file.read(at: nameStart, count: nameLength)
        let extra = extraLength > 0 ? try file.read(at: extraStart, count: extraLength) : Data()
        let uncompressedWas64 = uncompressed == 0xFFFF_FFFF
        let compressedWas64 = compressed == 0xFFFF_FFFF
        let offsetWas64 = localOffset == 0xFFFF_FFFF
        if uncompressedWas64 || compressedWas64 || offsetWas64 {
            let zip64 = try zip64Extra(
                extra,
                needUncompressed: uncompressedWas64,
                needCompressed: compressedWas64,
                needOffset: offsetWas64,
                fileSize: file.size
            )
            if uncompressedWas64, let value = zip64.uncompressed { uncompressed = value }
            if compressedWas64, let value = zip64.compressed { compressed = value }
            if offsetWas64, let value = zip64.offset { localOffset = value }
            if uncompressedWas64 && zip64.uncompressed == nil
                || compressedWas64 && zip64.compressed == nil
                || offsetWas64 && zip64.offset == nil {
                throw ImportSanitizerError.unsafeArchive
            }
        }
        guard compressed >= 0, localOffset >= 0, uncompressed >= 0 else { throw ImportSanitizerError.unreadable }
        let local = try localHeader(file, at: localOffset)
        guard local.name == nameData else { throw ImportSanitizerError.unsafeArchive }
        if flags & 1 != 0 || local.flags & 1 != 0 { throw ImportSanitizerError.unsafeArchive }
        let localCompressedIsZip64 = local.compressed == 0xFFFF_FFFF
        if (flags & 8) == 0, local.compressed != 0, !localCompressedIsZip64, local.compressed != compressed {
            throw ImportSanitizerError.unsafeArchive
        }
        let payloadStart = try zipAdd(localOffset, local.headerLength)
        let name = String(decoding: nameData, as: UTF8.self)
        guard let normalized = normalizeEntryName(name) else { throw ImportSanitizerError.unsafeArchive }
        guard seenNames.insert(normalized.name).inserted else { throw ImportSanitizerError.unsafeArchive }
        if isSymlink(external) { throw ImportSanitizerError.unsafeArchive }
        let role: EntryRole = normalized.isDirectory ? .skip : classify(normalized.name)
        if role == .bookmarks || role == .history {
            try InflationBudget().preflight(compressed: compressed, uncompressed: uncompressed)
        }
        let centralDescriptor = flags & 8 != 0
        let descriptorDeclared = centralDescriptor || local.flags & 8 != 0
        // Bit 3 with a zero central compressed size does not locate the payload.
        if descriptorDeclared && compressed == 0 {
            throw ImportSanitizerError.unsafeArchive
        }
        let localZip64 = local.compressed == 0xFFFF_FFFF || local.uncompressed == 0xFFFF_FFFF
        let dataEnd = try zipAdd(payloadStart, compressed)
        guard dataEnd <= file.size else { throw ImportSanitizerError.unsafeArchive }
        guard seenOffsets.insert(localOffset).inserted else { throw ImportSanitizerError.unsafeArchive }
        let range = localOffset..<dataEnd
        for existing in ranges where existing.overlaps(range) {
            throw ImportSanitizerError.unsafeArchive
        }
        ranges.append(range)
        entries.append(IndexedEntry(
            role: role,
            rebuildName: normalized.name.isEmpty ? "entry" : normalized.name,
            method: method,
            localOffset: localOffset,
            payloadStart: payloadStart,
            compressedSize: compressed,
            uncompressedSize: uncompressed,
            hasDescriptor: centralDescriptor,
            zip64Sizes: compressedWas64 || uncompressedWas64 || localZip64
        ))
        count += 1
        cursor = recordEnd
    }
    if directory.count > ImportSanitizer.maxCentralRecords || count > ImportSanitizer.maxCentralRecords {
        throw ImportSanitizerError.tooManyEntries
    }
    return entries
}

private struct CentralDirectory {
    var offset: Int
    var size: Int
    var count: Int
}

private func centralDirectory(_ file: ImportFile) throws -> CentralDirectory {
    let eocd = try locateEOCD(file)
    let record = try file.read(at: eocd, count: 22)
    guard zip32(record, 0) == 0x06054b50 else { throw ImportSanitizerError.unreadable }
    var entries = zip16(record, 10)
    var size = zip32(record, 12)
    var directoryOffset = zip32(record, 16)
    if entries == 0xFFFF || size == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
        let zip64 = try zip64Directory(file, eocd: eocd)
        if entries == 0xFFFF { entries = zip64.count }
        if size == 0xFFFF_FFFF { size = zip64.size }
        if directoryOffset == 0xFFFF_FFFF { directoryOffset = zip64.offset }
    }
    guard entries >= 0, size >= 0, directoryOffset >= 0 else { throw ImportSanitizerError.unreadable }
    let directoryEnd = try zipAdd(directoryOffset, size)
    guard directoryEnd <= file.size else { throw ImportSanitizerError.unreadable }
    return CentralDirectory(offset: directoryOffset, size: size, count: entries)
}

/// Finds the end-of-central-directory signature in the final 65,557 bytes.
/// The search buffer stays local: it is not logged, and it is zeroed before return.
private func locateEOCD(_ file: ImportFile) throws -> Int {
    guard file.size >= 22 else { throw ImportSanitizerError.unreadable }
    let window = min(file.size, 22 + 65_535)
    let start = file.size - window
    var tail = try file.read(at: start, count: window, logged: false)
    defer { releaseSearchBuffer(&tail) }
    guard let found = eocdOffset(in: tail, tailStart: start, fileSize: file.size) else {
        throw ImportSanitizerError.unreadable
    }
    return found
}

private func eocdOffset(in tail: Data, tailStart: Int, fileSize: Int) -> Int? {
    guard tail.count >= 22 else { return nil }
    var local = tail.count - 22
    while true {
        if zip32(tail, local) == 0x06054b50, zip16(tail, local + 20) >= 0 {
            let comment = zip16(tail, local + 20)
            let (record, recordOverflow) = tailStart.addingReportingOverflow(local)
            let (withHeader, headerOverflow) = record.addingReportingOverflow(22)
            let (withComment, commentOverflow) = withHeader.addingReportingOverflow(comment)
            if !recordOverflow && !headerOverflow && !commentOverflow && withComment == fileSize {
                return record
            }
        }
        if local == 0 { break }
        local -= 1
    }
    return nil
}

private func releaseSearchBuffer(_ data: inout Data) {
    for offset in data.indices {
        data[offset] = 0
    }
    data.removeAll(keepingCapacity: false)
}

private func zip64Directory(_ file: ImportFile, eocd: Int) throws -> (count: Int, size: Int, offset: Int) {
    guard eocd >= 20 else { throw ImportSanitizerError.unsafeArchive }
    let locatorStart = eocd - 20
    let locator = try file.read(at: locatorStart, count: 20)
    guard zip32(locator, 0) == 0x07064b50 else { throw ImportSanitizerError.unreadable }
    let recordOffset = try zip64Bounded(locator, 8, limit: file.size)
    _ = try zipBound(recordOffset, 56, file.size)
    let record = try file.read(at: recordOffset, count: 56)
    guard zip32(record, 0) == 0x06064b50 else { throw ImportSanitizerError.unsafeArchive }
    let count = try zip64FittingInt(record, 32)
    let size = try zip64FittingInt(record, 40)
    let offset = try zip64Bounded(record, 48, limit: file.size)
    _ = try zipBound(offset, size, file.size)
    return (count, size, offset)
}

private struct LocalHeader {
    var name: Data
    var headerLength: Int
    var flags: Int
    var compressed: Int
    var uncompressed: Int
}

private func localHeader(_ file: ImportFile, at offset: Int) throws -> LocalHeader {
    _ = try zipBound(offset, 30, file.size)
    let fixed = try file.read(at: offset, count: 30)
    guard zip32(fixed, 0) == 0x04034b50 else { throw ImportSanitizerError.unsafeArchive }
    let flags = zip16(fixed, 6)
    let compressed = zip32(fixed, 18)
    let uncompressed = zip32(fixed, 22)
    let nameLength = zip16(fixed, 26)
    let extraLength = zip16(fixed, 28)
    guard nameLength >= 0, nameLength <= 4_096, extraLength >= 0, extraLength <= 8_192 else {
        throw ImportSanitizerError.unsafeArchive
    }
    let nameStart = try zipAdd(offset, 30)
    let extraStart = try zipAdd(nameStart, nameLength)
    let headerEnd = try zipAdd(extraStart, extraLength)
    guard headerEnd <= file.size else { throw ImportSanitizerError.unsafeArchive }
    let name = nameLength > 0 ? try file.read(at: nameStart, count: nameLength) : Data()
    if extraLength > 0 {
        _ = try file.read(at: extraStart, count: extraLength)
    }
    let headerLength = try zipAdd(30, try zipAdd(nameLength, extraLength))
    return LocalHeader(
        name: name,
        headerLength: headerLength,
        flags: flags,
        compressed: compressed,
        uncompressed: uncompressed
    )
}

/// Bit 3: optional signature `0x08074b50`, then CRC and sizes.
/// Non-ZIP64 forms are 12 and 16 bytes. ZIP64 forms are 20 and 24.
/// Called only for an allowlisted entry that is about to be inflated.
private func validateDescriptorIfNeeded(_ entry: IndexedEntry, from file: ImportFile) throws {
    guard entry.hasDescriptor else { return }
    if entry.compressedSize == 0 { throw ImportSanitizerError.unsafeArchive }
    let start = try zipAdd(entry.payloadStart, entry.compressedSize)
    _ = try validatedDescriptorEnd(
        at: start,
        compressed: entry.compressedSize,
        uncompressed: entry.uncompressedSize,
        zip64: entry.zip64Sizes,
        file: file
    )
}

/// Bit 3: optional signature `0x08074b50`, then CRC and sizes.
/// Non-ZIP64 forms are 12 and 16 bytes. ZIP64 forms are 20 and 24.
private func validatedDescriptorEnd(
    at start: Int,
    compressed: Int,
    uncompressed: Int,
    zip64: Bool,
    file: ImportFile
) throws -> Int {
    guard start >= 0, start <= file.size else { throw ImportSanitizerError.unsafeArchive }
    let unsignedLength = zip64 ? 20 : 12
    let signedLength = unsignedLength + 4
    let (availableEnd, availableOverflow) = start.addingReportingOverflow(unsignedLength)
    guard !availableOverflow, availableEnd <= file.size else { throw ImportSanitizerError.unsafeArchive }
    let (signedEnd, signedOverflow) = start.addingReportingOverflow(signedLength)
    let signedFits = !signedOverflow && signedEnd <= file.size
    let toRead = signedFits ? signedLength : unsignedLength
    let descriptor = try file.read(at: start, count: toRead)
    let hasSignature = zip32(descriptor, 0) == 0x08074b50
    if hasSignature && !signedFits { throw ImportSanitizerError.unsafeArchive }
    let length = hasSignature ? signedLength : unsignedLength
    let sizeAt = hasSignature ? 8 : 4
    guard descriptorMatches(
        descriptor,
        sizeAt: sizeAt,
        zip64: zip64,
        compressed: compressed,
        uncompressed: uncompressed
    ) else {
        throw ImportSanitizerError.unsafeArchive
    }
    return try zipAdd(start, length)
}

private func descriptorMatches(
    _ data: Data,
    sizeAt: Int,
    zip64: Bool,
    compressed: Int,
    uncompressed: Int
) -> Bool {
    if zip64 {
        guard let foundCompressed = try? zip64FittingInt(data, sizeAt),
              let foundUncompressed = try? zip64FittingInt(data, sizeAt + 8) else {
            return false
        }
        return foundCompressed == compressed && foundUncompressed == uncompressed
    }
    guard sizeAt >= 0 else { return false }
    let (end, overflow) = sizeAt.addingReportingOverflow(8)
    guard !overflow, end <= data.count else { return false }
    return zip32(data, sizeAt) == compressed && zip32(data, sizeAt + 4) == uncompressed
}

private struct PeekLimit: Error {}

private func inflatedPrefix(
    _ entry: IndexedEntry,
    from file: ImportFile,
    bytes limit: Int,
    isCancelled: @escaping () -> Bool
) throws -> Data {
    try check(isCancelled)
    if entry.compressedSize == 0 || limit <= 0 { return Data() }
    if entry.method == 0 {
        let count = min(limit, entry.compressedSize)
        return try file.read(at: entry.payloadStart, count: count)
    }
    var output = Data()
    do {
        _ = try Data.decompress(
            size: Int64(entry.compressedSize),
            bufferSize: limit,
            skipCRC32: true,
            provider: { position, size in
                try readCompressedSlice(entry, from: file, position: position, size: size, cap: limit, isCancelled: isCancelled)
            },
            consumer: { chunk in
                let remaining = limit - output.count
                if remaining > 0 {
                    output.append(chunk.prefix(remaining))
                }
                if output.count >= limit { throw PeekLimit() }
            }
        )
    } catch is PeekLimit {
        return output
    } catch let error as ImportSanitizerError {
        throw error
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        throw ImportSanitizerError.unreadable
    }
    return output
}

private func inflate(
    _ entry: IndexedEntry,
    from file: ImportFile,
    budget: inout InflationBudget,
    isCancelled: @escaping () -> Bool
) throws -> Data {
    budget.beginEntry()
    try check(isCancelled)
    try budget.preflight(compressed: entry.compressedSize, uncompressed: entry.uncompressedSize)
    if entry.compressedSize == 0 { return Data() }
    if entry.method == 0 {
        return try readStored(entry, from: file, budget: &budget, isCancelled: isCancelled)
    }
    return try readDeflated(entry, from: file, budget: &budget, isCancelled: isCancelled)
}

private func readStored(
    _ entry: IndexedEntry,
    from file: ImportFile,
    budget: inout InflationBudget,
    isCancelled: () -> Bool
) throws -> Data {
    var output = Data()
    var consumed = 0
    while consumed < entry.compressedSize {
        try check(isCancelled)
        let chunk = min(ImportSanitizer.inflateChunkBytes, entry.compressedSize - consumed)
        let offset = try zipAdd(entry.payloadStart, consumed)
        let data = try file.read(at: offset, count: chunk)
        try budget.add(data.count)
        output.append(data)
        let (next, overflow) = consumed.addingReportingOverflow(chunk)
        if overflow { throw ImportSanitizerError.unsafeArchive }
        consumed = next
    }
    return output
}

private func readDeflated(
    _ entry: IndexedEntry,
    from file: ImportFile,
    budget: inout InflationBudget,
    isCancelled: @escaping () -> Bool
) throws -> Data {
    var output = Data()
    var running = budget
    defer { budget = running }
    do {
        _ = try Data.decompress(
            size: Int64(entry.compressedSize),
            bufferSize: ImportSanitizer.inflateChunkBytes,
            skipCRC32: true,
            provider: { position, size in
                try readCompressedSlice(
                    entry,
                    from: file,
                    position: position,
                    size: size,
                    cap: ImportSanitizer.inflateChunkBytes,
                    isCancelled: isCancelled
                )
            },
            consumer: { chunk in
                try check(isCancelled)
                if chunk.isEmpty { return }
                try running.add(chunk.count)
                output.append(contentsOf: chunk)
            }
        )
    } catch let error as ImportSanitizerError {
        throw error
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        throw ImportSanitizerError.unreadable
    }
    return output
}

private func readCompressedSlice(
    _ entry: IndexedEntry,
    from file: ImportFile,
    position: Int64,
    size: Int,
    cap: Int,
    isCancelled: () -> Bool
) throws -> Data {
    try check(isCancelled)
    guard let position = Int(exactly: position), size >= 0 else { throw ImportSanitizerError.unreadable }
    let count = min(size, cap)
    if count == 0 { return Data() }
    let offset = try zipAdd(entry.payloadStart, position)
    return try file.read(at: offset, count: count)
}

private enum HistoryClass {
    case history(rejected: Int, rows: Int)
    case skip
}

private func classifyHistory(_ data: Data, isCancelled: () -> Bool) throws -> HistoryClass {
    try check(isCancelled)
    let object: Any
    do {
        object = try JSONSerialization.jsonObject(with: data)
    } catch {
        throw ImportSanitizerError.unreadable
    }
    guard let root = object as? [String: Any] else { throw ImportSanitizerError.unreadable }
    let metadata = root["metadata"] as? [String: Any]
    guard (metadata?["data_type"] as? String) == "history" else { return .skip }
    guard let rows = root["history"] as? [Any] else { throw ImportSanitizerError.unreadable }
    if rows.count > ImportSanitizer.maxHistoryRows { throw ImportSanitizerError.tooManyHistoryRows }
    var rejected = 0
    for (index, row) in rows.enumerated() {
        if index & 0x3FF == 0 { try check(isCancelled) }
        guard let item = row as? [String: Any] else { throw ImportSanitizerError.unreadable }
        try requireSafeInteger(item["time_usec"])
        try requireSafeInteger(item["visits_count"])
        if historyURLIsRejected(item["url"] as? String) { rejected += 1 }
    }
    return .history(rejected: rejected, rows: rows.count)
}

private func requireSafeInteger(_ value: Any?) throws {
    // JSON numbers 0 and 1 bridge to Bool. Only a real JSON boolean is rejected here.
    if value == nil || value is NSNull { throw ImportSanitizerError.historyNumber }
    if let string = value as? String {
        guard let int = Int64(string) else { throw ImportSanitizerError.historyNumber }
        let magnitude = Int64(1) << 53
        guard int >= -magnitude, int <= magnitude else { throw ImportSanitizerError.historyNumber }
        return
    }
    guard let number = value as? NSNumber else { throw ImportSanitizerError.historyNumber }
    if CFGetTypeID(number) == CFBooleanGetTypeID() { throw ImportSanitizerError.historyNumber }
    let double = number.doubleValue
    guard double.isFinite,
          double == double.rounded(),
          double >= -ImportSanitizer.safeIntegerMagnitude,
          double <= ImportSanitizer.safeIntegerMagnitude else {
        throw ImportSanitizerError.historyNumber
    }
}

private func historyURLIsRejected(_ raw: String?) -> Bool {
    guard let raw, let url = URL(string: raw), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
        return true
    }
    if scheme != "http" && scheme != "https" { return true }
    return url.host() == nil
}

private func writeArchive(_ payloads: [(name: String, data: Data)], to url: URL, isCancelled: () -> Bool) throws {
    let archive = try Archive(url: url, accessMode: .create)
    for payload in payloads {
        try check(isCancelled)
        let bytes = payload.data
        try archive.addEntry(
            with: payload.name,
            type: .file,
            uncompressedSize: Int64(bytes.count),
            compressionMethod: .none,
            provider: { position, size in
                let start = Int(position)
                guard start < bytes.count else { return Data() }
                let end = min(start + size, bytes.count)
                return bytes.subdata(in: start..<end)
            }
        )
    }
}

private func classify(_ normalized: String) -> EntryRole {
    if containsBlockedToken(normalized) { return .skip }
    let last = normalized.split(separator: "/").last.map(String.init) ?? normalized
    if last.hasSuffix(".html") { return .bookmarks }
    if isHistoryName(last) { return .history }
    return .skip
}

private func isHistoryName(_ last: String) -> Bool {
    guard last.hasSuffix(".json"), !last.hasSuffix("paymentcards.json") else { return false }
    let stem = String(last.dropLast(".json".count))
    for base in ImportSanitizer.historyStems {
        if stem == base { return true }
        guard stem.count > base.count, stem.hasPrefix(base) else { continue }
        let separator = stem[stem.index(stem.startIndex, offsetBy: base.count)]
        if separator == " " || separator == "_" || separator == "-" || separator == "." || separator == "\u{00A0}" {
            return true
        }
    }
    return false
}

private let blockedTokens = [
    "password", "passwort", "kennwort", "credential", "keychain", "schlusselbund",
    "paymentcard", "paymentcards", "creditcard", "creditcards",
    "zahlungskarte", "zahlungskarten", "kreditkarte", "kreditkarten",
    "contrasena", "senha", "wachtwoord", "losenord", "passord", "salasana",
]

private func containsBlockedToken(_ normalized: String) -> Bool {
    let folded = normalized.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    return blockedTokens.contains { folded.contains($0) }
}

private struct NormalizedName {
    var name: String
    var isDirectory: Bool
}

private func normalizeEntryName(_ name: String) -> NormalizedName? {
    let slashed = name.replacingOccurrences(of: "\\", with: "/")
    if slashed.hasPrefix("/") { return nil }
    let isDirectory = slashed.hasSuffix("/")
    var parts: [String] = []
    for raw in slashed.split(separator: "/", omittingEmptySubsequences: true) {
        if raw == ".." || raw.contains(":") { return nil }
        if raw == "." { continue }
        let folded = String(raw).precomposedStringWithCanonicalMapping
            .folding(options: .caseInsensitive, locale: nil)
        parts.append(folded)
    }
    guard !parts.isEmpty else { return nil }
    return NormalizedName(name: parts.joined(separator: "/"), isDirectory: isDirectory)
}

private func profileFolder(_ name: String) -> String {
    guard let slash = name.lastIndex(of: "/") else { return "" }
    return String(name[..<slash])
}

private func isSymlink(_ externalAttributes: Int) -> Bool {
    (externalAttributes >> 16) & 0xF000 == 0xA000
}

private let netscapeDoctype = Array("<!doctype netscape-bookmark-file-1>".utf8)

private func hasNetscapeDoctype(_ data: Data) -> Bool {
    var index = 0
    if data.count >= 3, data[0] == 0xEF, data[1] == 0xBB, data[2] == 0xBF {
        index = 3
    }
    while index < data.count {
        let (character, next) = utf8Character(data, index)
        if !character.isWhitespace { break }
        index = next
    }
    guard index >= 0 else { return false }
    let (end, overflow) = index.addingReportingOverflow(netscapeDoctype.count)
    guard !overflow, end <= data.count else { return false }
    for (offset, expected) in netscapeDoctype.enumerated() {
        let byte = data[index + offset]
        let folded = (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) ? byte &+ 32 : byte
        if folded != expected { return false }
    }
    return true
}

private func utf8Character(_ data: Data, _ index: Int) -> (Character, Int) {
    guard index < data.count else { return ("\u{FFFD}", index) }
    let byte = data[index]
    if byte < 0x80 {
        return (Character(UnicodeScalar(byte)), index + 1)
    }
    let width: Int
    let minimum: UInt32
    var scalar: UInt32
    if byte & 0xE0 == 0xC0 {
        width = 2
        scalar = UInt32(byte & 0x1F)
        minimum = 0x80
    } else if byte & 0xF0 == 0xE0 {
        width = 3
        scalar = UInt32(byte & 0x0F)
        minimum = 0x800
    } else if byte & 0xF8 == 0xF0 {
        width = 4
        scalar = UInt32(byte & 0x07)
        minimum = 0x1_0000
    } else {
        return ("\u{FFFD}", index + 1)
    }
    guard index + width <= data.count else { return ("\u{FFFD}", index + 1) }
    for offset in 1..<width {
        let next = data[index + offset]
        guard next & 0xC0 == 0x80 else { return ("\u{FFFD}", index + 1) }
        scalar = (scalar << 6) | UInt32(next & 0x3F)
    }
    guard scalar >= minimum, scalar <= 0x10FFFF, !(scalar >= 0xD800 && scalar <= 0xDFFF),
          let unicode = UnicodeScalar(scalar) else {
        return ("\u{FFFD}", index + 1)
    }
    return (Character(unicode), index + width)
}

/// ZIP64 extra fields follow the central header: uncompressed, then compressed, then offset, then disk.
/// Uncompressed size may exceed the archive; offsets may not.
private func zip64Extra(
    _ extra: Data,
    needUncompressed: Bool,
    needCompressed: Bool,
    needOffset: Bool,
    fileSize: Int
) throws -> (uncompressed: Int?, compressed: Int?, offset: Int?) {
    var cursor = 0
    while true {
        let (headerEnd, headerOverflow) = cursor.addingReportingOverflow(4)
        if headerOverflow || headerEnd > extra.count { break }
        let headerID = zip16(extra, cursor)
        let size = zip16(extra, cursor + 2)
        guard size >= 0 else { throw ImportSanitizerError.unsafeArchive }
        let start = try zipAdd(cursor, 4)
        let end = try zipAdd(start, size)
        guard end <= extra.count else { throw ImportSanitizerError.unsafeArchive }
        if headerID == 1 {
            var field = start
            func take(boundToFile: Bool) throws -> Int {
                let next = try zipAdd(field, 8)
                guard next <= end else { throw ImportSanitizerError.unsafeArchive }
                let value = try zip64FittingInt(extra, field)
                if boundToFile && value > fileSize { throw ImportSanitizerError.unsafeArchive }
                field = next
                return value
            }
            let uncompressed = try needUncompressed ? Optional(take(boundToFile: false)) : nil
            let compressed = try needCompressed ? Optional(take(boundToFile: false)) : nil
            let offset = try needOffset ? Optional(take(boundToFile: true)) : nil
            return (uncompressed, compressed, offset)
        }
        cursor = end
    }
    return (nil, nil, nil)
}

private func zip16(_ data: Data, _ offset: Int) -> Int {
    let (end, overflow) = offset.addingReportingOverflow(1)
    guard offset >= 0, !overflow, end < data.count else { return -1 }
    return Int(data[offset]) | (Int(data[offset + 1]) << 8)
}

private func zip32(_ data: Data, _ offset: Int) -> Int {
    let (end, overflow) = offset.addingReportingOverflow(3)
    guard offset >= 0, !overflow, end < data.count else { return -1 }
    var value = 0
    for shift in 0..<4 {
        value |= Int(data[offset + shift]) << (8 * shift)
    }
    return value
}

private func readUInt64(_ data: Data, _ offset: Int) throws -> UInt64 {
    let end = try zipAdd(offset, 8)
    guard end <= data.count else { throw ImportSanitizerError.unsafeArchive }
    var value: UInt64 = 0
    for shift in 0..<8 {
        value |= UInt64(data[offset + shift]) << (8 * shift)
    }
    return value
}

private func zip64FittingInt(_ data: Data, _ offset: Int) throws -> Int {
    let value = try readUInt64(data, offset)
    guard let int = Int(exactly: value) else { throw ImportSanitizerError.unsafeArchive }
    return int
}

private func zip64Bounded(_ data: Data, _ offset: Int, limit: Int) throws -> Int {
    let int = try zip64FittingInt(data, offset)
    guard int <= limit else { throw ImportSanitizerError.unsafeArchive }
    return int
}

private func zipAdd(_ start: Int, _ count: Int) throws -> Int {
    if start < 0 || count < 0 { throw ImportSanitizerError.unsafeArchive }
    let (end, overflow) = start.addingReportingOverflow(count)
    if overflow { throw ImportSanitizerError.unsafeArchive }
    return end
}

private func zipBound(_ start: Int, _ count: Int, _ limit: Int) throws -> Int {
    let end = try zipAdd(start, count)
    if end > limit { throw ImportSanitizerError.unsafeArchive }
    return end
}

private func merge(_ target: inout [BrowserImportKind: Int], _ extra: [BrowserImportKind: Int]) {
    for (kind, count) in extra {
        target[kind, default: 0] += count
    }
}

private func rejectionList(_ counts: [BrowserImportKind: Int]) -> [BrowserImportRejection] {
    counts
        .filter { $0.value > 0 }
        .map { BrowserImportRejection(kind: $0.key, count: $0.value) }
        .sorted { String(describing: $0.kind) < String(describing: $1.kind) }
}

/// Depth and attribute scan matched to `NetscapeBookmarksParser.readTag`.
/// Folder names and discarded attribute values are not retained.
private struct BookmarkScanner {
    let html: String
    var index: String.Index
    var rejections: [BrowserImportKind: Int] = [:]
    private var depth = 0
    private var anchors = 0
    private var readingListFloor: Int?
    private var pendingReadingList = false
    private var steps = 0
    private let isCancelled: () -> Bool

    private static let readingListID = "com.apple.ReadingList"

    init(html: String, isCancelled: @escaping () -> Bool) {
        self.html = html
        self.index = html.startIndex
        self.isCancelled = isCancelled
    }

    mutating func scan() throws {
        while index < html.endIndex {
            try tick()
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
            guard let tag = try readTag() else { break }
            try handle(tag)
        }
    }

    private mutating func handle(_ tag: ScannedTag) throws {
        switch tag.name {
        case "dl" where tag.isClosing:
            pendingReadingList = false
            if depth == readingListFloor { readingListFloor = nil }
            if depth > 0 { depth -= 1 }
        case "dl":
            depth += 1
            if depth > ImportSanitizer.maxBookmarkDepth { throw ImportSanitizerError.bookmarksTooDeep }
            try checkPathSlots(depth: depth, links: anchors)
            if pendingReadingList, readingListFloor == nil {
                readingListFloor = depth
            }
            pendingReadingList = false
        case "h3" where !tag.isClosing:
            let title = try readFolderTitle()
            let identified = tag.idIsReadingList || title == Self.readingListID
            let inherited = readingListFloor != nil && depth >= readingListFloor!
            pendingReadingList = identified || inherited
        case "a" where !tag.isClosing:
            pendingReadingList = false
            let (nextAnchors, overflow) = anchors.addingReportingOverflow(1)
            if overflow || nextAnchors > ImportSanitizer.maxBookmarkRows {
                throw ImportSanitizerError.tooManyBookmarkRows
            }
            anchors = nextAnchors
            try checkPathSlots(depth: depth, links: anchors)
            skipText()
            if tag.hrefUnusable || anchorIsRejected(tag.href) {
                rejections[currentKind, default: 0] += 1
            }
        default:
            break
        }
    }

    private var currentKind: BrowserImportKind {
        if let readingListFloor, depth >= readingListFloor { return .readingList }
        return .bookmarks
    }

    private func checkPathSlots(depth: Int, links: Int) throws {
        let (product, overflow) = depth.multipliedReportingOverflow(by: links)
        if overflow || product > ImportSanitizer.maxBookmarkPathSlots {
            throw ImportSanitizerError.bookmarkPathsTooLarge
        }
    }

    private mutating func tick() throws {
        steps += 1
        if steps & 0xFFFF == 0 { try check(isCancelled) }
    }

    private mutating func skipUntilTag() {
        while index < html.endIndex, html[index] != "<" {
            index = html.index(after: index)
        }
    }

    private mutating func skipComment() {
        if let range = html.range(of: "-->", range: index..<html.endIndex) {
            index = range.upperBound
        } else {
            index = html.endIndex
        }
    }

    private mutating func skipUntil(_ marker: Character) {
        while index < html.endIndex {
            let character = html[index]
            index = html.index(after: index)
            if character == marker { return }
        }
    }

    private mutating func consumePrefix(_ prefix: String) -> Bool {
        guard html[index...].hasPrefix(prefix) else { return false }
        index = html.index(index, offsetBy: prefix.count)
        return true
    }

    private mutating func readTag() throws -> ScannedTag? {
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
        let name = String(html[nameStart..<index].prefix(32)).lowercased()
        var idIsReadingList = false
        var href: String?
        var hrefUnusable = false
        while index < html.endIndex {
            try tick()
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
            let attribute = String(html[attributeStart..<index].prefix(64)).lowercased()
            let kept = attribute == "href" || attribute == "id"
            skipSpace()
            var value = ""
            var truncated = false
            if index < html.endIndex, html[index] == "=" {
                index = html.index(after: index)
                skipSpace()
                (value, truncated) = readAttributeValue(store: kept)
            }
            if attribute == "id" {
                idIsReadingList = !truncated && value == Self.readingListID
            } else if attribute == "href" {
                href = truncated ? nil : value
                hrefUnusable = truncated
            }
        }
        let known = name == "dl" || name == "h3" || name == "a" || name == "dt" || name == "p"
        guard known || name.count < 32 else {
            return ScannedTag(name: "", isClosing: isClosing, idIsReadingList: false, href: nil, hrefUnusable: false)
        }
        return ScannedTag(
            name: name,
            isClosing: isClosing,
            idIsReadingList: idIsReadingList,
            href: href,
            hrefUnusable: hrefUnusable
        )
    }

    /// Values other than `href` and `id` are walked and discarded. Firefox `ICON` can be huge.
    private mutating func readAttributeValue(store: Bool) -> (String, Bool) {
        guard index < html.endIndex else { return ("", false) }
        let quote = html[index]
        let quoted = quote == "\"" || quote == "'"
        if quoted { index = html.index(after: index) }
        var raw = ""
        var truncated = false
        while index < html.endIndex {
            let character = html[index]
            if quoted {
                if character == quote { break }
            } else if character.isWhitespace || character == ">" {
                break
            }
            index = html.index(after: index)
            if store && !truncated {
                let extra = character.utf8.count
                if raw.utf8.count + extra > 8_192 {
                    truncated = true
                    raw.removeAll(keepingCapacity: false)
                } else {
                    raw.append(character)
                }
            }
        }
        if quoted, index < html.endIndex, html[index] == quote {
            index = html.index(after: index)
        }
        if !store || truncated { return ("", truncated) }
        return (decodeEntities(raw), false)
    }

    private mutating func readFolderTitle() throws -> String {
        var raw = Data()
        while index < html.endIndex, html[index] != "<" {
            try tick()
            let character = html[index]
            let extra = character.utf8.count
            let (nextCount, overflow) = raw.count.addingReportingOverflow(extra)
            if overflow || nextCount > ImportSanitizer.maxFolderNameBytes {
                throw ImportSanitizerError.folderNameTooLong
            }
            raw.append(contentsOf: character.utf8)
            index = html.index(after: index)
        }
        return decodeEntities(String(decoding: raw, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private mutating func skipText() {
        while index < html.endIndex, html[index] != "<" {
            index = html.index(after: index)
        }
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

private struct ScannedTag {
    var name: String
    var isClosing: Bool
    var idIsReadingList: Bool
    var href: String?
    var hrefUnusable: Bool
}

private func anchorIsRejected(_ href: String?) -> Bool {
    guard let href = href?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else {
        return true
    }
    guard let url = URL(string: href), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
        return true
    }
    if scheme != "http" && scheme != "https" { return true }
    return url.host() == nil
}

private let namedEntities: [String: Character] = [
    "amp": "&",
    "lt": "<",
    "gt": ">",
    "quot": "\"",
    "apos": "'",
    "nbsp": "\u{00A0}",
]

private func decodeEntities(_ raw: String) -> String {
    guard raw.contains("&") else { return String(raw) }
    var output = ""
    output.reserveCapacity(raw.count)
    var index = raw.startIndex
    while index < raw.endIndex {
        if raw[index] == "&" {
            let afterAmpersand = raw.index(after: index)
            let limit = raw.index(afterAmpersand, offsetBy: 32, limitedBy: raw.endIndex) ?? raw.endIndex
            if let semicolon = raw[afterAmpersand..<limit].firstIndex(of: ";"),
               semicolon > afterAmpersand {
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
