// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB
import Observation

enum PlaylistAddResult: Equatable, Sendable {
    case added(PlaylistItem)
    case duplicate(PlaylistItem)
    case limitReached
    case unavailable
}

/// Observable library. A direct `src` is probed before insert. Page-only items skip the probe.
/// Preparation is not started here.
@MainActor
@Observable
final class PlaylistModel {
    private let library: PlaylistLibrary
    @ObservationIgnored private let probe: any PlaylistProbing
    @ObservationIgnored private let flagsProvider: () -> PlaylistSettings
    /// Runs inside the placement transaction, after the writes. A throw rolls them back.
    @ObservationIgnored var placementCommitFailure: (() throws -> Void)?

    private(set) var folders: [PlaylistFolder] = []
    private(set) var itemsByFolder: [UUID: [PlaylistItem]] = [:]
    private(set) var recentlyPlayed: [PlaylistItem] = []
    private(set) var totalCount: Int = 0
    private(set) var flags: PlaylistSettings = .shipping

    var isEnabled: Bool { flags.enabled }
    var allItems: [PlaylistItem] { folders.flatMap { items(in: $0.id) } }

    init(
        store: PlaylistStore,
        probe: any PlaylistProbing = PlaylistProbe(),
        allowance: any PlaylistAllowance = LimitedPlaylistAllowance(),
        flags: @escaping () -> PlaylistSettings = { RainConfiguration.playlistFlags() }
    ) {
        self.library = PlaylistLibrary(store: store, allowance: allowance)
        self.probe = probe
        self.flagsProvider = flags
        reload()
    }

    func items(in folderID: UUID) -> [PlaylistItem] {
        itemsByFolder[folderID] ?? []
    }

    func reload() {
        flags = flagsProvider()
        do {
            let folders = try library.folders()
            var map: [UUID: [PlaylistItem]] = [:]
            var total = 0
            for folder in folders {
                let items = try library.items(in: folder.id)
                map[folder.id] = items
                total += items.count
            }
            self.folders = folders
            self.itemsByFolder = map
            self.recentlyPlayed = try library.recentlyPlayed()
            self.totalCount = total
        } catch {
            FilterLog.log("playlist", "reload failed")
        }
    }

    func add(
        _ media: DetectedMedia,
        browserProfileID: UUID? = nil,
        becameLive: @MainActor () -> Bool = { false }
    ) async -> PlaylistAddResult {
        flags = flagsProvider()
        guard flags.enabled else { return .unavailable }
        let host = AddressResolver.hostForDisplay(media.pageSrc)
        if media.isLive {
            FilterLog.log("playlist", "add live host=\(host)")
            return .unavailable
        }
        if let src = media.src {
            guard PlaylistURLRule.accepts(src) else {
                FilterLog.log("playlist", "add rejected host=\(AddressResolver.hostForDisplay(src))")
                return .unavailable
            }
            let cookieHeader = await PlaylistCookieJar.header(for: src, profileID: browserProfileID)
            let playable = await probe.isPlayable(src, pageURL: media.pageSrc, cookieHeader: cookieHeader)
            flags = flagsProvider()
            guard flags.enabled else { return .unavailable }
            if !playable {
                FilterLog.log("playlist", "probe failed host=\(AddressResolver.hostForDisplay(src))")
                return .unavailable
            }
        } else {
            flags = flagsProvider()
            guard flags.enabled else { return .unavailable }
        }
        if becameLive() {
            FilterLog.log("playlist", "add live host=\(host)")
            return .unavailable
        }
        do {
            var candidate = PlaylistCandidate(media: media)
            candidate.browserProfileID = browserProfileID
            let outcome = try library.add(candidate)
            switch outcome {
            case .added(let item):
                reload()
                FilterLog.log("playlist", "added host=\(host)")
                return .added(item)
            case .duplicate(let item):
                return .duplicate(item)
            case .limitReached:
                return .limitReached
            case .rejectedLive, .invalid:
                FilterLog.log("playlist", "add unavailable host=\(host)")
                return .unavailable
            }
        } catch {
            FilterLog.log("playlist", "add failed host=\(host)")
            return .unavailable
        }
    }

    /// Re-reads the stored document. The filter coordinator owns the network refresh.
    func refreshFlags() {
        flags = flagsProvider()
    }

    func item(id: UUID) -> PlaylistItem? {
        for folder in folders {
            if let item = items(in: folder.id).first(where: { $0.id == id }) {
                return item
            }
        }
        return nil
    }

    func updatePosition(id: UUID, seconds: Double, playedAt: Date = Date()) {
        do {
            try library.updatePosition(id: id, seconds: seconds, playedAt: playedAt)
        } catch {
            FilterLog.log("playlist", "position failed")
            return
        }
        for folderID in itemsByFolder.keys {
            guard var items = itemsByFolder[folderID],
                  let index = items.firstIndex(where: { $0.id == id }) else { continue }
            items[index].lastPosition = seconds
            items[index].lastPlayed = playedAt
            itemsByFolder[folderID] = items
        }
        recentlyPlayed = (try? library.recentlyPlayed()) ?? recentlyPlayed
    }

    /// Persists a recovered stream, then reloads. Nil when the row is gone or the URL is refused.
    @discardableResult
    func replaceStreamURL(id: UUID, url: URL) -> PlaylistItem? {
        guard PlaylistURLRule.accepts(url) else {
            FilterLog.log("playlist", "stream rejected host=\(AddressResolver.hostForDisplay(url))")
            return nil
        }
        do {
            let stored = try library.replaceStreamURL(id: id, url: url)
            reload()
            return stored
        } catch {
            FilterLog.log("playlist", "stream replace failed host=\(AddressResolver.hostForDisplay(url))")
            return nil
        }
    }

    @discardableResult
    func updateDurationIfMissing(id: UUID, seconds: Double) -> Bool {
        guard seconds.isFinite, seconds > 0 else { return false }
        let wrote: Bool
        do {
            wrote = try library.updateDurationIfMissing(id: id, seconds: seconds)
        } catch {
            FilterLog.log("playlist", "duration failed")
            return false
        }
        let resolved: Double?
        if wrote {
            resolved = seconds
        } else if let current = item(id: id)?.duration, current > 0 {
            resolved = current
        } else {
            resolved = try? library.item(id: id)?.duration
        }
        guard let resolved, resolved > 0 else { return false }
        rememberDuration(id: id, seconds: resolved)
        return true
    }

    private func rememberDuration(id: UUID, seconds: Double) {
        for folderID in itemsByFolder.keys {
            guard var items = itemsByFolder[folderID],
                  let index = items.firstIndex(where: { $0.id == id }) else { continue }
            guard items[index].duration != seconds else { continue }
            items[index].duration = seconds
            itemsByFolder[folderID] = items
        }
        if let index = recentlyPlayed.firstIndex(where: { $0.id == id }),
           recentlyPlayed[index].duration != seconds {
            recentlyPlayed[index].duration = seconds
        }
    }

    func remove(id: UUID) {
        perform("remove") { try library.remove(id: id) }
    }

    func move(id: UUID, to folderID: UUID) {
        perform("move") { try library.move(id: id, to: folderID) }
    }

    func reorder(ids: [UUID], in folderID: UUID) {
        perform("reorder") { try library.reorder(ids: ids, in: folderID) }
    }

    func place(id: UUID, beside target: UUID, placeAfter: Bool, in folderID: UUID) {
        let failure = placementCommitFailure
        perform("place") {
            try library.place(id: id, beside: target, placeAfter: placeAfter, in: folderID, beforeCommit: failure)
        }
    }

    @discardableResult
    func createFolder(title: String) -> PlaylistFolder? {
        do {
            let folder = try library.insertFolder(title: title)
            reload()
            return folder
        } catch {
            FilterLog.log("playlist", "create folder failed")
            reload()
            return nil
        }
    }

    func renameFolder(id: UUID, title: String) {
        perform("rename folder") { try library.renameFolder(id: id, title: title) }
    }

    func deleteFolder(id: UUID) {
        perform("delete folder") { try library.deleteFolder(id: id) }
    }

    private func perform(_ name: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            FilterLog.log("playlist", "\(name) failed")
        }
        reload()
    }
}

/// Process library, installed once the database is open. The window slice reads `model`.
@MainActor
enum PlaylistCenter {
    private(set) static var model: PlaylistModel?
    /// The queue `install` was given. Origin checks use it. Nil until then, including under XCTest.
    private(set) static var queue: DatabaseQueue?

    static func install(queue: DatabaseQueue) {
        self.queue = queue
        model = PlaylistModel(store: PlaylistStore(queue: queue))
    }

    /// Drops a library installed by a test. Production calls `install` once.
    static func resetForTesting() {
        model = nil
        queue = nil
    }

    /// Puts back whatever `resetForTesting` cleared. Tests restore the previous pair.
    static func restoreForTesting(model: PlaylistModel?, queue: DatabaseQueue?) {
        self.model = model
        self.queue = queue
    }
}
