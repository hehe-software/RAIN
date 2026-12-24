// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation
import OSLog
import WebKit

enum ProtectionError: LocalizedError {
    case missing(String)
    case invalid(String)
    case noStore
    case compile(String, String)

    var errorDescription: String? {
        switch self {
        case .missing(let name):
            "\(name) is not in the app bundle at Browser/Resources/first-run. Remote pages stay blocked until both EasyList and EasyPrivacy are present."
        case .invalid(let name):
            "\(name) is empty or has no block rule. Remote pages stay blocked until both EasyList and EasyPrivacy are valid baselines."
        case .noStore:
            "Content blocker storage is unavailable."
        case .compile(let name, let detail):
            "Could not compile \(name): \(detail)"
        }
    }
}

/// Compiles bundled EasyList and EasyPrivacy. No catalog and no remote updates.
@MainActor
final class ProtectionGate {
    static let shared = ProtectionGate()

    private nonisolated static let lists = ["easylist", "easyprivacy"]
    private nonisolated static let subdirectories = [
        "Browser/Resources/first-run",
        "Resources/first-run",
        "first-run",
    ]
    private nonisolated static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "protection")

    /// Compiles performed by this instance. Tests use it to prove cache reuse.
    private(set) var compilationCount = 0

    private let resourceDirectory: URL?
    private let isolatedStore: WKContentRuleListStore?
    private final class Install {
        let task: Task<[WKContentRuleList], Error>
        init(_ task: Task<[WKContentRuleList], Error>) { self.task = task }
    }

    private var inflight: Install?

    private init() {
        resourceDirectory = nil
        isolatedStore = nil
    }

    /// Test seam. Production uses `shared`, which reads the app bundle and the default store.
    init(resourceDirectory: URL, ruleStore: WKContentRuleListStore) {
        self.resourceDirectory = resourceDirectory
        isolatedStore = ruleStore
    }

    func load() async throws -> [WKContentRuleList] {
        if let inflight { return try await inflight.task.value }
        let install = Install(Task { try await self.install() })
        inflight = install
        do {
            return try await install.task.value
        } catch {
            if inflight === install { inflight = nil }
            throw error
        }
    }

    /// Joins an install already running. Starts one only when nothing is in flight.
    func retry() async throws -> [WKContentRuleList] {
        try await load()
    }

    nonisolated static func cacheIdentifier(name: String, contents: Data) -> String {
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        return "rain.mac.baseline.\(name).\(digest)"
    }

    /// Block actions in the shipped EasyList or EasyPrivacy file. Nil for any other list name.
    nonisolated static func bundledBlockActionCount(name: String) -> Int? {
        guard lists.contains(name), let url = locate(name), let data = try? Data(contentsOf: url) else { return nil }
        let rules = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        guard let rules, !rules.isEmpty else { return nil }
        return rules.reduce(0) { count, rule in
            let type = (rule["action"] as? [String: Any])?["type"] as? String
            return count + (type == "block" ? 1 : 0)
        }
    }

    /// Cache id of a shipped EasyList or EasyPrivacy file. Nil for any other list name.
    nonisolated static func installedBaselineIdentifier(name: String) -> String? {
        guard lists.contains(name), let url = locate(name) else { return nil }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return cacheIdentifier(name: name, contents: data)
    }

    private func install() async throws -> [WKContentRuleList] {
        let started = DispatchTime.now().uptimeNanoseconds
        let directory = resourceDirectory
        let prepared = try await Task.detached(priority: .userInitiated) {
            try Self.prepare(directory: directory)
        }.value
        let store = try ruleStore()
        var compiled: [WKContentRuleList] = []
        var compiledAny = false
        for item in prepared {
            if let existing = await lookup(store, item.identifier) {
                compiled.append(existing)
                continue
            }
            compiled.append(try await compile(store, item.identifier, item.json))
            compilationCount += 1
            compiledAny = true
        }
        guard compiled.count == Self.lists.count else {
            throw ProtectionError.invalid("baseline")
        }
        let elapsed = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let kind = compiledAny ? "first-run" : "cached"
        Self.log.log("protection \(kind, privacy: .public) startup \(elapsed, privacy: .public) ms")
        return compiled
    }

    private func ruleStore() throws -> WKContentRuleListStore {
        if let isolatedStore { return isolatedStore }
        let store = TestHostIsolation.filterStorageDirectory != nil
            ? ContentRuleListIO.testRuleStore : WKContentRuleListStore.default()
        guard let store else { throw ProtectionError.noStore }
        return store
    }

    private struct Prepared: Sendable {
        var name: String
        var identifier: String
        var json: String
    }

    private nonisolated static func prepare(directory: URL?) throws -> [Prepared] {
        try lists.map { name in
            let data = try read(name, directory: directory)
            let json = try validate(name, data: data)
            return Prepared(name: name, identifier: cacheIdentifier(name: name, contents: data), json: json)
        }
    }

    private nonisolated static func read(_ name: String, directory: URL?) throws -> Data {
        let url: URL
        if let directory {
            url = directory.appendingPathComponent("\(name).json")
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ProtectionError.missing("\(name).json")
            }
        } else if let located = locate(name) {
            url = located
        } else {
            throw ProtectionError.missing("\(name).json")
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw ProtectionError.invalid("\(name).json") }
        return data
    }

    /// Checks the baseline without rewriting it, so rule and exception order stay as shipped.
    private nonisolated static func validate(_ name: String, data: Data) throws -> String {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ProtectionError.invalid("\(name).json")
        }
        guard let rules = parsed as? [[String: Any]], !rules.isEmpty else {
            throw ProtectionError.invalid("\(name).json")
        }
        var blocked = false
        for rule in rules {
            guard let trigger = rule["trigger"] as? [String: Any],
                  let filter = trigger["url-filter"] as? String,
                  !filter.isEmpty,
                  let action = rule["action"] as? [String: Any],
                  let type = action["type"] as? String
            else { throw ProtectionError.invalid("\(name).json") }
            if type == "block" { blocked = true }
            if type == "css-display-none", !(action["selector"] is String) {
                throw ProtectionError.invalid("\(name).json")
            }
        }
        guard blocked, let json = String(data: data, encoding: .utf8) else {
            throw ProtectionError.invalid("\(name).json")
        }
        return json
    }

    private nonisolated static func locate(_ name: String) -> URL? {
        for subdirectory in subdirectories {
            if let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: subdirectory) {
                return url
            }
        }
        return Bundle.main.url(forResource: name, withExtension: "json")
    }

    private func lookup(_ store: WKContentRuleListStore, _ identifier: String) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                continuation.resume(returning: list)
            }
        }
    }

    private func compile(_ store: WKContentRuleListStore, _ identifier: String, _ json: String) async throws -> WKContentRuleList {
        try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(throwing: ProtectionError.compile(identifier, error?.localizedDescription ?? "unknown"))
                }
            }
        }
    }
}
