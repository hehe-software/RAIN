// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import zlib

/// Only fixed event names reach this sink; never file names or CSV values.
final class PasswordImportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    let reads = ImportReadLog()
    enum Event: String { case csvRead, passwordsEntryOpened, parsed, saved, cancelled, failed }
    func record(_ event: Event) { lock.lock(); storage.append(event.rawValue); lock.unlock() }
    var events: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

/// Inverts ImportSanitizer's file/range allowlist. No Archive initialization or
/// backwards footer scan: either can read excluded local headers and payloads.
/// Classic, single-disk, comment-free ZIPs are supported; other layouts fail closed.
enum PasswordExportReader {
    static func read(_ url: URL, log: PasswordImportLog? = nil) throws -> PasswordCSVResult {
        do {
            try Task.checkCancellation()
            guard ["csv", "zip"].contains(url.pathExtension.lowercased()) else { throw PasswordImportError.unreadable }
            let file = try PasswordImportFile(url: url, log: log?.reads)
            let result: PasswordCSVResult
            if url.pathExtension.lowercased() == "zip" {
                result = try readZIP(file, log: log)
            } else {
                guard file.size <= PasswordCSVImporter.maximumBytes else { throw PasswordImportError.tooLarge }
                var bytes = try file.read(at: 0, count: file.size)
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                log?.record(.csvRead)
                result = try PasswordCSVImporter.parse(bytes)
            }
            log?.record(.parsed)
            return result
        } catch let error as PasswordImportError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw PasswordImportError.unreadable }
    }

    private struct Entry {
        let name: Data
        let offset: Int
        let compressed: Int
        let expanded: Int
        let flags: Int
        let method: Int
        let checksum: UInt32
    }

    private static func readZIP(_ file: PasswordImportFile, log: PasswordImportLog?) throws -> PasswordCSVResult {
        guard file.size >= 22 else { throw PasswordImportError.unsafeZIP }
        // Accepted limitation: a ZIP truncated exactly after PaymentCards.json
        // makes the EOCD check read its final 22 bytes before rejecting it.
        // Those bytes are never parsed as card data or retained.
        let footerOffset = file.size - 22
        let footer = try file.read(at: footerOffset, count: 22)
        guard try number(footer, 0, 4) == 0x06054b50,
              try number(footer, 4, 2) == 0, try number(footer, 6, 2) == 0,
              try number(footer, 20, 2) == 0 else { throw PasswordImportError.unsafeZIP }
        let count = try number(footer, 10, 2)
        guard count <= 1_000, try number(footer, 8, 2) == count else { throw PasswordImportError.unsafeZIP }
        let directory = try number(footer, 16, 4)
        let length = try number(footer, 12, 4)
        // Subtraction-based bounds checks avoid overflow on adversarial lengths.
        guard directory <= footerOffset, length == footerOffset - directory else { throw PasswordImportError.unsafeZIP }
        var cursor = directory
        var entries: [Entry] = []
        for _ in 0..<count {
            try Task.checkCancellation()
            guard cursor <= footerOffset, 46 <= footerOffset - cursor else { throw PasswordImportError.unsafeZIP }
            let header = try file.read(at: cursor, count: 46)
            guard try number(header, 0, 4) == 0x02014b50,
                  try number(header, 34, 2) == 0 else { throw PasswordImportError.unsafeZIP }
            let nameSize = try number(header, 28, 2)
            let extraSize = try number(header, 30, 2)
            let commentSize = try number(header, 32, 2)
            let recordSize = 46 + nameSize + extraSize + commentSize
            guard nameSize > 0, nameSize <= 4_096, recordSize <= footerOffset - cursor else { throw PasswordImportError.unsafeZIP }
            let name = try file.read(at: cursor + 46, count: nameSize)
            let entry = try Entry(name: name, offset: number(header, 42, 4),
                                  compressed: number(header, 20, 4), expanded: number(header, 24, 4),
                                  flags: number(header, 8, 2), method: number(header, 10, 2),
                                  checksum: UInt32(number(header, 16, 4)))
            // Reject ZIP64 sentinels and impossible local ranges without reading them.
            guard entry.offset < directory, entry.compressed < 0xffff_ffff,
                  entry.expanded < 0xffff_ffff, 30 <= directory - entry.offset,
                  entry.compressed <= directory - entry.offset - 30 else { throw PasswordImportError.unsafeZIP }
            entries.append(entry)
            cursor += recordSize
        }
        guard cursor == footerOffset else { throw PasswordImportError.unsafeZIP }
        entries.sort { $0.offset < $1.offset }
        for index in entries.indices {
            let end = index + 1 < entries.count ? entries[index + 1].offset : directory
            let entry = entries[index]
            guard end > entry.offset, 30 <= end - entry.offset,
                  entry.compressed <= end - entry.offset - 30 else { throw PasswordImportError.unsafeZIP }
        }
        let candidates = entries.indices.filter { index in
            guard let path = String(data: entries[index].name, encoding: .utf8) else { return false }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            return parts.last == "Passwords.csv" && !path.hasPrefix("/") && !parts.contains("..")
        }
        guard !candidates.isEmpty else { throw PasswordImportError.missingPasswords }
        guard candidates.count == 1 else { throw PasswordImportError.ambiguousPasswords }
        let selected = candidates[0]
        let entry = entries[selected]
        guard entry.expanded <= PasswordCSVImporter.maximumBytes,
              entry.compressed <= PasswordCSVImporter.maximumBytes else { throw PasswordImportError.tooLarge }
        guard entry.flags & ~0x080e == 0, entry.flags & 1 == 0,
              entry.method == 0 || entry.method == 8 else { throw PasswordImportError.unsafeZIP }
        // Only the selected local header is read. Other entries' offsets fence it in.
        let boundary = selected + 1 < entries.count ? entries[selected + 1].offset : directory
        let local = try file.read(at: entry.offset, count: 30)
        guard try number(local, 0, 4) == 0x04034b50,
              try number(local, 6, 2) == entry.flags, try number(local, 8, 2) == entry.method else { throw PasswordImportError.unsafeZIP }
        let nameSize = try number(local, 26, 2)
        let extraSize = try number(local, 28, 2)
        let headerSize = 30 + nameSize + extraSize
        guard headerSize <= boundary - entry.offset,
              entry.compressed <= boundary - entry.offset - headerSize,
              nameSize == entry.name.count else { throw PasswordImportError.unsafeZIP }
        guard try file.read(at: entry.offset + 30, count: nameSize) == entry.name else { throw PasswordImportError.unsafeZIP }
        if entry.flags & 8 == 0 {
            guard try number(local, 18, 4) == entry.compressed,
                  try number(local, 22, 4) == entry.expanded,
                  try UInt32(number(local, 14, 4)) == entry.checksum else { throw PasswordImportError.unsafeZIP }
        }
        let payload = entry.offset + headerSize
        var csv = Data()
        defer { csv.resetBytes(in: 0..<csv.count) }
        log?.record(.passwordsEntryOpened)
        if entry.method == 0 {
            guard entry.compressed == entry.expanded else { throw PasswordImportError.unsafeZIP }
            csv = try file.read(at: payload, count: entry.compressed)
        } else {
            try inflate(entry, file: file, payload: payload, into: &csv)
        }
        let checksum = csv.withUnsafeBytes { bytes in
            UInt32(truncatingIfNeeded: zlib.crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count)))
        }
        guard csv.count == entry.expanded, checksum == entry.checksum else { throw PasswordImportError.unsafeZIP }
        return try PasswordCSVImporter.parse(csv)
    }

    private static func inflate(_ entry: Entry, file: PasswordImportFile, payload: Int, into csv: inout Data) throws {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw PasswordImportError.unsafeZIP }
        defer { inflateEnd(&stream) }
        var consumed = 0
        var output = [UInt8](repeating: 0, count: 64 * 1_024)
        defer { _ = output.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        var status = Z_OK
        while status != Z_STREAM_END {
            try Task.checkCancellation()
            guard consumed < entry.compressed else { throw PasswordImportError.unsafeZIP }
            let count = min(64 * 1_024, entry.compressed - consumed)
            var input = try file.read(at: payload + consumed, count: count)
            defer { input.resetBytes(in: 0..<input.count) }
            try input.withUnsafeBytes { source in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(count)
                repeat {
                    try Task.checkCancellation()
                    let before = stream.avail_in
                    let produced = output.withUnsafeMutableBytes { destination -> Int in
                        stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress
                        stream.avail_out = uInt(destination.count)
                        status = zlib.inflate(&stream, Z_NO_FLUSH)
                        return destination.count - Int(stream.avail_out)
                    }
                    guard status == Z_OK || status == Z_STREAM_END,
                          status == Z_STREAM_END || produced > 0 || stream.avail_in < before else { throw PasswordImportError.unsafeZIP }
                    guard produced <= entry.expanded - csv.count else { throw PasswordImportError.tooLarge }
                    csv.append(contentsOf: output.prefix(produced))
                } while status != Z_STREAM_END && (stream.avail_in > 0 || stream.avail_out == 0)
            }
            consumed += count
        }
        guard consumed == entry.compressed, stream.avail_in == 0 else { throw PasswordImportError.unsafeZIP }
    }

    /// Decode only after checking the complete field; never use unaligned loads.
    private static func number(_ data: Data, _ offset: Int, _ width: Int) throws -> Int {
        guard offset >= 0, offset <= data.count, width <= data.count - offset else { throw PasswordImportError.unsafeZIP }
        var value = 0
        for index in 0..<width { value |= Int(data[data.startIndex + offset + index]) << (8 * index) }
        return value
    }
}

/// Every actual read is bounded and logged, including the footer. Unlike the
/// bookmark sanitizer, no search reads are hidden from the range log.
private final class PasswordImportFile {
    let size: Int
    private let handle: FileHandle
    private let log: ImportReadLog?

    init(url: URL, log: ImportReadLog?) throws {
        let handle = try FileHandle(forReadingFrom: url)
        do {
            let size = try handle.seekToEnd()
            guard let value = Int(exactly: size) else { throw PasswordImportError.unreadable }
            self.size = value
            self.handle = handle
            self.log = log
        } catch {
            try? handle.close()
            throw error
        }
    }

    deinit { try? handle.close() }

    func read(at offset: Int, count: Int) throws -> Data {
        try Task.checkCancellation()
        guard offset >= 0, count >= 0, offset <= size, count <= size - offset else { throw PasswordImportError.unsafeZIP }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: count) ?? Data()
        log?.add(offset: offset, count: data.count)
        guard data.count == count else { throw PasswordImportError.unreadable }
        return data
    }
}
