// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import OSLog

/// What agents did, one JSON line per call or consent event, in Rain's container
/// (mac-agent-bridge D11). Never page text, typed text, element names, paths or queries:
/// the host is the registrable domain only.
final class AgentActivityLog: @unchecked Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var time: Date
        var agent: String
        var event: String
        var host: String?
        var result: String
        var milliseconds: Int?
    }

    static let keptDays: TimeInterval = 30 * 24 * 3600
    static let keptLines = 5_000
    private static let logger = Logger(subsystem: "hehe.software.rain", category: "agent")

    let fileURL: URL
    private let queue = DispatchQueue(label: "rain.agent.log")
    /// Appends since the last trim; the file is trimmed every 250, so it stays bounded
    /// while Rain runs, not only at launch.
    private var appendsSinceTrim = 0

    init(fileURL: URL) {
        self.fileURL = fileURL
        queue.async { [fileURL] in Self.trim(fileURL, now: Date()) }
    }

    static var defaultURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("RainMac", isDirectory: true).appendingPathComponent("agent-activity.jsonl")
    }

    func append(_ entry: Entry) {
        Self.logger.info("agent \(entry.agent, privacy: .public) \(entry.event, privacy: .public) \(entry.result, privacy: .public) host \(entry.host ?? "-", privacy: .private)")
        queue.async { [self, fileURL] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard var line = try? encoder.encode(entry) else { return }
            line.append(0x0A)
            let manager = FileManager.default
            try? manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: fileURL.path) {
                manager.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
                try? handle.close()
            }
            self.appendsSinceTrim += 1
            if self.appendsSinceTrim >= 250 {
                self.appendsSinceTrim = 0
                Self.trim(fileURL, now: Date())
            }
        }
    }

    /// Newest first.
    func entries(limit: Int = 500) -> [Entry] {
        queue.sync { Array(Self.read(fileURL).suffix(limit).reversed()) }
    }

    func clear() {
        queue.sync { try? FileManager.default.removeItem(at: fileURL) }
    }

    /// Waits for every append queued so far (tests read the file afterwards).
    func flush() { queue.sync {} }

    private static func read(_ url: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(Entry.self, from: Data($0)) }
    }

    private static func trim(_ url: URL, now: Date) {
        let all = read(url)
        let kept = all.filter { now.timeIntervalSince($0.time) < keptDays }.suffix(keptLines)
        guard kept.count != all.count else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for entry in kept {
            guard let line = try? encoder.encode(entry) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        try? data.write(to: url, options: .atomic)
    }
}
