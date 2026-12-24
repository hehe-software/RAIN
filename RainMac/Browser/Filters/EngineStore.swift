// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

@MainActor
final class EngineStore {
    static let shared = EngineStore()

    private(set) var standardEngine: AdblockEngine?
    private(set) var aggressiveEngine: AdblockEngine?
    private var loadTask: Task<Void, Never>?
    /// Bumped when a replacement starts. Pending construction drops its result when this moves. A resource correction of the published engines does not.
    private var generation = 0
    private var resourceTask: Task<Void, Never>?
    /// Test seam. Runs after engine bytes are built and before they are published. Nil in production.
    var beforePublish: (@MainActor () async -> Void)?
    /// Test seam. Runs after the disabled config is stored and before published engines are corrected. Nil in production.
    var beforeCorrection: (@MainActor () async -> Void)?
    /// Test seam. Runs after a pending library apply and before publication. Nil in production.
    var beforeAssign: (@MainActor () async -> Void)?
    /// Test seam. When set, `engine(for:)` returns this engine for every ads level. Nil in production.
    /// Assigning this does not notify runtimes. Tests that need a reload call `publishForTesting`.
    var engineOverride: AdblockEngine?
    #if DEBUG
    /// Test seam. `engine(for:)` stays nil until `publishForTesting`. Compiled out of Release.
    var suppressEnginesForTesting = false
    /// Test seam. Hides published engines so a download can observe "protection not ready".
    /// Compiled out of Release.
    var withholdEnginesForTesting = false
    #endif
    private var readyListeners: [UUID: @MainActor () -> Void] = [:]

    private struct ResourceSnapshot {
        var epoch: Int
        var json: String?
    }

    var engine: AdblockEngine? { standardEngine }

    func engine(for adsLevel: SiteShieldSettings.AdsLevel) -> AdblockEngine? {
        #if DEBUG
        if suppressEnginesForTesting { return nil }
        if withholdEnginesForTesting { return nil }
        #endif
        if let engineOverride { return engineOverride }
        switch adsLevel {
        case .standard:
            return standardEngine
        case .aggressive:
            return aggressiveEngine ?? standardEngine
        }
    }

    /// Loads whichever engines are still missing. Concurrent callers share one task.
    func loadIfNeeded() async {
        await load(standard: true, aggressive: true, priority: .utility)
    }

    /// Critical path: the engine for the current ads level only.
    func loadCritical(_ level: SiteShieldSettings.AdsLevel) async {
        switch level {
        case .standard:
            await load(standard: true, aggressive: false, priority: .userInitiated)
        case .aggressive:
            await load(standard: false, aggressive: true, priority: .userInitiated)
        }
    }

    /// Waits, at most `timeout`, for the engine of `level`, starting its load if needed.
    /// A main-frame document built before the engine exists gets no scriptlets or cosmetic
    /// rules, so the first page after launch (a restored tab, a link from another app) used
    /// to play the video site's first-load ads until the recovery reload.
    func waitForEngine(_ level: SiteShieldSettings.AdsLevel, timeout: Duration) async {
        #if DEBUG
        if suppressEnginesForTesting || withholdEnginesForTesting { return }
        #endif
        guard engine(for: level) == nil else { return }
        Task { await self.loadCritical(level) }
        let deadline = ContinuousClock.now + timeout
        while engine(for: level) == nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// The engine that `loadCritical` did not read. `engine(for:)` still falls back.
    func loadRemaining(besides level: SiteShieldSettings.AdsLevel) async {
        switch level {
        case .standard:
            await load(standard: false, aggressive: true, priority: .utility)
        case .aggressive:
            await load(standard: true, aggressive: false, priority: .utility)
        }
    }

    /// Applies the current library to the engines that are published now.
    /// A replacement that is still being built does not cancel this, and does not get published by it.
    func applyCurrentResources() async {
        let earlier = resourceTask
        let task = Task { @MainActor in
            await earlier?.value
            await self.correctPublishedEngines()
        }
        resourceTask = task
        await task.value
        if resourceTask == task {
            resourceTask = nil
        }
    }

    /// Publishes engines built off the main actor. The epoch check and the assignment share the config lock.
    func replace(standard: AdblockEngine, aggressive: AdblockEngine) async {
        generation += 1
        let ticket = generation
        let engines = aggressive === standard ? [standard] : [standard, aggressive]
        while ticket == generation {
            guard let snapshot = await resourceSnapshot(applyingTo: engines, ticket: ticket) else { return }
            if let beforeAssign {
                await beforeAssign()
            }
            guard ticket == generation else { return }
            if commit(snapshot, ticket: ticket, assign: {
                self.standardEngine = standard
                self.aggressiveEngine = aggressive
            }) {
                notifyReady()
                return
            }
        }
    }

    /// Drops published engines so a test can observe the next construction. Production does not call this.
    func resetForTesting() {
        generation += 1
        standardEngine = nil
        aggressiveEngine = nil
        engineOverride = nil
        #if DEBUG
        suppressEnginesForTesting = false
        withholdEnginesForTesting = false
        #endif
        beforePublish = nil
        beforeCorrection = nil
        beforeAssign = nil
    }

    func addReadyListener(_ body: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        readyListeners[id] = body
        return id
    }

    func removeReadyListener(_ id: UUID) {
        readyListeners.removeValue(forKey: id)
    }

    /// Test seam. Publishes `engine` and tells runtimes that were waiting. Production does not call this.
    func publishForTesting(_ engine: AdblockEngine) {
        engineOverride = engine
        #if DEBUG
        suppressEnginesForTesting = false
        #endif
        notifyReady()
    }

    private func notifyReady() {
        for listener in readyListeners.values {
            listener()
        }
    }

    private func load(standard: Bool, aggressive: Bool, priority: TaskPriority) async {
        if let loadTask {
            await loadTask.value
        }
        let needStandard = standard && standardEngine == nil
        let needAggressive = aggressive && aggressiveEngine == nil
        guard needStandard || needAggressive else { return }
        let task = Task { @MainActor in
            await self.performLoad(standard: needStandard, aggressive: needAggressive, priority: priority)
        }
        loadTask = task
        await task.value
        if loadTask == task {
            loadTask = nil
        }
    }

    private func performLoad(standard: Bool, aggressive: Bool, priority: TaskPriority) async {
        let ticket = generation
        let loaded = await Task.detached(priority: priority) {
            Self.readEngines(standard: standard, aggressive: aggressive)
        }.value
        guard ticket == generation else { return }
        if let beforePublish {
            await beforePublish()
        }
        guard ticket == generation else { return }
        var pending: [AdblockEngine] = []
        if standard, let engine = loaded.standard { pending.append(engine) }
        if aggressive, let engine = loaded.aggressive, engine !== loaded.standard { pending.append(engine) }
        while ticket == generation {
            guard let snapshot = await resourceSnapshot(applyingTo: pending, ticket: ticket) else { return }
            if let beforeAssign {
                await beforeAssign()
            }
            guard ticket == generation else { return }
            if commit(snapshot, ticket: ticket, assign: {
                if standard, let engine = loaded.standard {
                    self.standardEngine = engine
                }
                if aggressive, let engine = loaded.aggressive {
                    self.aggressiveEngine = engine
                }
            }) {
                notifyReady()
                return
            }
        }
    }

    /// Re-reads the library onto the engines that are still the published objects.
    private func correctPublishedEngines() async {
        if let beforeCorrection {
            await beforeCorrection()
        }
        while true {
            let published = publishedEngines()
            guard !published.isEmpty else { return }
            guard let snapshot = await resourceSnapshot(applyingTo: published, ticket: nil) else { return }
            let ids = published.map(ObjectIdentifier.init)
            let current = ResourceLibraryPublication.withLock { () -> Bool in
                guard ResourceLibraryPublication.lockedEpoch == snapshot.epoch else { return false }
                guard AdblockResources.currentJSON() == snapshot.json else { return false }
                return self.publishedEngines().map(ObjectIdentifier.init) == ids
            }
            if current { return }
        }
    }

    /// Applies the library observed at the start of the attempt. Nil when `ticket` is no longer the pending construction.
    private func resourceSnapshot(applyingTo engines: [AdblockEngine], ticket: Int?) async -> ResourceSnapshot? {
        while true {
            if let ticket, ticket != generation { return nil }
            let epoch = ResourceLibraryPublication.currentEpoch()
            let resources = AdblockResources.currentJSON()
            if let resources, !engines.isEmpty {
                await Task.detached(priority: .utility) {
                    for engine in engines {
                        _ = engine.useResources(json: resources)
                    }
                }.value
            }
            if let ticket, ticket != generation { return nil }
            guard ResourceLibraryPublication.currentEpoch() == epoch else { continue }
            guard AdblockResources.currentJSON() == resources else { continue }
            return ResourceSnapshot(epoch: epoch, json: resources)
        }
    }

    /// Epoch check and assignment. False when config acceptance moved the library before the assignment.
    private func commit(_ snapshot: ResourceSnapshot, ticket: Int, assign: () -> Void) -> Bool {
        ResourceLibraryPublication.withLock {
            guard ticket == self.generation else { return false }
            guard ResourceLibraryPublication.lockedEpoch == snapshot.epoch else { return false }
            guard AdblockResources.currentJSON() == snapshot.json else { return false }
            assign()
            return true
        }
    }

    private func publishedEngines() -> [AdblockEngine] {
        switch (standardEngine, aggressiveEngine) {
        case let (standard?, aggressive?) where aggressive !== standard:
            return [standard, aggressive]
        case let (standard?, _):
            return [standard]
        case let (nil, aggressive?):
            return [aggressive]
        case (nil, nil):
            return []
        }
    }

    private nonisolated static func readEngines(
        standard needStandard: Bool,
        aggressive needAggressive: Bool
    ) -> (standard: AdblockEngine?, aggressive: AdblockEngine?) {
        let resources = AdblockResources.currentJSON()
        func load(url: URL) -> AdblockEngine? {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            let engine = AdblockEngine(serialized: data)
            if let engine, let resources {
                _ = engine.useResources(json: resources)
            }
            return engine
        }
        func loadStandard() -> AdblockEngine? {
            if let fromDisk = load(url: BrowserFilterStorage.engineURL) {
                return fromDisk
            }
            if let bundled = BrowserFilterStorage.bundledEngineURL() {
                return load(url: bundled)
            }
            return nil
        }
        let standard = needStandard ? loadStandard() : nil
        let aggressive: AdblockEngine?
        if needAggressive {
            aggressive = load(url: BrowserFilterStorage.engineAggressiveURL) ?? standard ?? loadStandard()
        } else {
            aggressive = nil
        }
        return (standard, aggressive)
    }
}
