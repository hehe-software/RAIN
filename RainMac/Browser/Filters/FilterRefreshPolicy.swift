// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import IOKit.ps

/// How old the enabled filter lists are, from their download records, as window starts
/// (`FilterRefreshPolicy.windowStart`).
nonisolated struct FilterListFreshness: Sendable, Equatable {
    /// The oldest enabled list's window start. Nil when a list was never tried (no text, no attempt).
    var oldest: Date?
    /// The oldest window start among lists with no text yet; `.distantPast` for one never tried.
    /// Nil when every enabled list has text.
    var oldestWithoutText: Date?

    func age(at now: Date) -> TimeInterval {
        oldest.map { now.timeIntervalSince($0) } ?? .infinity
    }

    /// A list with no text yet whose retry is due: it has no compiled rules at all.
    func listWithoutTextIsDue(at now: Date) -> Bool {
        oldestWithoutText.map { now.timeIntervalSince($0) >= FilterRefreshPolicy.listMaxAge } ?? false
    }
}

/// When the filter lists may be downloaded (`mac-filter-refresh`, `mac-arc-polish` 3d.5).
/// A daily list change costs a WebKit compile of several seconds, so the 24 h refresh runs
/// from a background check while Rain is open, and a launch downloads only when the lists
/// are missing or a week old.
nonisolated enum FilterRefreshPolicy {
    /// A list this old is refreshed by the background check (and by a launch that must refresh).
    static let listMaxAge: TimeInterval = 24 * 60 * 60
    /// A launch downloads only when the oldest list is this old, or a list is missing.
    static let launchCeiling: TimeInterval = 7 * 24 * 60 * 60
    /// On battery or in Low Power Mode the check still refreshes lists this old.
    static let batteryCeiling: TimeInterval = 3 * 24 * 60 * 60
    /// The background check leaves the first minutes after the launch step alone.
    static let launchQuiet: TimeInterval = 10 * 60
    /// A list whose last download failed is due again this long after the attempt.
    static let failureRetry: TimeInterval = 6 * 60 * 60
    static let checkInterval: TimeInterval = 60 * 60
    static let checkTolerance: TimeInterval = 30 * 60

    nonisolated struct Conditions: Sendable, Equatable {
        var onBattery = false
        var lowPowerMode = false
        var thermal: ProcessInfo.ThermalState = .nominal

        /// The Mac's power source and thermal state. An unreadable power source counts as AC.
        static func current() -> Conditions {
            let info = ProcessInfo.processInfo
            var onBattery = false
            if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
               let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? {
                onBattery = source == kIOPMBatteryPowerKey || source == kIOPMUPSPowerKey
            }
            return Conditions(onBattery: onBattery, lowPowerMode: info.isLowPowerModeEnabled, thermal: info.thermalState)
        }
    }

    enum Wait: String, Sendable {
        case launchQuiet = "launch"
        case systemDefers = "system"
        case thermal
        case battery
        case busy
    }

    enum Decision: Sendable, Equatable {
        /// Download what is 24 h old, compile and publish.
        case refresh
        /// On battery, before the 3-day ceiling: try only the lists with no text yet, which have no
        /// rules at all; the others keep waiting.
        case refreshWithoutText
        /// The lists are fresh.
        case notDue
        /// The lists are due, but not now.
        case wait(Wait)
    }

    /// When a list's 24 h window began: its last download, or after a failed attempt a window
    /// that ends `failureRetry` after it. Nil when the list was never tried. A list that cannot be
    /// downloaded (a dead address) is retried every few hours and never counts as missing again.
    static func windowStart(downloaded: Date?, attempted: Date?) -> Date? {
        let retry = attempted?.addingTimeInterval(failureRetry - listMaxAge)
        switch (downloaded, retry) {
        case let (downloaded?, retry?): return max(downloaded, retry)
        case let (downloaded?, nil): return downloaded
        case let (nil, retry?): return retry
        case (nil, nil): return nil
        }
    }

    /// The launch step refreshes everything 24 h old only for a never-tried list or a week-old one,
    /// so a launch that must refresh does it once. Otherwise it only tries lists with no text yet.
    static func launchDownloads(_ freshness: FilterListFreshness, now: Date) -> Bool {
        freshness.age(at: now) >= launchCeiling
    }

    static func background(
        _ freshness: FilterListFreshness,
        launchedAt: Date,
        now: Date,
        conditions: Conditions,
        systemDefers: Bool
    ) -> Decision {
        let age = freshness.age(at: now)
        guard age >= listMaxAge else { return .notDue }
        if now.timeIntervalSince(launchedAt) < launchQuiet { return .wait(.launchQuiet) }
        if systemDefers { return .wait(.systemDefers) }
        if conditions.thermal == .serious || conditions.thermal == .critical { return .wait(.thermal) }
        if conditions.onBattery || conditions.lowPowerMode, age < batteryCeiling {
            return freshness.listWithoutTextIsDue(at: now) ? .refreshWithoutText : .wait(.battery)
        }
        return .refresh
    }
}

/// The background check: once when the launch's quiet minutes end, so a short session still
/// refreshes, then about hourly from the system scheduler. The scheduler's block runs on its own
/// queue; the check runs on the main actor and reports whether the system asked to defer.
@MainActor
enum FilterRefreshSchedule {
    typealias Check = @MainActor (_ systemDefers: Bool) async -> FilterRefreshPolicy.Decision

    /// Keeps the checks armed. Read from the scheduler's queue; both stored values are immutable.
    nonisolated final class Activity: @unchecked Sendable {
        fileprivate let scheduler: NSBackgroundActivityScheduler
        fileprivate let first: Task<Void, Never>

        fileprivate init(scheduler: NSBackgroundActivityScheduler, first: Task<Void, Never>) {
            self.scheduler = scheduler
            self.first = first
        }

        deinit {
            first.cancel()
            scheduler.invalidate()
        }
    }

    /// Arms the checks and returns what keeps them alive. Nil in the XCTest host and UI-test
    /// launches, where nothing may reach the real list servers; tests call the check directly.
    static func system(_ check: @escaping Check) -> AnyObject? {
        guard !TestHostIsolation.isXCTestHost, !TestHostIsolation.isUITestLaunch else { return nil }
        let first = Task(priority: .utility) {
            // Half a minute past the quiet window, so the check never lands inside it.
            try? await Task.sleep(nanoseconds: UInt64((FilterRefreshPolicy.launchQuiet + 30) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            _ = await check(false)
        }
        let identifier = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").filter-refresh"
        let scheduler = NSBackgroundActivityScheduler(identifier: identifier)
        scheduler.repeats = true
        scheduler.interval = FilterRefreshPolicy.checkInterval
        scheduler.tolerance = FilterRefreshPolicy.checkTolerance
        scheduler.qualityOfService = .utility
        let activity = Activity(scheduler: scheduler, first: first)
        scheduler.schedule { [weak activity] completion in
            let systemDefers = activity?.scheduler.shouldDefer ?? false
            Task { @MainActor in
                let decision = await check(systemDefers)
                completion(decision == .wait(.systemDefers) ? .deferred : .finished)
            }
        }
        return activity
    }
}
