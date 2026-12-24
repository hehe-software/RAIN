// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

/// Attaches bundled content rules on the critical path, then publishes the compiled lists
/// after the selected page finishes or an 8-second deadline. Engine bytes load off that path
/// and never delay the first page load. The 24 h list download runs from an hourly background
/// check while Rain is open; the launch step downloads only missing or week-old lists
/// (`mac-filter-refresh`).
@MainActor
final class BrowserFilterCoordinator {
    static let shared = BrowserFilterCoordinator()

    private var startTask: Task<Void, Never>?
    private var deferredTask: Task<Void, Never>?
    private var deferredWatch: Task<Void, Never>?
    private var didRunDeferred = false
    private var didStart = false
    /// One refresh at a time: the downloader is an actor, but its awaits let two passes fetch the same list.
    private var refreshing: Task<Void, Never>?
    /// When the launch step finished. The background check leaves the first minutes after it alone.
    private(set) var launchedAt: Date?
    private var backgroundActivity: AnyObject?
    /// How many times the single-flight body has begun. A second `start()` does not increment this.
    private(set) var startEntryCount = 0

    var downloader: FilterListDownloader = .shared
    var resourcesFeed: AdblockResourcesFeed = .shared
    var catalogOverride: FilterListCatalog?
    var configRefresh: () async -> Void = { await RainConfiguration.refresh() }
    /// When set, `start()` runs this instead of the critical path and does not arm deferred work.
    var startCriticalOverride: (@MainActor () async -> Void)?
    /// When set, `refresh` uses this Bool instead of downloading and compiling.
    var refreshCompileOverride: (@MainActor () async -> Bool)?
    var now: () -> Date = { Date() }
    var refreshConditions: () -> FilterRefreshPolicy.Conditions = { .current() }
    /// Arms the hourly background check and returns what keeps it alive. Tests capture the check instead.
    var armBackgroundChecks: (@escaping FilterRefreshSchedule.Check) -> AnyObject? = { FilterRefreshSchedule.system($0) }

    func start() async {
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { @MainActor in
            await self.runStart()
        }
        startTask = task
        await task.value
    }

    /// Selected page finished, or the launch deadline elapsed. Whichever call lands first wins.
    /// Ignored until `start()` has entered its real critical path.
    func noteSelectedPageDidFinish() {
        guard didStart else { return }
        beginDeferred()
    }

    /// Downloads lists 24 h old, compiles and publishes, whatever the power state.
    func refreshIfStale() async {
        await runRefresh(.stale)
    }

    func updateNow() async {
        await runRefresh(.manual)
    }

    /// The launch's deferred step: publishes the compiled lists, downloading only missing or
    /// week-old ones, then arms the background check.
    func launchRefresh() async {
        await runRefresh(.launch)
        launchedAt = launchedAt ?? now()
        if backgroundActivity == nil {
            backgroundActivity = armBackgroundChecks { [weak self] systemDefers in
                await self?.backgroundCheck(systemDefers: systemDefers) ?? .notDue
            }
        }
    }

    /// One background check: refreshes when the lists are 24 h old and the Mac can afford it.
    func backgroundCheck(systemDefers: Bool) async -> FilterRefreshPolicy.Decision {
        guard let launchedAt else { return .notDue }
        let entries = enabledEntries(await activeCatalog())
        guard !entries.isEmpty else { return .notDue }
        let freshness = await downloader.freshness(entries: entries)
        var decision = FilterRefreshPolicy.background(
            freshness,
            launchedAt: launchedAt,
            now: now(),
            conditions: refreshConditions(),
            systemDefers: systemDefers
        )
        let mode: RefreshMode?
        switch decision {
        case .refresh: mode = .stale
        case .refreshWithoutText: mode = .withoutText
        case .notDue, .wait: mode = nil
        }
        if let mode {
            if refreshing != nil {
                decision = .wait(.busy)
            } else {
                await runRefresh(mode)
            }
        }
        return logged(decision)
    }

    private func logged(_ decision: FilterRefreshPolicy.Decision) -> FilterRefreshPolicy.Decision {
        switch decision {
        case .refresh: FilterLog.log("browser-filters", "background check: refreshed")
        case .refreshWithoutText: FilterLog.log("browser-filters", "background check: tried the lists with no text")
        case .notDue: break
        case .wait(let reason): FilterLog.log("browser-filters", "background check: waits (\(reason.rawValue))")
        }
        return decision
    }

    private func runStart() async {
        startEntryCount += 1
        AdblockResources.prepareStorage()
        if let startCriticalOverride {
            await startCriticalOverride()
            return
        }
        didStart = true
        armDeferredDeadline()
        let interval = LaunchSignpost.begin("filters.critical")
        await runCriticalPath()
        LaunchSignpost.end(interval)
    }

    private func runCriticalPath() async {
        do {
            _ = try await ProtectionGate.shared.load()
        } catch {
            FilterLog.log("browser-filters", "critical rules \(error.localizedDescription)")
        }
        Task(priority: .utility) {
            await EngineStore.shared.loadCritical(ShieldsDefaults.adsLevel)
        }
    }

    private func armDeferredDeadline() {
        guard deferredWatch == nil else { return }
        deferredWatch = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.noteSelectedPageDidFinish()
        }
    }

    private func beginDeferred() {
        guard didStart, !didRunDeferred else { return }
        didRunDeferred = true
        deferredWatch?.cancel()
        deferredWatch = nil
        deferredTask = Task(priority: .utility) { [weak self] in
            await self?.runDeferred()
        }
    }

    private func runDeferred() async {
        if let startTask {
            await startTask.value
        }
        let interval = LaunchSignpost.begin("filters.deferred")
        await EngineStore.shared.loadRemaining(besides: ShieldsDefaults.adsLevel)
        hydrateCompilerState()
        LaunchSignpost.end(interval)
        await launchRefresh()
    }

    private enum RefreshMode {
        /// The launch step: downloads only missing or week-old lists.
        case launch
        /// Downloads lists 24 h old.
        case stale
        /// Downloads only lists with no text yet.
        case withoutText
        /// Downloads every list.
        case manual
    }

    /// Refreshes run one after another: each waits for the one before it.
    private func runRefresh(_ mode: RefreshMode) async {
        let previous = refreshing
        let task = Task { @MainActor in
            await previous?.value
            await self.refresh(mode)
        }
        refreshing = task
        await task.value
        if refreshing == task {
            refreshing = nil
        }
    }

    private func refresh(_ mode: RefreshMode) async {
        let interval = LaunchSignpost.begin("filters.refresh")
        defer { LaunchSignpost.end(interval) }
        await configRefresh()
        if let refreshCompileOverride {
            if await refreshCompileOverride() {
                await reloadAndPush(CompiledRuleIndex.load())
            }
            return
        }
        let catalog = await activeCatalog()
        let entries = enabledEntries(catalog)
        if entries.isEmpty, mode != .manual { return }
        let hours = Int(FilterRefreshPolicy.listMaxAge / 3600)
        var resourceHours = hours
        let changed: [String]
        switch mode {
        case .manual:
            changed = await downloader.updateNow(entries: entries)
            resourceHours = 0
        case .stale:
            changed = await downloader.updateIfStale(entries: entries, hours: hours)
        case .withoutText:
            changed = await downloader.updateWithoutText(entries: entries)
            resourceHours = Int(FilterRefreshPolicy.launchCeiling / 3600)
        case .launch:
            let freshness = await downloader.freshness(entries: entries)
            if FilterRefreshPolicy.launchDownloads(freshness, now: now()) {
                changed = await downloader.updateIfStale(entries: entries, hours: hours)
            } else {
                // Lists under a week old wait for the background check. A list with no text yet has no
                // rules at all, so it is tried now (one request; a compile follows only if text arrives),
                // and only a missing library downloads.
                changed = await downloader.updateWithoutText(entries: entries)
                resourceHours = Int(FilterRefreshPolicy.launchCeiling / 3600)
                let age = Int(freshness.age(at: now()) / 3600)
                FilterLog.log("browser-filters", "launch: lists \(age) h old, download left to the background check")
            }
        }
        if !changed.isEmpty {
            FilterLog.log("browser-filters", "changed \(changed.joined(separator: ","))")
        }
        let compiled = await FilterCompiler.shared.compile(entries: entries)
        if let index = await FilterCompiler.shared.protectedIndex(entries: entries),
           compiled || index.identifiers.isEmpty == false {
            await reloadAndPush(index, catalog: catalog)
        }
        await EngineStore.shared.loadIfNeeded()
        let resourcesChanged = await resourcesFeed.refreshIfStale(hours: resourceHours)
        if resourcesChanged {
            await EngineStore.shared.applyCurrentResources()
        }
        hydrateCompilerState()
    }

    private func enabledEntries(_ catalog: FilterListCatalog) -> [FilterListEntry] {
        catalog.enabledEntries(
            locale: .current,
            level: .aggressive,
            overrides: catalogOverride == nil ? FilterListPreferences.overrides : [:]
        )
    }

    private func activeCatalog() async -> FilterListCatalog {
        if let catalogOverride { return catalogOverride }
        return (await FilterListCatalogLoader.load()).includingCustomLists()
    }

    private func hydrateCompilerState() {
        guard let index = CompiledRuleIndex.load() else { return }
        if let stats = index.listStats, !stats.isEmpty {
            FilterCompiler.State.shared.listStats = stats
        }
        if FilterCompiler.State.shared.lastCompiled == nil {
            FilterCompiler.State.shared.lastCompiled = index.compiledAt ?? FilterCompiler.indexModificationDate()
        }
    }

    private func reloadAndPush(_ index: CompiledRuleIndex?, catalog: FilterListCatalog? = nil) async {
        let interval = LaunchSignpost.begin("filters.ruleLists")
        defer { LaunchSignpost.end(interval) }
        let resolved: Bool
        if let index, !index.identifiers.isEmpty {
            let resolvedCatalog: FilterListCatalog
            if let catalog {
                resolvedCatalog = catalog
            } else {
                resolvedCatalog = await activeCatalog()
            }
            resolved = await RuleListStore.shared.reload(
                standard: index.identifiers(matching: .standard, catalog: resolvedCatalog),
                aggressive: index.identifiers(matching: .aggressive, catalog: resolvedCatalog)
            )
        } else {
            resolved = false
        }
        if resolved {
            pushLiveRules()
            return
        }
        // A missed lookup keeps the generation already published. With none yet, publish the bundled pair only when both resolve.
        guard LiveContentRules.shared.publishedLists == nil, RuleListStore.shared.lists.isEmpty else { return }
        if await publishBundledBaseline() {
            pushLiveRules()
        }
    }

    private func publishBundledBaseline() async -> Bool {
        let identifiers = ["easylist", "easyprivacy"].compactMap { ProtectionGate.installedBaselineIdentifier(name: $0) }
        guard identifiers.count == 2 else { return false }
        return await RuleListStore.shared.reload(standard: identifiers, aggressive: [])
    }

    /// Publishes the whole generation. Each runtime selects standard or aggressive from its own site settings.
    private func pushLiveRules() {
        let lists = RuleListStore.shared.lists
        if lists.isEmpty, ShieldsDefaults.shieldsEnabled {
            return
        }
        LiveContentRules.shared.replace(lists)
    }
}
