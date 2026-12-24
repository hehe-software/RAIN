// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import OSLog

nonisolated struct FilterListMeta: Codable, Sendable {
    var etag: String?
    var lastModified: String?
    var fetched: Date
    var bytes: Int
    /// The last download attempt, successful or not. Absent on records written before 3d.5.
    var attempted: Date? = nil
}

actor FilterListDownloader {
    static let shared = FilterListDownloader()

    private let session: URLSession
    private let now: @Sendable () -> Date
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "FilterListDownloader")
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(session: URLSession? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        if let session {
            self.session = session
        } else {
            let configuration = RainNetwork.ephemeralConfiguration()
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 120
            configuration.httpAdditionalHeaders = [
                "User-Agent": "RainBrowser/1.0",
                "Accept": "text/plain,*/*",
            ]
            self.session = URLSession(configuration: configuration)
        }
    }

    func updateIfStale(entries: [FilterListEntry], hours: Int) async -> [String] {
        var changed: [String] = []
        for entry in entries {
            if isStale(entry, hours: hours) {
                if await fetch(entry) {
                    changed.append(entry.id)
                } else if FileManager.default.fileExists(atPath: BrowserFilterStorage.listTextURL(entry.id).path),
                          CompiledRuleIndex.load()?.byList[entry.id] == nil {
                    changed.append(entry.id)
                }
            }
        }
        return changed
    }

    /// The enabled lists' window starts (see `FilterRefreshPolicy.windowStart`).
    func freshness(entries: [FilterListEntry]) -> FilterListFreshness {
        var oldest: Date?
        var oldestWithoutText: Date?
        var neverTried = false
        for entry in entries {
            let meta = loadMeta(entry.id)
            let hasText = hasText(entry.id)
            let start = FilterRefreshPolicy.windowStart(
                downloaded: hasText ? meta?.fetched : nil,
                attempted: meta?.attempted
            )
            if !hasText {
                let textStart = start ?? .distantPast
                oldestWithoutText = min(oldestWithoutText ?? textStart, textStart)
            }
            if let start {
                oldest = min(oldest ?? start, start)
            } else {
                neverTried = true
            }
        }
        return FilterListFreshness(oldest: neverTried ? nil : oldest ?? now(), oldestWithoutText: oldestWithoutText)
    }

    /// Tries each list that has no text yet. One request each; the others wait for their window.
    func updateWithoutText(entries: [FilterListEntry]) async -> [String] {
        var changed: [String] = []
        for entry in entries where !hasText(entry.id) {
            if await fetch(entry) {
                changed.append(entry.id)
            }
        }
        return changed
    }

    private func hasText(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: BrowserFilterStorage.listTextURL(id).path)
    }

    func updateNow(entries: [FilterListEntry]) async -> [String] {
        var changed: [String] = []
        for entry in entries {
            if await fetch(entry) {
                changed.append(entry.id)
            }
        }
        return changed
    }

    private func isStale(_ entry: FilterListEntry, hours: Int) -> Bool {
        let textURL = BrowserFilterStorage.listTextURL(entry.id)
        guard FileManager.default.fileExists(atPath: textURL.path) else { return true }
        guard let meta = loadMeta(entry.id) else { return true }
        let window = TimeInterval(max(hours, 1)) * 3600
        return now().timeIntervalSince(meta.fetched) >= window
    }

    /// Returns true when the on-disk list body changed. 304 keeps the file.
    /// Accepts `http` as well as `https` (ATS already allows arbitrary loads).
    private func fetch(_ entry: FilterListEntry) async -> Bool {
        recordAttempt(entry.id)
        let scheme = entry.url.scheme?.lowercased()
        guard scheme == "https" || scheme == "http" else {
            logger.error("skip \(entry.id, privacy: .public) unsupported scheme")
            FilterLog.log("browser-filters", "download \(entry.id) unsupported scheme")
            return false
        }
        var request = URLRequest(url: entry.url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let meta = loadMeta(entry.id) {
            if let etag = meta.etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastModified = meta.lastModified, !lastModified.isEmpty {
                request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            if http.statusCode == 304 {
                touchMeta(entry.id, bytes: fileBytes(entry.id))
                logger.info("304 \(entry.id, privacy: .public)")
                return false
            }
            guard (200..<300).contains(http.statusCode) else {
                logger.error("fetch \(entry.id, privacy: .public) HTTP \(http.statusCode)")
                FilterLog.log("browser-filters", "download \(entry.id) HTTP \(http.statusCode)")
                return false
            }
            let textURL = BrowserFilterStorage.listTextURL(entry.id)
            try data.write(to: textURL, options: .atomic)
            let meta = FilterListMeta(
                etag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                fetched: now(),
                bytes: data.count,
                attempted: now()
            )
            saveMeta(meta, id: entry.id)
            logger.info("downloaded \(entry.id, privacy: .public) \(data.count) bytes")
            return true
        } catch {
            logger.error("fetch \(entry.id, privacy: .public) \(error.localizedDescription, privacy: .public)")
            FilterLog.log("browser-filters", "download \(entry.id) \(error.localizedDescription)")
            return false
        }
    }

    private func loadMeta(_ id: String) -> FilterListMeta? {
        guard let data = try? Data(contentsOf: BrowserFilterStorage.listMetaURL(id)) else { return nil }
        return try? decoder.decode(FilterListMeta.self, from: data)
    }

    private func saveMeta(_ meta: FilterListMeta, id: String) {
        guard let data = try? encoder.encode(meta) else { return }
        try? data.write(to: BrowserFilterStorage.listMetaURL(id), options: .atomic)
    }

    private func touchMeta(_ id: String, bytes: Int) {
        var meta = loadMeta(id) ?? FilterListMeta(etag: nil, lastModified: nil, fetched: now(), bytes: bytes)
        meta.fetched = now()
        meta.attempted = meta.fetched
        meta.bytes = bytes
        saveMeta(meta, id: id)
    }

    /// A list that keeps failing is retried on the background check's slower failure cadence,
    /// instead of making every check and every launch treat it as never downloaded.
    private func recordAttempt(_ id: String) {
        var meta = loadMeta(id) ?? FilterListMeta(
            etag: nil,
            lastModified: nil,
            fetched: Date(timeIntervalSince1970: 0),
            bytes: 0
        )
        meta.attempted = now()
        saveMeta(meta, id: id)
    }

    private func fileBytes(_ id: String) -> Int {
        let path = BrowserFilterStorage.listTextURL(id).path
        let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int
        return size ?? 0
    }
}
