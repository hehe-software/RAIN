// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropImport
import RaindropModels
import ZIPFoundation

enum Fixture {
    static func data(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(name)
        return try Data(contentsOf: url)
    }

    static func text(_ name: String) throws -> String {
        let data = try self.data(name)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return text
    }
}

func surface(_ batch: ImportBatch) -> String {
    let encoded = (try? JSONEncoder().encode(batch)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    return String(reflecting: batch) + "\n" + String(describing: batch) + "\n" + encoded
}

func makeZip(entries: [(name: String, data: Data)]) throws -> URL {
    let archive = try Archive(accessMode: .create)
    for entry in entries {
        let payload = entry.data
        try archive.addEntry(
            with: entry.name,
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
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("raindrop-test-\(UUID().uuidString).zip")
    try (archive.data ?? Data()).write(to: url)
    return url
}

/// Deflated zeros. `uncompressed` is the size written into the ZIP headers.
func makeZeroZip(entries: [(name: String, uncompressed: Int)]) throws -> URL {
    let archive = try Archive(accessMode: .create)
    for entry in entries {
        let uncompressed = Int64(entry.uncompressed)
        try archive.addEntry(
            with: entry.name,
            type: .file,
            uncompressedSize: uncompressed,
            compressionMethod: .deflate,
            provider: { position, size in
                let remaining = uncompressed - position
                if remaining <= 0 || size <= 0 { return Data() }
                return Data(count: Int(min(Int64(size), remaining)))
            }
        )
    }
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("raindrop-test-\(UUID().uuidString).zip")
    try (archive.data ?? Data()).write(to: url)
    return url
}

func importZip(entries: [(name: String, data: Data)]) throws -> ImportBatch {
    let url = try makeZip(entries: entries)
    defer { try? FileManager.default.removeItem(at: url) }
    return try SafariArchiveImporter.importArchive(at: url)
}
