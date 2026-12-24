// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation

/// Keeps an app-wide list of web servers on this Mac for the toolbar's servers button.
/// Only while Rain is active and not in Low Power Mode: a sweep when Rain becomes active
/// (at most every 30 s) and every 5 minutes, and in between a re-check of the servers
/// already found every 15 s. A server is asked for `/` once while its port stays open
/// (`LocalServerFindings`, shared with the Library). Nothing is stored.
@Observable @MainActor
final class LocalServersMonitor {
    static let shared = LocalServersMonitor()
    private(set) var servers: [LocalServer] = []
    /// The button shows for pages, not for an endpoint that only answers an error.
    var showsButton: Bool { servers.contains(where: \.isPage) }
    /// A sweep is running (the New Tab page says it is looking only then, `mac-new-tab-page` D8).
    private(set) var isSweeping = false

    enum PageState { case looking, paused, ready }
    /// What the New Tab page says while it knows of no server.
    var pageState: PageState {
        if isSweeping && servers.isEmpty { return .looking }
        if servers.isEmpty && ProcessInfo.processInfo.isLowPowerModeEnabled { return .paused }
        return .ready
    }
    @ObservationIgnored private var found: Set<Int> = []
    @ObservationIgnored private var lastSweep: ContinuousClock.Instant?
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var queued: Duration?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var activation: NSObjectProtocol?
    #if DEBUG
    /// The only ports the test host sweeps.
    @ObservationIgnored var portsForTesting: [Int] = []
    func resetForTesting() {
        found = []; lastSweep = nil; servers = []; portsForTesting = []; LocalServerFindings.known = [:]
    }
    #endif

    func start() {
        guard loop == nil, !TestHostIsolation.isUITestLaunch else { return }
        #if DEBUG
        // The test host never sweeps: it would list this Mac's servers.
        if TestHostIsolation.isXCTestHost { return }
        #endif
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAutomatically(sweepingAfter: .seconds(30)) }
        }
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if NSApp.isActive { self?.refreshAutomatically(sweepingAfter: .seconds(300)) }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func refreshAutomatically(sweepingAfter interval: Duration) {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        refresh(sweepingAfter: interval)
    }

    /// The New Tab page showing counts like Rain becoming active: the same guards (active app,
    /// not Low Power Mode) and the same 30 s floor. `refresh(sweepingAfter:)` has no guards,
    /// so the page never calls it (`mac-new-tab-page` D8).
    func refreshForPage() {
        guard NSApp.isActive else { return }
        refreshAutomatically(sweepingAfter: .seconds(30))
    }

    /// Re-checks the found servers, and sweeps for new ones if the last sweep is older than
    /// `interval`. A request during a scan runs once that scan ends.
    func refresh(sweepingAfter interval: Duration) {
        guard !scanning else {
            queued = min(queued ?? interval, interval)
            return
        }
        let now = ContinuousClock.now
        let full = lastSweep.map { now - $0 >= interval } ?? true
        var sweep = LocalServerDiscovery.defaultPorts
        #if DEBUG
        if TestHostIsolation.isXCTestHost { sweep = portsForTesting }
        #endif
        let ports = full ? sweep : Array(found)
        guard !ports.isEmpty else { return }
        scanning = true
        if full { isSweeping = true }
        Task { @MainActor in
            let result = await LocalServerDiscovery.scan(ports: ports, known: LocalServerFindings.known)
            LocalServerFindings.record(result, scanned: ports)
            self.found = Set(result.keys)
            if full { self.lastSweep = now }
            let next = result.values.compactMap { finding -> LocalServer? in
                if case .server(let server) = finding { return server }
                return nil
            }.sorted { $0.port < $1.port }
            if next != self.servers { self.servers = next }
            self.scanning = false
            if self.isSweeping { self.isSweeping = false }
            if let queued = self.queued {
                self.queued = nil
                self.refresh(sweepingAfter: queued)
            }
        }
    }
}
