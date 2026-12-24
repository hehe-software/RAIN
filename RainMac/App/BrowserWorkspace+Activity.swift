// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// A counter the workspace bumps where changes already pass (sync, media, sleep, the sleeper's
/// minute check), so Tab Activity hears of changes sessions don't report themselves
/// (mac-tab-activity D7). Nothing reads it while Tab Activity is closed.
@MainActor
@Observable
final class TabActivityFeed {
    private(set) var revision: UInt64 = 0
    func bump() { revision &+= 1 }
}

/// One tab, pinned row or tile as Tab Activity lists it: a value built from Rain's own state,
/// holding no web view (mac-tab-activity D2).
struct TabActivityRow: Identifiable, Equatable {
    enum Kind: Equatable { case tab, pinned, tile }
    /// In the order the list puts them: awake tabs first.
    enum State: Int, Comparable {
        case awake, stopped, loading, showing, asleep
        static func < (a: State, b: State) -> Bool { a.rawValue < b.rawValue }

        var title: String {
            switch self {
            case .awake: "Awake"
            case .stopped: "Page Stopped"
            case .loading: "Loading"
            case .showing: "Showing"
            case .asleep: "Asleep"
            }
        }
    }

    let id: UUID
    var kind: Kind
    var title: String
    var site: String?
    var sessionName: String
    var sessionColor: String
    var profileName: String?
    var state: State
    var reasons: [TabAwakeReason]
    var lastViewed: Date?
    /// When the idle clock of an awake tab off screen started (TabSleeper), for ordering tabs
    /// opened in the background and never viewed.
    var idleSince: Date?
    var sleepsAt: Date?
    var slept: TabSleepRecord?
    var stops: Int
    var canSleep: Bool
    /// False for a page with no web address to come back to: it can't sleep at all.
    var resumes: Bool

    var isAwake: Bool { state != .asleep }

    /// "Now", "12 min ago", "3 h ago", "2 d ago", or "—" when not viewed since Rain opened.
    func lastViewedText(now: Date) -> String {
        if state == .showing { return "Now" }
        guard let lastViewed else { return "—" }
        return Self.ago(now.timeIntervalSince(lastViewed))
    }

    /// What automatic sleep will do with this tab, or did (D2).
    func autoSleepText(now: Date, timing: TabSleepSettings.Timing) -> String {
        switch state {
        case .asleep:
            guard let slept else { return "Asleep" }
            let time = slept.at.formatted(date: .omitted, time: .shortened)
            switch slept.cause {
            case .byHand: return "Slept \(time) by you"
            case .idle: return "Slept \(time) · idle"
            case .memory: return "Slept \(time) · memory low"
            }
        case .showing: return "Not while showing"
        case .awake, .stopped, .loading:
            if !resumes { return "No page to return to" }
            if !reasons.isEmpty { return "Kept awake: " + reasons.map(\.label).joined(separator: ", ") }
            switch timing {
            case .never: return "Off"
            case .memoryOnly: return "When memory is low"
            default:
                guard let sleepsAt else { return timing.displayName }
                let left = sleepsAt.timeIntervalSince(now)
                return left < 60 ? "Soon" : "In about \(Self.span(left))"
            }
        }
    }

    static func ago(_ interval: TimeInterval) -> String {
        interval < 60 ? "Just now" : "\(span(interval)) ago"
    }

    /// "4 min", "3 h", "2 d".
    static func span(_ interval: TimeInterval) -> String {
        let minutes = max(1, Int(interval / 60))
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours) h" }
        return "\(hours / 24) d"
    }
}

extension BrowserWorkspace {
    /// Every tab, pinned row and tile of every profile, private ones aside (D1). Reads only
    /// Rain's own state: no page is asked anything.
    func activityRows() -> [TabActivityRow] {
        let shown = tabsOnScreen
        let profiles = catalog.profiles
        var rows: [TabActivityRow] = []
        for profile in profiles {
            let profileName = profiles.count > 1 ? profile.profile.name : nil
            for tile in profile.essentials {
                rows.append(activityRow(tile, kind: .tile, sessionName: "Every session", color: profile.defaultSpace.color,
                                        profileName: profileName, shown: shown))
            }
            for space in profile.allSpaces {
                for tab in space.pinnedTabs {
                    rows.append(activityRow(tab, kind: .pinned, sessionName: space.name, color: space.color,
                                            profileName: profileName, shown: shown))
                }
                for tab in space.tabs {
                    rows.append(activityRow(tab, kind: .tab, sessionName: space.name, color: space.color,
                                            profileName: profileName, shown: shown))
                }
            }
        }
        return rows
    }

    private func activityRow(_ tab: BrowserTab, kind: TabActivityRow.Kind, sessionName: String, color: String,
                             profileName: String?, shown: Set<UUID>) -> TabActivityRow {
        let session = tab.session
        let state: TabActivityRow.State
        if shown.contains(tab.id) { state = .showing }
        else if !tab.isLoaded { state = .asleep }
        else if session.pageCrashed { state = .stopped }
        else if session.isPageLoading { state = .loading }
        else { state = .awake }
        let awakeOffScreen = state != .showing && state != .asleep
        let reasons = awakeOffScreen ? (tabSleeper?.awakeReasons(session) ?? []) : []
        let url = Self.sleepSiteURL(of: session) ?? tab.pinnedURL
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return TabActivityRow(
            id: tab.id, kind: kind,
            title: title.isEmpty || title == "Rain" ? (url?.host ?? "New Tab") : title,
            site: url?.host,
            sessionName: sessionName, sessionColor: color, profileName: profileName,
            state: state, reasons: reasons,
            lastViewed: session.lastViewed,
            idleSince: awakeOffScreen ? tabSleeper?.idleSince(tab.id) : nil,
            sleepsAt: awakeOffScreen && reasons.isEmpty ? tabSleeper?.sleepsAt(tab.id) : nil,
            slept: state == .asleep ? session.slept : nil,
            stops: session.pageStops,
            canSleep: awakeOffScreen && !commandsSuspended && Self.resumes(session, pinnedURL: tab.pinnedURL),
            resumes: Self.resumes(session, pinnedURL: tab.pinnedURL)
        )
    }
}
