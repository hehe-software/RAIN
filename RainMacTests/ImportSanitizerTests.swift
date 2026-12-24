// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Darwin
import Foundation
import RaindropModels
import XCTest
import ZIPFoundation
@testable import RainMac

final class ImportSanitizerTests: XCTestCase {
    private var root: URL!
    private let canary = "ZAHLUNG-CANARY-99173"

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-sanitizer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testStoredPasswordAndCardJSONIsNeverRead() async throws {
        let bookmarks = Data("""
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p><DT><A HREF="https://example.com/kept">Kept</A></DL>
        """.utf8)
        let history = Data("""
        {"metadata":{"browser_name":"Safari","browser_version":"18.6","data_type":"history"},"history":[{"url":"https://example.com/hist","title":"Hist","time_usec":5000000,"visits_count":2}]}
        """.utf8)
        let secret = Data("{\"secret\":\"\(canary)\"}".utf8)
        let built = storedZip([
            ("Bookmarks.html", bookmarks),
            ("History.json", history),
            ("Zahlungskarten.json", secret),
            ("Passwords.json", secret),
        ])
        let url = try write(built.data, named: "secrets.zip")
        let log = ImportReadLog()
        let parsed = try ImportSanitizer.importZIP(at: url, readLog: log)
        let encoded = String(decoding: try JSONEncoder().encode(parsed.batch), as: UTF8.self)
        XCTAssertFalse(encoded.contains(canary))
        XCTAssertFalse(String(describing: parsed.rejections).contains(canary))
        XCTAssertEqual(parsed.skippedByName, 2)
        XCTAssertEqual(parsed.batch.bookmarks.map(\.url.absoluteString), ["https://example.com/kept"])
        XCTAssertEqual(parsed.batch.historyByProfile[""]?.map(\.url.absoluteString), ["https://example.com/hist"])
        XCTAssertFalse(log.overlaps(try XCTUnwrap(built.payloads["Zahlungskarten.json"])))
        XCTAssertFalse(log.overlaps(try XCTUnwrap(built.payloads["Passwords.json"])))

        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("secrets.sqlite"))
        _ = try await store.importBatch(
            parsed.batch,
            into: BrowserProfile.personalID,
            kinds: .all,
            rejections: parsed.rejections
        )
        let database = try Data(contentsOf: root.appendingPathComponent("secrets.sqlite"))
        XCTAssertFalse(database.contains(Data(canary.utf8)))
        try declaredHTMLCompressedSizeReadsNothingPastTheDoctypePrefix()
        try passwordHTMLWithoutDoctypeIsNeverInflatedOrCopied()
    }

    private func duplicateCentralDirectoryRecordDoesNotReadTheSecret() throws {
        let bookmarks = Data("<DL><p><DT><A HREF=\"https://example.com/kept\">Kept</A></DL>".utf8)
        let secret = Data("url,password\nhttps://example.com,\(canary)\n".utf8)
        var built = storedZip([
            ("Bookmarks.html", bookmarks),
            ("Passwords.csv", secret),
        ])
        let secretRange = try XCTUnwrap(built.payloads["Passwords.csv"])
        let passwords = try centralRecord(in: built.data, named: "Passwords.csv")
        let localOffset = read32(built.data, passwords.range.lowerBound + 42)
        try appendDuplicateCentralRecord(&built.data, copying: "Bookmarks.html", localOffset: localOffset)
        let url = try write(built.data, named: "duplicate.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .unsafeArchive)
            XCTAssertFalse(error.localizedDescription.contains(canary))
        }
        XCTAssertFalse(log.overlaps(secretRange))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    func testOverlappingEntriesAreRejectedWithoutReadingTheSecret() throws {
        let bookmarks = Data("<DL><p><DT><A HREF=\"https://example.com/kept\">Kept</A></DL>".utf8)
        let secret = Data(String(repeating: canary, count: 4).utf8)
        var built = storedZip([
            ("Bookmarks.html", bookmarks),
            ("Passwords.csv", secret),
        ])
        let secretRange = try XCTUnwrap(built.payloads["Passwords.csv"])
        try widenCompressedSize(of: "Bookmarks.html", in: &built.data, by: 8)
        let url = try write(built.data, named: "overlap.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .unsafeArchive)
            XCTAssertFalse(error.localizedDescription.contains(canary))
        }
        XCTAssertFalse(log.overlaps(secretRange))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
        try duplicateCentralDirectoryRecordDoesNotReadTheSecret()
        try dotDotEntryNameIsRejected()
        try moreThan1000EntriesAreRejected()
        try storedPasswordWithZeroDescriptorSizeIsRejectedUnread()
        try forgedZIP64LocatorDoesNotTrap()
        try declaredStoredEntryOverEntryCapIsRejectedBeforeALargeRead()
        try secondBookmarkHTMLInOneProfileIsRejected()
        try historyVisitCountBeyondTwoToTheFiftyThreeIsRejected()
    }

    private func dotDotEntryNameIsRejected() throws {
        let secret = Data(canary.utf8)
        let built = storedZip([("../Bookmarks.html", secret)])
        let url = try write(built.data, named: "dotdot.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .unsafeArchive)
            XCTAssertFalse(error.localizedDescription.contains(canary))
        }
        XCTAssertFalse(log.overlaps(try XCTUnwrap(built.payloads["../Bookmarks.html"])))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    private func moreThan1000EntriesAreRejected() throws {
        var entries: [(name: String, data: Data)] = []
        entries.reserveCapacity(1_001)
        for index in 0..<1_000 {
            entries.append(("e\(index)", Data([0x61])))
        }
        entries.append(("e1000", Data(canary.utf8)))
        let built = storedZip(entries)
        let url = try write(built.data, named: "many.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .tooManyEntries)
            XCTAssertFalse(error.localizedDescription.contains(canary))
        }
        XCTAssertFalse(log.overlaps(try XCTUnwrap(built.payloads["e1000"])))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    func testForgedSizeInflationBombHitsTheSharedBudget() throws {
        let url = root.appendingPathComponent("bomb.zip")
        let names = ["History.json", "History_A.json", "History_B.json", "History_C.json", "History_D.json"]
        try writeBomb(to: url, names: names)
        var data = try Data(contentsOf: url)
        let forged = try patchUncompressedSize(of: Set(names), in: &data, to: 64)
        XCTAssertEqual(forged, names.count)
        try data.write(to: url)
        let ranges = zipPayloadRanges(data)
        let secret = try XCTUnwrap(ranges["Bookmarks.html"])
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .inflationBudget)
            XCTAssertFalse(error.localizedDescription.contains(canary))
            XCTAssertFalse(String(describing: error).contains(canary))
        }
        XCTAssertFalse(log.overlaps(secret))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    private func deeplyNestedBookmarkFoldersAreRejectedQuickly() throws {
        var html = Data()
        html.reserveCapacity(100_000 * 22)
        let piece = Data("<DL><DT><H3>F</H3>".utf8)
        let started = ContinuousClock().now
        for _ in 0..<100_000 {
            html.append(piece)
        }
        XCTAssertThrowsError(try ImportSanitizer.scanBookmarks(html)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .bookmarksTooDeep)
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
    }

    private func storedPasswordWithZeroDescriptorSizeIsRejectedUnread() throws {
        let secret = Data(String(repeating: canary, count: 4).utf8)
        var built = storedZip([
            ("Passwords.csv", secret),
            ("Padding.bin", Data(repeating: 0x61, count: 80_000)),
        ])
        let secretRange = try XCTUnwrap(built.payloads["Passwords.csv"])
        try declareDataDescriptor(of: "Passwords.csv", in: &built.data, compressed: 0, uncompressed: 0)
        XCTAssertLessThan(secretRange.upperBound, built.data.count - (22 + 65_535))
        let url = try write(built.data, named: "password-descriptor.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .unsafeArchive)
            XCTAssertFalse(error.localizedDescription.contains(canary))
        }
        XCTAssertFalse(log.overlaps(secretRange))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    private func declaredHTMLCompressedSizeReadsNothingPastTheDoctypePrefix() throws {
        let marker = "PAROL-CANARY-77421"
        var body = Data(repeating: UInt8(ascii: "A"), count: 512)
        body.append(Data(String(repeating: marker, count: 8).utf8))
        let bookmarks = Data("""
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p><DT><A HREF="https://example.com/kept">Kept</A></DL>
        """.utf8)
        var built = storedZip([
            ("Пароли.html", body),
            ("Padding.bin", Data(repeating: 0x62, count: 80_000)),
            ("Bookmarks.html", bookmarks),
        ])
        let payload = try XCTUnwrap(built.payloads["Пароли.html"])
        try declareDataDescriptor(of: "Пароли.html", in: &built.data, compressed: 600, uncompressed: 600)
        XCTAssertGreaterThanOrEqual(payload.count, 600)
        XCTAssertLessThan(payload.lowerBound + 512, built.data.count - (22 + 65_535))
        let url = try write(built.data, named: "paroli-declared.zip")
        let log = ImportReadLog()
        let parsed = try ImportSanitizer.importZIP(at: url, readLog: log)
        let encoded = String(decoding: try JSONEncoder().encode(parsed.batch), as: UTF8.self)
        XCTAssertFalse(encoded.contains(marker))
        XCTAssertEqual(parsed.batch.bookmarks.map(\.url.absoluteString), ["https://example.com/kept"])
        XCTAssertFalse(log.overlaps(payload.lowerBound + 512..<payload.upperBound))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    private func passwordHTMLWithoutDoctypeIsNeverInflatedOrCopied() throws {
        let canary = "PAROL-CANARY-77421"
        var passwords = Data(repeating: UInt8(ascii: "A"), count: 600)
        passwords.append(Data(canary.utf8))
        let bookmarks = Data("""
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p><DT><A HREF="https://example.com/kept">Kept</A></DL>
        """.utf8)
        let built = storedZip([
            ("Пароли.html", passwords),
            ("Bookmarks.html", bookmarks),
        ])
        let url = try write(built.data, named: "paroli.zip")
        let log = ImportReadLog()
        let parsed = try ImportSanitizer.importZIP(at: url, readLog: log)
        let encoded = String(decoding: try JSONEncoder().encode(parsed.batch), as: UTF8.self)
        let payload = try XCTUnwrap(built.payloads["Пароли.html"])
        XCTAssertFalse(encoded.contains(canary))
        XCTAssertFalse(String(describing: parsed.rejections).contains(canary))
        XCTAssertEqual(parsed.skippedByName, 1)
        XCTAssertEqual(parsed.batch.bookmarks.map(\.url.absoluteString), ["https://example.com/kept"])
        XCTAssertFalse(log.overlaps(payload.lowerBound + 512..<payload.upperBound))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    private func secondBookmarkHTMLInOneProfileIsRejected() throws {
        let html = Data("<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<DL><p></DL>\n".utf8)
        var secret = Data("<!DOCTYPE NETSCAPE-Bookmark-file-1>\n".utf8)
        secret.append(Data(repeating: UInt8(ascii: "A"), count: 512))
        secret.append(Data(canary.utf8))
        let built = storedZip([
            ("Work/Bookmarks.html", html),
            ("Work/ReadingList.html", secret),
        ])
        let url = try write(built.data, named: "two-html.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .unsafeArchive)
            XCTAssertFalse(error.localizedDescription.contains(canary))
        }
        let payload = try XCTUnwrap(built.payloads["Work/ReadingList.html"])
        XCTAssertGreaterThanOrEqual(payload.count, 512)
        XCTAssertFalse(log.overlaps(payload.lowerBound + 512..<payload.upperBound))
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    func testQuotedClosingTagsDoNotBypassFolderDepth() throws {
        let piece = Data("<H3>F</H3><DL x=\"></DL>\">".utf8)
        var html = Data()
        html.reserveCapacity(piece.count * 100_000 + 10_000 * 40)
        for _ in 0..<100_000 {
            html.append(piece)
        }
        let link = Data("<A HREF=\"https://example.com/\">t</A>".utf8)
        for _ in 0..<10_000 {
            html.append(link)
        }
        let before = residentBytes()
        let started = ContinuousClock().now
        XCTAssertThrowsError(try ImportSanitizer.scanBookmarks(html)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .bookmarksTooDeep)
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        let after = residentBytes()
        if before > 0 {
            XCTAssertLessThan(after, before + UInt64(80 * 1024 * 1024))
        }
        try deeplyNestedBookmarkFoldersAreRejectedQuickly()
        try folderDepthTimesLinkCountIsCapped()
    }

    private func folderDepthTimesLinkCountIsCapped() throws {
        var html = Data()
        let open = Data("<DL><DT><H3>F</H3>".utf8)
        for _ in 0..<64 {
            html.append(open)
        }
        let link = Data("<A HREF=\"https://e.com/\">t</A>".utf8)
        let links = (5_000_000 / 64) + 1
        html.reserveCapacity(html.count + link.count * links)
        for _ in 0..<links {
            html.append(link)
        }
        XCTAssertThrowsError(try ImportSanitizer.scanBookmarks(html)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .bookmarkPathsTooLarge)
        }
    }

    private func forgedZIP64LocatorDoesNotTrap() throws {
        for offset in [UInt64(Int.max), UInt64.max] {
            let built = storedZip([
                ("History.json", Data("{}".utf8)),
                ("Passwords.csv", Data(canary.utf8)),
            ])
            var data = built.data
            let secret = try XCTUnwrap(built.payloads["Passwords.csv"])
            let eocd = try endOfCentralDirectory(data)
            XCTAssertGreaterThanOrEqual(eocd, 20)
            write32(&data, eocd + 16, 0xFFFF_FFFF)
            data[eocd - 20] = 0x50
            data[eocd - 19] = 0x4B
            data[eocd - 18] = 0x06
            data[eocd - 17] = 0x07
            write32(&data, eocd - 16, 0)
            write64(&data, eocd - 12, offset)
            write32(&data, eocd - 4, 1)
            let url = try write(data, named: "zip64-\(offset).zip")
            let log = ImportReadLog()
            XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
                XCTAssertEqual(error as? ImportSanitizerError, .unsafeArchive)
                XCTAssertFalse(error.localizedDescription.contains(canary))
            }
            XCTAssertFalse(log.overlaps(secret))
            XCTAssertLessThanOrEqual(log.largestRead, 65_536)
        }
    }

    private func declaredStoredEntryOverEntryCapIsRejectedBeforeALargeRead() throws {
        var data = storedZip([("History.json", Data("{}".utf8))]).data
        let declared = 500 * 1024 * 1024
        let record = try centralRecord(in: data, named: "History.json")
        let local = read32(data, record.range.lowerBound + 42)
        write32(&data, record.range.lowerBound + 20, declared)
        write32(&data, record.range.lowerBound + 24, declared)
        write32(&data, local + 18, declared)
        write32(&data, local + 22, declared)
        let url = try write(data, named: "huge-declared.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .inflationBudget)
        }
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    private func historyVisitCountBeyondTwoToTheFiftyThreeIsRejected() throws {
        let json = Data("""
        {"metadata":{"data_type":"history"},"history":[{"url":"https://example.com/h","title":"\(canary)","time_usec":5000000,"visits_count":9223372036854775808}]}
        """.utf8)
        let built = storedZip([("History.json", json)])
        let url = try write(built.data, named: "huge-count.zip")
        let log = ImportReadLog()
        XCTAssertThrowsError(try ImportSanitizer.importZIP(at: url, readLog: log)) { error in
            XCTAssertEqual(error as? ImportSanitizerError, .historyNumber)
            XCTAssertFalse(error.localizedDescription.contains("9223372036854775808"))
            XCTAssertFalse(error.localizedDescription.contains(canary))
        }
        XCTAssertLessThanOrEqual(log.largestRead, 65_536)
    }

    private func write(_ data: Data, named name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func writeBomb(to url: URL, names: [String]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (index, name) in names.enumerated() {
            let count = index == names.count - 1 ? 20 * 1024 * 1024 : 60 * 1024 * 1024
            let payload = historyPayload(byteCount: count)
            try archive.addEntry(
                with: name,
                type: .file,
                uncompressedSize: Int64(payload.count),
                compressionMethod: .deflate,
                provider: { position, size in
                    let start = Int(position)
                    guard start < payload.count else { return Data() }
                    let end = min(start + size, payload.count)
                    return payload.subdata(in: start..<end)
                }
            )
        }
        let bookmark = Data("<DL><p><DT><A HREF=\"https://example.com/kept\">\(canary)</A></DL>".utf8)
        try archive.addEntry(
            with: "Bookmarks.html",
            type: .file,
            uncompressedSize: Int64(bookmark.count),
            compressionMethod: .none,
            provider: { position, size in
                let start = Int(position)
                guard start < bookmark.count else { return Data() }
                let end = min(start + size, bookmark.count)
                return bookmark.subdata(in: start..<end)
            }
        )
    }

    private func historyPayload(byteCount: Int) -> Data {
        let prefix = Data("{\"metadata\":{\"data_type\":\"history\"},\"history\":[{\"url\":\"https://ok.example/\",\"title\":\"".utf8)
        let suffix = Data("\",\"time_usec\":1,\"visits_count\":1}]}".utf8)
        let pad = byteCount - prefix.count - suffix.count
        precondition(pad > 0)
        var data = Data()
        data.reserveCapacity(byteCount)
        data.append(prefix)
        data.append(Data(repeating: UInt8(ascii: "A"), count: pad))
        data.append(suffix)
        return data
    }
}

private func appendDuplicateCentralRecord(_ data: inout Data, copying name: String, localOffset: Int) throws {
    let record = try centralRecord(in: data, named: name)
    var copy = Data(data[record.range])
    write32(&copy, 42, localOffset)
    let eocd = try endOfCentralDirectory(data)
    let entriesOnDisk = read16(data, eocd + 8)
    let entriesTotal = read16(data, eocd + 10)
    let directorySize = read32(data, eocd + 12)
    data.insert(contentsOf: copy, at: eocd)
    let moved = eocd + copy.count
    write16(&data, moved + 8, entriesOnDisk + 1)
    write16(&data, moved + 10, entriesTotal + 1)
    write32(&data, moved + 12, directorySize + copy.count)
}

/// Sets bit 3 on the local and central headers and replaces both size fields.
private func declareDataDescriptor(
    of name: String,
    in data: inout Data,
    compressed: Int,
    uncompressed: Int
) throws {
    let record = try centralRecord(in: data, named: name)
    let local = read32(data, record.range.lowerBound + 42)
    write16(&data, record.range.lowerBound + 8, read16(data, record.range.lowerBound + 8) | 0x0008)
    write16(&data, local + 6, read16(data, local + 6) | 0x0008)
    write32(&data, record.range.lowerBound + 20, compressed)
    write32(&data, record.range.lowerBound + 24, uncompressed)
    write32(&data, local + 18, compressed)
    write32(&data, local + 22, uncompressed)
}

private func widenCompressedSize(of name: String, in data: inout Data, by extra: Int) throws {
    let record = try centralRecord(in: data, named: name)
    let compressed = read32(data, record.range.lowerBound + 20) + extra
    let local = read32(data, record.range.lowerBound + 42)
    write32(&data, record.range.lowerBound + 20, compressed)
    write32(&data, local + 18, compressed)
}

private struct CentralRecord {
    var range: Range<Int>
}

private func centralRecord(in data: Data, named name: String) throws -> CentralRecord {
    let eocd = try endOfCentralDirectory(data)
    var cursor = read32(data, eocd + 16)
    let end = cursor + read32(data, eocd + 12)
    while cursor + 46 <= end {
        guard read32(data, cursor) == 0x02014b50 else { break }
        let nameLength = read16(data, cursor + 28)
        let extraLength = read16(data, cursor + 30)
        let commentLength = read16(data, cursor + 32)
        let start = cursor + 46
        let nameEnd = start + nameLength
        let found = String(decoding: data[start..<nameEnd], as: UTF8.self)
        let recordEnd = nameEnd + extraLength + commentLength
        if found == name {
            return CentralRecord(range: cursor..<recordEnd)
        }
        cursor = recordEnd
    }
    throw CocoaError(.fileReadCorruptFile)
}

private func endOfCentralDirectory(_ data: Data) throws -> Int {
    guard data.count >= 22 else { throw CocoaError(.fileReadCorruptFile) }
    var index = data.count - 22
    let floor = max(0, data.count - 22 - 65_535)
    while index >= floor {
        if data[index] == 0x50, data[index + 1] == 0x4B, data[index + 2] == 0x05, data[index + 3] == 0x06 {
            return index
        }
        if index == 0 { break }
        index -= 1
    }
    throw CocoaError(.fileReadCorruptFile)
}

private func patchUncompressedSize(of names: Set<String>, in data: inout Data, to value: Int) throws -> Int {
    let eocd = try endOfCentralDirectory(data)
    var cursor = read32(data, eocd + 16)
    let end = cursor + read32(data, eocd + 12)
    var patched = 0
    while cursor + 46 <= end {
        guard read32(data, cursor) == 0x02014b50 else { break }
        let nameLength = read16(data, cursor + 28)
        let extraLength = read16(data, cursor + 30)
        let commentLength = read16(data, cursor + 32)
        let local = read32(data, cursor + 42)
        let start = cursor + 46
        let nameEnd = start + nameLength
        let found = String(decoding: data[start..<nameEnd], as: UTF8.self)
        if names.contains(found) {
            write32(&data, cursor + 24, value)
            write32(&data, local + 22, value)
            patched += 1
        }
        cursor = nameEnd + extraLength + commentLength
    }
    return patched
}

private func zipPayloadRanges(_ data: Data) -> [String: Range<Int>] {
    guard let eocd = try? endOfCentralDirectory(data) else { return [:] }
    var cursor = read32(data, eocd + 16)
    let end = cursor + read32(data, eocd + 12)
    var ranges: [String: Range<Int>] = [:]
    while cursor + 46 <= end && cursor + 4 <= data.count {
        guard read32(data, cursor) == 0x02014b50 else { break }
        let compressed = read32(data, cursor + 20)
        let nameLength = read16(data, cursor + 28)
        let extraLength = read16(data, cursor + 30)
        let commentLength = read16(data, cursor + 32)
        let local = read32(data, cursor + 42)
        let start = cursor + 46
        let nameEnd = start + nameLength
        guard nameEnd <= data.count, local + 30 <= data.count else { break }
        let name = String(decoding: data[start..<nameEnd], as: UTF8.self)
        let localName = read16(data, local + 26)
        let localExtra = read16(data, local + 28)
        let payload = local + 30 + localName + localExtra
        ranges[name] = payload..<(payload + compressed)
        cursor = nameEnd + extraLength + commentLength
    }
    return ranges
}

private func read16(_ data: Data, _ offset: Int) -> Int {
    Int(data[offset]) | (Int(data[offset + 1]) << 8)
}

private func read32(_ data: Data, _ offset: Int) -> Int {
    var value = 0
    for shift in 0..<4 {
        value |= Int(data[offset + shift]) << (8 * shift)
    }
    return value
}

private func write16(_ data: inout Data, _ offset: Int, _ value: Int) {
    data[offset] = UInt8(value & 0xFF)
    data[offset + 1] = UInt8((value >> 8) & 0xFF)
}

private func write32(_ data: inout Data, _ offset: Int, _ value: Int) {
    var rest = value
    for shift in 0..<4 {
        data[offset + shift] = UInt8(rest & 0xFF)
        rest >>= 8
    }
}

private func write64(_ data: inout Data, _ offset: Int, _ value: UInt64) {
    var rest = value
    for shift in 0..<8 {
        data[offset + shift] = UInt8(rest & 0xFF)
        rest >>= 8
    }
}

private func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.stride / MemoryLayout<integer_t>.stride)
    let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPointer, &count)
        }
    }
    guard result == KERN_SUCCESS else { return 0 }
    return info.resident_size
}
