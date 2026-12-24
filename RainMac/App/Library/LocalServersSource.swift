// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation

/// The Local Servers section: web servers answering on this Mac, found when the section
/// opens and refreshed while it stays on screen. Nothing is stored.
@MainActor
final class LocalServersSource: LibrarySectionSource {
    let section = LibrarySection.servers
    private let library: BrowserLibraryController?
    private let ports: [Int]
    private let includesHistory: Bool
    private let interval: Duration
    private let ticker = LocalServersTicker()
    /// Whether the section can be seen: no refresh while the window is hidden or covered.
    var isShown: () -> Bool = { true }
    /// Open ports already asked for `/`, kept only while they stay open.
    private var known: [Int: LocalServerDiscovery.Finding] = [:]
    private var scope: LibraryPanelScope?
    private var lastSweep: ContinuousClock.Instant?
    private var lastScan: (candidates: Set<Int>, at: ContinuousClock.Instant)?
    /// Between full sweeps, refreshes only re-check the ports already found.
    private let sweepInterval: Duration

    /// The test host sweeps nothing unless a test passes its own ports: a real sweep would
    /// list this Mac's servers.
    init(library: BrowserLibraryController?, ports: [Int]? = nil, includesHistory: Bool = true,
         interval: Duration = .seconds(5), sweepInterval: Duration = .seconds(10)) {
        self.library = library
        var defaults = LocalServerDiscovery.defaultPorts
        #if DEBUG
        if TestHostIsolation.isXCTestHost { defaults = [] }
        #endif
        self.ports = ports ?? defaults
        self.includesHistory = includesHistory
        self.interval = interval
        self.sweepInterval = sweepInterval
    }

    func load(_ request: LibraryRequest) async throws -> [LibraryGroup] {
        try request.check()
        // What one profile's History revealed never carries into another profile or a private window.
        if request.scope != scope {
            scope = request.scope
            known = [:]; lastSweep = nil; lastScan = nil
        }
        var history: [Int: Bool] = [:]
        if includesHistory, case .profile(let profile) = request.scope, let library, library.isAvailable {
            history = await historyPorts(library, profile: profile)
            try request.check()
        }
        let now = ContinuousClock.now
        let candidates = Set(ports).union(history.keys)
        // A search keystroke or section switch right after a scan filters what was found.
        if let lastScan, lastScan.candidates == candidates, now - lastScan.at < .seconds(2) {
            return groups(history: history, request: request)
        }
        let full = lastSweep.map { now - $0 >= sweepInterval } ?? true
        let scanned = full ? candidates : Set(known.keys).union(history.keys)
        // Answers are shared app-wide (a server is asked once); which ports are listed is this scope's.
        let found = await LocalServerDiscovery.scan(ports: Array(scanned), known: LocalServerFindings.known)
        // Keep what was learned even if this load is superseded, so nobody is asked twice.
        LocalServerFindings.record(found, scanned: scanned)
        known = found
        if full { lastSweep = now }
        lastScan = (candidates, ContinuousClock.now)
        try request.check()
        return groups(history: history, request: request)
    }

    private func groups(history: [Int: Bool], request: LibraryRequest) -> [LibraryGroup] {
        let servers = known.compactMap { port, finding -> LocalServer? in
            let server: LocalServer? = if case .server(let server) = finding { server } else { nil }
            // A plain-HTTP probe can't read a TLS server: History knows it by its scheme.
            if history[port] == true, (server?.status ?? 400) >= 400 {
                return LocalServer(port: port, status: 0, title: nil, framework: nil, secure: true)
            }
            return server
        }.sorted { $0.port < $1.port }
        let items = matching(servers.map(item), request: request)
        return items.isEmpty ? [] : [LibraryGroup(id: "servers", title: "", items: items)]
    }

    func perform(_ action: LibraryAction, items: [LibraryItem], request: LibraryRequest) async throws -> LibraryEffect {
        try request.check()
        return linkEffect(action, items: items)
    }

    /// Ticks while the section is open and on screen; the Library drops the observation when
    /// it closes or switches section, and the loop ends at its next wake.
    func observe(_ changed: @escaping () -> Void) -> LibrarySourceObservation {
        let ticker = ticker
        let observation = LibrarySourceObservation(read: { _ = ticker.tick }, changed: changed)
        let interval = interval
        Task { @MainActor [weak self, weak observation] in
            while true {
                try? await Task.sleep(for: interval)
                guard let observation, observation.isActive else { return }
                if self?.isShown() != false { ticker.tick += 1 }
            }
        }
        return observation
    }

    private func item(_ server: LocalServer) -> LibraryItem {
        let id = LocalServerTileItem.id(port: server.port)
        // An API often answers its root with an error: the status says what it is.
        let status = server.status >= 400 ? String(server.status) : nil
        let details = [server.framework, status].compactMap { $0 }
        let secondary = server.title == nil
            ? (details.isEmpty ? (server.secure ? "HTTPS" : "Web server") : details.joined(separator: " · "))
            : ([server.address] + details).joined(separator: " · ")
        return LibraryItem(id: id, section: section, title: server.title ?? server.address,
                           secondary: secondary, url: server.url, date: .distantPast, server: server)
    }

    /// Ports of loopback addresses opened before, so a server on an unusual port is found
    /// too; the value is whether History opened it over HTTPS.
    private func historyPorts(_ library: BrowserLibraryController, profile: UUID) async -> [Int: Bool] {
        var ports: [Int: Bool] = [:]
        for host in ["localhost", "127.0.0.1", "[::1]"] {
            let rows = (try? await library.history(matching: host, limit: 200, profileID: profile)) ?? []
            for row in rows {
                guard let urlHost = row.url.host?.lowercased(), ["localhost", "127.0.0.1", "::1"].contains(urlHost),
                      let port = row.url.port else { continue }
                ports[port] = (ports[port] ?? false) || row.url.scheme?.lowercased() == "https"
            }
        }
        return ports
    }
}

/// Bumped while Local Servers is shown, so the Library reloads the section.
@Observable @MainActor
final class LocalServersTicker { var tick = 0 }
