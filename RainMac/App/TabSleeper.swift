// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Why Rain put a tab to sleep (mac-tab-activity D5).
enum TabSleepCause: String, Sendable {
    case byHand, idle, memory
}

/// When a tab went to sleep, and why. In memory only; cleared when the tab wakes.
struct TabSleepRecord: Equatable, Sendable {
    let at: Date
    let cause: TabSleepCause
}

/// What keeps a tab awake: mac-tab-sleep D5 as data, read by the sleeper and by Tab Activity
/// alike, so the two never disagree (mac-tab-activity D4).
enum TabAwakeReason: Hashable, Sendable {
    case loading, sound, floatingVideo, camera, microphone, typedText, agent
    case neverSleepSite(String)

    var label: String {
        switch self {
        case .loading: "Loading"
        case .sound: "Sound"
        case .floatingVideo: "Floating video"
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .typedText: "Typed text"
        case .agent: "Agent"
        case .neverSleepSite(let site): "On the never-sleep list (\(site))"
        }
    }
}

/// Puts a workspace's tabs to sleep by themselves (mac-tab-sleep D3–D5): after the chosen
/// time off screen, and when macOS reports memory pressure. Checks once a minute.
@MainActor
final class TabSleeper {
    /// Under a pressure warning, tabs off screen at least this long sleep, oldest first.
    static let warningIdleTime: TimeInterval = 5 * 60
    static let checkInterval: TimeInterval = 60

    private weak var workspace: BrowserWorkspace?
    let settings: TabSleepSettings
    private let now: () -> Date
    /// When each awake tab was last seen on screen, or first seen awake off screen.
    private(set) var lastOnScreen: [UUID: Date] = [:]
    /// What was on screen at the last look, so a tab leaving it is stamped when it leaves.
    private var shownBefore: Set<UUID> = []
    private var timer: Timer?
    private var pressure: DispatchSourceMemoryPressure?

    init(workspace: BrowserWorkspace, settings: TabSleepSettings = .shared, now: @escaping () -> Date = Date.init) {
        self.workspace = workspace
        self.settings = settings
        self.now = now
    }

    /// The minute check and the memory-pressure source. The test host calls `check` and
    /// `relieve` itself, so the machine's own pressure never reaches a test.
    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.check() }
        }
        timer.tolerance = 10
        // The default mode: nothing sleeps under a drag, an open menu or a rename.
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            let critical = event.contains(.critical)
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { _ = self?.relieve(critical: critical) }
            }
        }
        source.resume()
        pressure = source
    }

    /// The sleeper's own clock, so Tab Activity's times agree with its decisions.
    func currentTime() -> Date { now() }

    /// When an awake tab's idle clock started: its last time on screen, or when the sleeper
    /// first saw it awake off screen (a tab opened in the background).
    func idleSince(_ id: UUID) -> Date? { lastOnScreen[id] }

    func stop() {
        timer?.invalidate()
        timer = nil
        pressure?.cancel()
        pressure = nil
    }

    /// Notes what's on screen, then puts to sleep the tabs off screen past the chosen time.
    @discardableResult
    func check() -> [UUID] {
        let idle = note()
        workspace?.activityFeed.bump()
        guard let limit = settings.timing.idleTime else { return [] }
        return sleep(idle.filter { $0.idle >= limit }, cause: .idle)
    }

    /// Memory pressure: on a warning, tabs off screen five minutes or more, oldest first; on
    /// critical pressure, every tab that may sleep.
    @discardableResult
    func relieve(critical: Bool) -> [UUID] {
        let idle = note()
        workspace?.activityFeed.bump()
        guard settings.timing != .never else { return [] }
        return sleep(idle.filter { critical || $0.idle >= Self.warningIdleTime }, cause: .memory)
    }

    /// The workspace calls this when what a window shows changes: tabs that were on screen
    /// until now, and those on screen now, restart their clock (D3).
    func noteScreenChange() {
        guard let workspace else { return }
        let time = now()
        let shown = workspace.tabsOnScreen
        for id in shownBefore.union(shown) {
            lastOnScreen[id] = time
            workspace.sessionForTabID(id)?.noteViewed(time)
        }
        shownBefore = shown
    }

    /// When an awake tab off screen will sleep by itself, if the timing has an idle time and
    /// nothing keeps it awake: its last time on screen plus that time (D2 of mac-tab-activity).
    /// The minute check may act up to a minute later; memory pressure may act sooner.
    func sleepsAt(_ id: UUID) -> Date? {
        guard let limit = settings.timing.idleTime, let since = lastOnScreen[id] else { return nil }
        return since.addingTimeInterval(limit)
    }

    /// Brings the clock up to date: tabs on screen restart it; awake tabs it hasn't seen
    /// start it now; tabs asleep or gone leave it. Returns the awake tabs off screen that
    /// may sleep (D5), with how long they've been off screen, oldest first.
    private func note() -> [(tab: BrowserTab, idle: TimeInterval)] {
        guard let workspace else { return [] }
        let time = now()
        let shown = workspace.tabsOnScreen
        for id in shownBefore.subtracting(shown) {
            lastOnScreen[id] = time
            workspace.sessionForTabID(id)?.noteViewed(time)
        }
        shownBefore = shown
        let awake = workspace.awakeTabs
        lastOnScreen = lastOnScreen.filter { id, _ in awake.contains { $0.id == id } }
        var idle: [(tab: BrowserTab, idle: TimeInterval)] = []
        for tab in awake {
            if shown.contains(tab.id) {
                lastOnScreen[tab.id] = time
                tab.session.noteViewed(time)
                continue
            }
            let since = lastOnScreen[tab.id] ?? time
            lastOnScreen[tab.id] = since
            if mayAutomaticallySleep(tab.session), BrowserWorkspace.resumes(tab.session, pinnedURL: tab.pinnedURL) {
                idle.append((tab, time.timeIntervalSince(since)))
            }
        }
        return idle.sorted { $0.idle > $1.idle }
    }

    /// D5: loading, sound or a floating video, camera or microphone, typed text, an
    /// agent's tab or an agent working in the owner's, or a never-sleep site keep a tab awake.
    func mayAutomaticallySleep(_ session: BrowserSession) -> Bool {
        !session.closed && awakeReasons(session).isEmpty
    }

    /// Every D5 reason that keeps `session` awake, in the order Tab Activity lists them.
    func awakeReasons(_ session: BrowserSession) -> [TabAwakeReason] {
        var reasons: [TabAwakeReason] = []
        if session.isPageLoading { reasons.append(.loading) }
        if session.sidebarMedia.audibleCount > 0 { reasons.append(.sound) }
        if session.floatingVideo != nil { reasons.append(.floatingVideo) }
        if session.cameraCaptureState != .none { reasons.append(.camera) }
        if session.microphoneCaptureState != .none { reasons.append(.microphone) }
        if session.holdsTypedText { reasons.append(.typedText) }
        if session.followsAgentRules { reasons.append(.agent) }
        if let site = settings.neverSleepSite(covering: BrowserWorkspace.sleepSiteURL(of: session)) {
            reasons.append(.neverSleepSite(site))
        }
        return reasons
    }

    private func sleep(_ candidates: [(tab: BrowserTab, idle: TimeInterval)], cause: TabSleepCause) -> [UUID] {
        guard let workspace, !candidates.isEmpty else { return [] }
        let slept = workspace.sleepTabs(candidates.map(\.tab.id), cause: cause)
        for id in slept { lastOnScreen[id] = nil }
        return slept
    }
}
