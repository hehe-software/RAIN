// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// Tab Activity's state while the section is shown (mac-tab-activity). It watches the
/// workspace's feed and the sessions' own observable state, rebuilds its rows from Rain's
/// state only, and is released when the section closes (D7).
@MainActor
@Observable
final class TabActivityModel {
    enum Filter: String, CaseIterable, Identifiable {
        case awake = "Awake", asleep = "Asleep", all = "All"
        var id: String { rawValue }
    }

    private(set) var rows: [TabActivityRow] = []
    private(set) var now: Date
    private(set) var timing: TabSleepSettings.Timing
    var selection: Set<UUID> = []
    var filter: Filter = .awake { didSet { if filter != oldValue { keptInView = []; trimSelection() } } }
    var query = "" { didSet { if query != oldValue { keptInView = []; trimSelection() } } }

    @ObservationIgnored private weak var workspace: BrowserWorkspace?
    @ObservationIgnored private var observation: LibrarySourceObservation?
    @ObservationIgnored private var latest: [TabActivityRow] = []
    @ObservationIgnored private let clock: () -> Date
    /// Rows slept from this screen stay listed under Awake until the filter or search changes,
    /// so they don't vanish under the pointer.
    private var keptInView: Set<UUID> = []
    @ObservationIgnored var onGoTo: ((UUID) -> Void)?

    /// `clock` defaults to the workspace sleeper's, so "in about 30 min" matches its decisions.
    init(workspace: BrowserWorkspace, clock: (() -> Date)? = nil) {
        self.workspace = workspace
        let resolved = clock ?? { [weak workspace] in workspace?.tabSleeper?.currentTime() ?? Date() }
        self.clock = resolved
        now = resolved()
        timing = workspace.tabSleeper?.settings.timing ?? TabSleepSettings.shared.timing
    }

    /// Starts watching. Each change re-reads Rain's state, coalesced (D7).
    func start() {
        guard observation == nil else { return }
        observation = LibrarySourceObservation(delay: .milliseconds(150), read: { [weak self] in
            self?.capture()
        }, changed: { [weak self] in
            self?.apply()
        })
        apply()
    }

    func stop() {
        observation?.cancel()
        observation = nil
    }

    /// Reads everything a row depends on, so Observation tracks it, and keeps the result.
    private func capture() {
        guard let workspace else { latest = []; return }
        _ = workspace.activityFeed.revision
        _ = workspace.tabSleeper?.settings.timing
        latest = workspace.activityRows()
    }

    private func apply() {
        if rows != latest { rows = latest }
        now = clock()
        timing = workspace?.tabSleeper?.settings.timing ?? timing
        let ids = Set(rows.map(\.id))
        if !selection.isSubset(of: ids) { selection.formIntersection(ids) }
        keptInView.formIntersection(ids)
    }

    /// Rebuilds now, for a caller that just changed something and wants the rows at once.
    func refresh() {
        capture()
        apply()
    }

    // MARK: - What the list shows

    /// A selection never hides behind the filter or the search.
    private func trimSelection() {
        let visible = Set(shown.map(\.id))
        if !selection.isSubset(of: visible) { selection.formIntersection(visible) }
    }

    /// The filtered, searched rows: awake first, the oldest unviewed first (a tab never viewed
    /// counts from when it was first seen awake), then by title.
    var shown: [TabActivityRow] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        return rows.filter { row in
            let passes: Bool
            switch filter {
            case .awake: passes = row.isAwake || keptInView.contains(row.id)
            case .asleep: passes = !row.isAwake
            case .all: passes = true
            }
            guard passes else { return false }
            guard !needle.isEmpty else { return true }
            return row.title.lowercased().contains(needle) || (row.site?.lowercased().contains(needle) ?? false)
                || row.sessionName.lowercased().contains(needle)
        }.sorted { a, b in
            if a.state != b.state { return a.state < b.state }
            switch (a.lastViewed ?? a.idleSince, b.lastViewed ?? b.idleSince) {
            case let (x?, y?) where x != y: return x < y
            case (nil, _?): return false
            case (_?, nil): return true
            default: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        }
    }

    var awakeCount: Int { rows.filter(\.isAwake).count }
    var showingCount: Int { rows.filter { $0.state == .showing }.count }
    var asleepCount: Int { rows.count - awakeCount }

    // MARK: - Sleep

    /// What ⌥S would do now (D6): one selected tab sleeps under the manual rules alone; with
    /// several, tabs holding typed text and agent tabs are kept awake.
    struct SleepPlan: Equatable {
        var sleep: [UUID]
        var kept: [TabActivityRow]
    }

    var sleepPlan: SleepPlan {
        // "Several" means several rows selected, not several that can sleep: after a first
        // bulk sleep, a second one must still keep the typed text.
        let selected = shown.filter { selection.contains($0.id) }
        let chosen = selected.filter(\.canSleep)
        guard selected.count > 1 else { return SleepPlan(sleep: chosen.map(\.id), kept: []) }
        let kept = chosen.filter { $0.reasons.contains(.typedText) || $0.reasons.contains(.agent) }
        let keptIDs = Set(kept.map(\.id))
        return SleepPlan(sleep: chosen.map(\.id).filter { !keptIDs.contains($0) }, kept: kept)
    }

    /// "1 kept (typed text)", "2 kept (typed text, agent)", or nil.
    var keptSummary: String? {
        let kept = sleepPlan.kept
        guard !kept.isEmpty else { return nil }
        var why: [String] = []
        if kept.contains(where: { $0.reasons.contains(.typedText) }) { why.append("typed text") }
        if kept.contains(where: { $0.reasons.contains(.agent) }) { why.append("agent") }
        return "\(kept.count) kept (\(why.joined(separator: ", ")))"
    }

    @discardableResult
    func sleepSelected() -> [UUID] {
        refresh()
        let plan = sleepPlan
        guard let workspace, !plan.sleep.isEmpty else { return [] }
        let slept = workspace.sleepTabs(plan.sleep, cause: .byHand)
        keptInView.formUnion(slept)
        selection.subtract(slept)
        refresh()
        return slept
    }

    // MARK: - Selection and going

    var canSelectAll: Bool { !shown.isEmpty && !Set(shown.map(\.id)).isSubset(of: selection) }

    func selectAll() { selection = Set(shown.map(\.id)) }

    /// Escape's first step: true when there was a selection to clear.
    func clearSelection() -> Bool {
        guard !selection.isEmpty else { return false }
        selection = []
        return true
    }

    func goTo(_ id: UUID) { onGoTo?(id) }
}
