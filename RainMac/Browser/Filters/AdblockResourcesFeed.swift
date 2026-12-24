// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//  Scriptlet library (`resources.json`) refresh. The filter lists refresh daily,
//  but the scriptlets their `+js(...)` rules call shipped only inside the app,
//  so a rule naming a scriptlet the app lacked was dropped silently. Rain now
//  pulls a signed copy from hehe.software on the list cadence and applies it to
//  the live engines. The bundled copy stays as the fallback.
//

import CryptoKit
import Foundation
import OSLog

enum ResourceLibraryError: Error, Equatable {
    case removalFailed
}

nonisolated enum AdblockResources {
    /// Ed25519 public key (raw, base64). The private key lives with the owner's
    /// signing step, outside git.
    static let publicKeyBase64 = "vDt8LFFi47f0XTy7db1htbdBo7OcJXIKLkAXtIoZAhs="

    static let feedURL = URL(string: "https://www.hehe.software/rain/adblock/v2/resources.signed.json")!

    static var storedURL: URL { BrowserFilterStorage.root.appendingPathComponent("resources.json") }
    static var metaURL: URL { BrowserFilterStorage.root.appendingPathComponent("resources.meta.json") }
    /// Payload and version metadata. One atomic replace is the only commit.
    static var recordURL: URL { BrowserFilterStorage.root.appendingPathComponent("resources.record.json") }
    /// An unreadable record is renamed here. Its presence is the version floor until a new record is stored.
    static var corruptRecordURL: URL { recordURL.appendingPathExtension("corrupt") }

    /// Signed-feed version of the `resources.json` bytes shipped in the bundle. Unix seconds.
    static let bundledVersion = 1_791_757_175

    /// Deletes leftover `resources.json` and `resources.meta.json`. They are never read.
    static func prepareStorage() {
        let files = FileManager.default
        for url in [storedURL, metaURL] where files.fileExists(atPath: url.path) {
            try? files.removeItem(at: url)
        }
    }

    /// The library engines use. Disabled config and a missing or unreadable record both use the bundle.
    static func currentJSON() -> String? {
        prepareStorage()
        if RainConfiguration.resourcesEnabled,
           case .ready(let record) = loadRecord(),
           isResourceLibrary(record.payload),
           let text = String(data: record.payload, encoding: .utf8) {
            return text
        }
        return BrowserFilterStorage.bundledResourcesJSON()
    }

    enum RecordLoad {
        case absent
        case ready(AdblockResourceRecord)
        case unreadable
    }

    /// Absence is a missing file. A read or decode failure is moved aside and reported as unreadable.
    static func loadRecord() -> RecordLoad {
        let data: Data
        do {
            data = try Data(contentsOf: recordURL)
        } catch {
            if isMissingFile(error) { return .absent }
            quarantineRecord()
            return .unreadable
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let record = try? decoder.decode(AdblockResourceRecord.self, from: data) else {
            quarantineRecord()
            return .unreadable
        }
        return .ready(record)
    }

    static func quarantineExists() -> Bool {
        FileManager.default.fileExists(atPath: corruptRecordURL.path)
    }

    struct SignedDocument: Decodable {
        var version: Int
        var payload: String
        var signature: String
    }

    enum VerifyError: Error, Equatable {
        case malformedDocument
        case badSignature
        case invalidResources
    }

    /// Checks the Ed25519 signature over the payload bytes, then that the payload
    /// is a validated Mac v2 resource library. Returns the payload bytes to store.
    /// The signature does not cover `version`.
    static func verify(document: Data, publicKeyBase64: String) throws -> (version: Int, payload: Data) {
        guard let signed = try? JSONDecoder().decode(SignedDocument.self, from: document),
              let payload = Data(base64Encoded: signed.payload),
              let signature = Data(base64Encoded: signed.signature) else {
            throw VerifyError.malformedDocument
        }
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              key.isValidSignature(signature, for: payload) else {
            throw VerifyError.badSignature
        }
        guard isResourceLibrary(payload) else { throw VerifyError.invalidResources }
        return (signed.version, payload)
    }

    /// Use the Rust acceptance gate so stored and signed payloads share the
    /// same validation as live engines. No library is published on failure.
    static func isResourceLibrary(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8),
              let candidate = AdblockEngine(lists: []) else { return false }
        return candidate.useResources(json: text)
    }

    /// Removes the record. A failed delete throws and leaves the file in place.
    static func removeStoredLibrary() throws -> Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: recordURL.path) else { return false }
        do {
            try files.removeItem(at: recordURL)
        } catch {
            throw ResourceLibraryError.removalFailed
        }
        if files.fileExists(atPath: recordURL.path) {
            throw ResourceLibraryError.removalFailed
        }
        return true
    }

    private static func quarantineRecord() {
        let files = FileManager.default
        guard files.fileExists(atPath: recordURL.path) else { return }
        if files.fileExists(atPath: corruptRecordURL.path) {
            try? files.removeItem(at: corruptRecordURL)
        }
        try? files.moveItem(at: recordURL, to: corruptRecordURL)
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSCocoaErrorDomain && underlying.code == NSFileReadNoSuchFileError
        }
        return false
    }
}

/// One on-disk library: payload plus the version metadata that gates later fetches.
nonisolated struct AdblockResourceRecord: Codable, Sendable {
    var version: Int
    var etag: String?
    var fetched: Date
    var bytes: Int
    var payload: Data

    static func read() -> AdblockResourceRecord? {
        guard case .ready(let record) = AdblockResources.loadRecord() else { return nil }
        return record
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

nonisolated struct AdblockResourcesMeta: Codable, Sendable {
    var version: Int
    var etag: String?
    var fetched: Date
    var bytes: Int
}

/// Serializes library writes with config acceptance. `accept` bumps the epoch so a response that started earlier cannot store a payload afterwards.
enum ResourceLibraryPublication {
    private static let lock = NSLock()
    private static var epoch = 0

    static func currentEpoch() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    static func bump<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        epoch += 1
        return try body()
    }

    /// Runs `body` only when `capturedEpoch` is still current. A thrown body leaves the epoch unchanged.
    static func publish<T>(capturedEpoch: Int, _ body: () throws -> T) throws -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == capturedEpoch else { return nil }
        return try body()
    }

    /// Epoch check and engine assignment hold this together with `bump`. The body must not call back in.
    static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Valid while `withLock` or `bump` holds the lock.
    static var lockedEpoch: Int { epoch }
}

/// Downloads, verifies and stores the signed library. One fetch per cadence.
actor AdblockResourcesFeed {
    static let shared = AdblockResourcesFeed()

    private let session: URLSession
    private let resourcesEnabled: @Sendable () -> Bool
    private let verifyKey: String
    private let writeBytes: @Sendable (Data, URL) throws -> Void
    private let now: @Sendable () -> Date
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "AdblockResourcesFeed")

    init(
        session: URLSession? = nil,
        resourcesEnabled: @escaping @Sendable () -> Bool = { RainConfiguration.resourcesEnabled },
        verifyKey: String = AdblockResources.publicKeyBase64,
        writeBytes: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        if let session {
            self.session = session
        } else {
            let configuration = RainNetwork.ephemeralConfiguration()
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 60
            configuration.httpAdditionalHeaders = ["User-Agent": "RainBrowser/1.0", "Accept": "application/json"]
            self.session = URLSession(configuration: configuration)
        }
        self.resourcesEnabled = resourcesEnabled
        self.verifyKey = verifyKey
        self.writeBytes = writeBytes
    }

    /// Returns true when the stored library changed (new payload, or removed by the kill switch).
    func refreshIfStale(hours: Int) async -> Bool {
        AdblockResources.prepareStorage()
        guard resourcesEnabled() else {
            do {
                let removed = try ResourceLibraryPublication.bump {
                    try AdblockResources.removeStoredLibrary()
                }
                if removed {
                    FilterLog.log("browser-resources", "removed: disabled by config")
                }
                return removed
            } catch {
                logger.error("removal failed")
                FilterLog.log("browser-resources", "removal failed")
                return false
            }
        }
        if hours > 0, let meta = loadMeta(), libraryPresent(),
           now().timeIntervalSince(meta.fetched) < TimeInterval(hours) * 3600 {
            return false
        }
        var request = URLRequest(url: AdblockResources.feedURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag = loadMeta()?.etag, !etag.isEmpty, libraryPresent() {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let epoch = ResourceLibraryPublication.currentEpoch()
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            if http.statusCode == 304 {
                _ = try ResourceLibraryPublication.publish(capturedEpoch: epoch) {
                    guard resourcesEnabled() else { return false }
                    guard libraryPresent() else { return false }
                    try touchMeta()
                    return true
                }
                return false
            }
            guard (200..<300).contains(http.statusCode) else {
                FilterLog.log("browser-resources", "HTTP \(http.statusCode)")
                return false
            }
            let verified = try AdblockResources.verify(document: data, publicKeyBase64: verifyKey)
            let changed = try ResourceLibraryPublication.publish(capturedEpoch: epoch) { () -> Bool in
                guard resourcesEnabled() else { return false }
                if let floor = versionFloor(), verified.version < floor {
                    FilterLog.log("browser-resources", "ignored older version=\(verified.version) stored=\(floor)")
                    return false
                }
                let previous = AdblockResourceRecord.read()?.payload
                try persist(
                    payload: verified.payload,
                    meta: AdblockResourcesMeta(
                        version: verified.version,
                        etag: http.value(forHTTPHeaderField: "ETag"),
                        fetched: now(),
                        bytes: verified.payload.count
                    )
                )
                let didChange = previous != verified.payload
                FilterLog.log("browser-resources", "version=\(verified.version) bytes=\(verified.payload.count) changed=\(didChange)")
                return didChange
            }
            return changed ?? false
        } catch let error as AdblockResources.VerifyError {
            logger.error("rejected feed: \(String(describing: error), privacy: .public)")
            FilterLog.log("browser-resources", "rejected \(error)")
            return false
        } catch {
            FilterLog.log("browser-resources", "fetch failed")
            return false
        }
    }

    /// Replaces the record in one write. The previous file stays until that write succeeds.
    private func persist(payload: Data, meta: AdblockResourcesMeta) throws {
        try writeRecord(
            AdblockResourceRecord(
                version: meta.version,
                etag: meta.etag,
                fetched: meta.fetched,
                bytes: meta.bytes,
                payload: payload
            )
        )
    }

    private func writeRecord(_ record: AdblockResourceRecord) throws {
        try writeBytes(try record.encoded(), AdblockResources.recordURL)
    }

    /// Readable record version, or the bundled version after an unreadable record was set aside.
    private func versionFloor() -> Int? {
        switch AdblockResources.loadRecord() {
        case .ready(let record):
            return record.version
        case .unreadable:
            return AdblockResources.bundledVersion
        case .absent:
            return AdblockResources.quarantineExists() ? AdblockResources.bundledVersion : nil
        }
    }

    private func libraryPresent() -> Bool {
        if case .ready(let record) = AdblockResources.loadRecord() {
            return AdblockResources.isResourceLibrary(record.payload)
        }
        return false
    }

    private func loadMeta() -> AdblockResourcesMeta? {
        guard let record = AdblockResourceRecord.read() else { return nil }
        return AdblockResourcesMeta(
            version: record.version,
            etag: record.etag,
            fetched: record.fetched,
            bytes: record.bytes
        )
    }

    private func touchMeta() throws {
        guard var record = AdblockResourceRecord.read() else { return }
        record.fetched = now()
        try writeRecord(record)
    }
}
