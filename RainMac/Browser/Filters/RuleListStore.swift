// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation
import WebKit

nonisolated enum ContentRuleListIO {
    enum Failure: LocalizedError {
        case noStore
        case compile(String)
        var errorDescription: String? {
            switch self {
            case .noStore: return "WKContentRuleListStore unavailable"
            case .compile(let id): return "compile failed for \(id)"
            }
        }
    }

    @MainActor
    static func compile(identifier: String, json: String) async throws {
        let store = try requireStore()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                if list != nil {
                    cont.resume()
                } else {
                    cont.resume(throwing: error ?? Failure.compile(identifier))
                }
            }
        }
    }

    /// Tests compile into this store. Production uses the default store.
    @MainActor
    static var storeOverride: WKContentRuleListStore?

    /// Identifiers whose lookup reports a miss. Empty in production. Tests use it to drop one list.
    @MainActor
    static var suppressLookUp: Set<String> = []

    @MainActor
    static func lookUp(identifier: String) async -> WKContentRuleList? {
        if suppressLookUp.contains(identifier) { return nil }
        guard let store = currentStore() else { return nil }
        return await withCheckedContinuation { cont in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                cont.resume(returning: list)
            }
        }
    }

    @MainActor
    static func remove(identifier: String) async {
        guard let store = currentStore() else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.removeContentRuleList(forIdentifier: identifier) { _ in
                cont.resume()
            }
        }
    }

    @MainActor
    static func availableIdentifiers() async -> [String] {
        guard let store = currentStore() else { return [] }
        return await withCheckedContinuation { cont in
            store.getAvailableContentRuleListIdentifiers { ids in
                cont.resume(returning: ids ?? [])
            }
        }
    }

    @MainActor
    static let testRuleStore: WKContentRuleListStore? = {
        guard let root = TestHostIsolation.filterStorageDirectory else { return nil }
        let directory = root.appendingPathComponent("compiled-rules", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return WKContentRuleListStore(url: directory)
    }()

    @MainActor
    private static func currentStore() -> WKContentRuleListStore? {
        if let storeOverride { return storeOverride }
        if TestHostIsolation.filterStorageDirectory != nil { return testRuleStore }
        return WKContentRuleListStore.default()
    }

    @MainActor
    private static func requireStore() throws -> WKContentRuleListStore {
        guard let store = currentStore() else { throw Failure.noStore }
        return store
    }
}

@MainActor
@Observable
final class RuleListStore {
    static let shared = RuleListStore()

    private(set) var standardLists: [WKContentRuleList] = []
    private(set) var aggressiveLists: [WKContentRuleList] = []
    var lists: [WKContentRuleList] { standardLists + aggressiveLists }
    var generation: Int = 0

    func reload(identifiers: [String]) async -> Bool {
        await reload(standard: identifiers, aggressive: [])
    }

    /// False when any identifier is missing. The previous lists stay in place.
    func reload(standard: [String], aggressive: [String]) async -> Bool {
        async let standardLoaded = loadConcurrent(standard)
        async let aggressiveLoaded = loadConcurrent(aggressive)
        let loadedStandard = await standardLoaded
        let loadedAggressive = await aggressiveLoaded
        guard let loadedStandard, let loadedAggressive else { return false }
        // One pair, with no await between them, so observers never see a half update.
        standardLists = loadedStandard
        aggressiveLists = loadedAggressive
        generation += 1
        return true
    }

    /// Tests start from an empty store. Production does not call this.
    func resetForTesting() {
        standardLists = []
        aggressiveLists = []
    }

    /// Publishes lists a test compiled. Production loads lists through `reload`.
    func installForTesting(standard: [WKContentRuleList], aggressive: [WKContentRuleList] = []) {
        standardLists = standard
        aggressiveLists = aggressive
        generation += 1
    }

    func attach(to controller: WKUserContentController, includeAggressive: Bool = false) {
        controller.removeAllContentRuleLists()
        for list in standardLists {
            controller.add(list)
        }
        if includeAggressive {
            for list in aggressiveLists {
                controller.add(list)
            }
        }
    }

    func apply(to controller: WKUserContentController, shields: SiteShieldSettings) {
        if shields.shieldsEnabled {
            attach(to: controller, includeAggressive: shields.adsLevel == .aggressive)
        } else {
            controller.removeAllContentRuleLists()
        }
    }

    /// Lookups run together. Nil when any identifier is missing, so a subset cannot replace a full generation.
    private func loadConcurrent(_ identifiers: [String]) async -> [WKContentRuleList]? {
        guard !identifiers.isEmpty else { return [] }
        let slots = identifiers.map { _ in ContentRuleSlot() }
        await withTaskGroup(of: Void.self) { group in
            for (offset, identifier) in identifiers.enumerated() {
                let slot = slots[offset]
                group.addTask { @MainActor in
                    slot.list = await ContentRuleListIO.lookUp(identifier: identifier)
                }
            }
        }
        let lists = slots.map(\.list)
        guard lists.allSatisfy({ $0 != nil }) else { return nil }
        return lists.compactMap { $0 }
    }
}

/// Main-actor writes only. Exists so concurrent lookups can share slots without sending `WKContentRuleList`.
private final class ContentRuleSlot: @unchecked Sendable {
    var list: WKContentRuleList?
}

/// A live page whose content rules can be swapped without stopping its load.
@MainActor
protocol LiveContentRulesApplying: AnyObject {
    func replaceContentRules(_ lists: [WKContentRuleList])
}

/// Tabs currently showing a page. M2b does not need this to inject scripts.
@MainActor
final class LiveContentRules {
    static let shared = LiveContentRules()

    private(set) var replacementCount = 0
    private(set) var lastListCount = 0
    /// Last complete generation. Nil until the first push, including while launch still uses the bundled baseline.
    private(set) var publishedLists: [WKContentRuleList]?

    private struct Target {
        weak var value: (any LiveContentRulesApplying)?
    }

    private var targets: [ObjectIdentifier: Target] = [:]

    func add(_ target: any LiveContentRulesApplying) {
        targets[ObjectIdentifier(target as AnyObject)] = Target(value: target)
    }

    func remove(_ target: any LiveContentRulesApplying) {
        targets.removeValue(forKey: ObjectIdentifier(target as AnyObject))
    }

    func replace(_ lists: [WKContentRuleList]) {
        targets = targets.filter { $0.value.value != nil }
        publishedLists = lists
        replacementCount += 1
        lastListCount = lists.count
        for entry in targets.values {
            entry.value?.replaceContentRules(lists)
        }
    }

    /// Tests begin with no published refresh. Production does not call this.
    func clearPublishedGeneration() {
        publishedLists = nil
    }
}
