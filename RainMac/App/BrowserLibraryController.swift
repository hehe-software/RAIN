// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import Foundation
import GRDB
import Observation
import RaindropModels

/// Ordered admission for normal history. One worker runs store calls; the database stays in `BrowserLibraryStore`.
@MainActor
@Observable
final class BrowserLibraryController {
    struct BookmarkOperations {
        var list: @MainActor (UUID) async throws -> [BrowserLibraryStore.Bookmark]
        var add: @MainActor (URL, String, UUID) async throws -> BrowserLibraryStore.Bookmark
        var rename: @MainActor (UUID, String, UUID) async throws -> BrowserLibraryStore.Bookmark
        var remove: @MainActor (UUID, UUID) async throws -> Void
        var reorder: @MainActor ([UUID], UUID) async throws -> Void
    }
    struct ReadingListOperations {
        var list: @MainActor (UUID) async throws -> [BrowserReadingListEntry]
        var add: @MainActor (URL, String, String, Data?, UUID) async throws -> BrowserReadingListEntry
        var setRead: @MainActor (UUID, Bool, UUID) async throws -> Void
        var remove: @MainActor (UUID, UUID) async throws -> Void
    }

    struct Operations {
        /// Every operation carries the profile it acts on. History, bookmarks and the
        /// Reading List are profile-scoped like iOS; the Personal profile is the default.
        var recordVisit: @MainActor (URL, String, Date, UUID) async throws -> Void
        var updateTitle: @MainActor (URL, String, UUID) async throws -> Void
        var history: @MainActor (String, Int, UUID) async throws -> [BrowserLibraryStore.HistoryEntry]
        var clearHistory: @MainActor (UUID) async throws -> Void
        /// Nil on test doubles, which only implement a full-profile `clearHistory`.
        var clearHistoryInRange: (@MainActor (UUID, BrowserLibraryStore.HistoryClearRange, Date, Calendar) async throws -> Void)? = nil
        var bookmarks: BookmarkOperations? = nil
        var readingList: ReadingListOperations? = nil
        /// Registrable-domain Shields store opened with this library. Nil for test doubles.
        var siteShields: (any SiteShieldSettingsStore)? = nil
        var siteDarkMode: (any SiteDarkModeStore)? = nil
        var mediaCapture: (any MediaCaptureSettingsStore)? = nil
        var certificateExceptions: (any CertificateExceptionStore)? = nil
        /// Queue opened with this library. Nil for test doubles. Playlist shares it.
        var databaseQueue: DatabaseQueue? = nil
        var downloads: DownloadOperations? = nil
        /// Profile-scoped history. Nil keeps the Personal closures above, so existing doubles stay valid.
        var recordVisitInProfile: (@MainActor (URL, String, Date, UUID) async throws -> Void)? = nil
        /// With how the visit came and what was typed (`mac-address-suggestions` D2). Nil falls
        /// back to the closures above, so existing doubles stay valid.
        var recordVisitWithContext: (@MainActor (URL, String, Date, UUID, BrowserLibraryStore.HistoryVisitContext) async throws -> Void)? = nil
        var updateTitleInProfile: (@MainActor (URL, String, UUID) async throws -> Void)? = nil
        var historyInProfile: (@MainActor (String, Int, UUID) async throws -> [BrowserLibraryStore.HistoryEntry])? = nil
        /// Host-prefix tier before `LIMIT`. Nil falls back to recency history so existing doubles stay valid.
        var commandBarHistory: (@MainActor (String, Int, UUID) async throws -> [BrowserLibraryStore.HistoryEntry])? = nil
        var frequentHistory: (@MainActor (Int, UUID) async throws -> [BrowserLibraryStore.HistoryEntry])? = nil
        var historyTitles: (@MainActor ([URL], UUID) async throws -> [URL: String])? = nil
        var profiles: ProfileMutations? = nil
    }

    /// Store writes for profiles and spaces. Nil on test doubles that only exercise history.
    struct ProfileMutations {
        var createProfile: @MainActor (String, String, String) async throws -> BrowserProfile
        var renameProfile: @MainActor (UUID, String) async throws -> BrowserProfile
        var setProfileAppearance: @MainActor (UUID, String, String) async throws -> BrowserProfile
        var deleteProfile: @MainActor (UUID) async throws -> Void
        var createTabGroup: @MainActor (String, UUID) async throws -> BrowserTabGroup
        var renameTabGroup: @MainActor (UUID, String, UUID) async throws -> BrowserTabGroup
        var deleteTabGroup: @MainActor (UUID, UUID) async throws -> Void
        var setSpaceAppearance: @MainActor (UUID, String, String) async throws -> Void
        var reloadCatalog: @MainActor () async throws -> any SpaceLibraryCatalog
    }

    struct DownloadOperations {
        var list: @MainActor () async throws -> [BrowserLibraryStore.DownloadRecord]
        var record: @MainActor (BrowserLibraryStore.DownloadRecord) async throws -> Void
        var remove: @MainActor (UUID) async throws -> Void
    }

    enum Failure: Error, Equatable, Sendable {
        case unavailable
        case suspended
        case staleQuery
    }

    private(set) var isLoading = false
    private(set) var isAvailable = false
    private(set) var errorMessage: String?
    private(set) var revision: UInt64 = 0
    private(set) var bookmarkRevision: UInt64 = 0
    /// Bumped by every committed Reading List mutation.
    private(set) var readingListRevision: UInt64 = 0
    /// Published when `start()` opens the database. Nil until then, and nil for test doubles.
    private(set) var siteDarkModeStore: (any SiteDarkModeStore)?
    private(set) var mediaCaptureStore: (any MediaCaptureSettingsStore)?
    private(set) var certificateExceptionStore: (any CertificateExceptionStore)?
    private(set) var siteShieldStore: (any SiteShieldSettingsStore)?
    /// Same queue as `siteShieldStore`. Nil until `start()` opens the database, and nil for test doubles.
    private(set) var databaseQueue: DatabaseQueue?
    /// Profiles and spaces prefetched at `start()`. Personal-only until then, and for test doubles.
    private(set) var spaceLibrary: any SpaceLibraryCatalog = LibrarySpaceCatalog.personalOnly
    /// False when a profile, tab-group, or appearance read threw. A confirmed Personal-only
    /// library is true with `LibrarySpaceCatalog.personalOnly`. Callers must not fold a session
    /// against this controller while this is false.
    private(set) var isSpaceCatalogReady = false

    /// Holds the store opened by the file-URL convenience init so the catalog can be read back.
    private final class OpenedStore {
        var store: BrowserLibraryStore?
    }

    private let openLibrary: @MainActor () async throws -> Operations
    private let openedStore: OpenedStore?
    private let loadSpaceLibrary: (@MainActor () async throws -> any SpaceLibraryCatalog)?
    private var operations: Operations?
    private var startTask: Task<Void, Never>?
    private var isSuspended = false

    private var historyEpoch: UInt64 = 0
    private var queryGeneration: UInt64 = 0
    private var bookmarkGeneration: UInt64 = 0
    private var readingListGenerationQuery: UInt64 = 0
    private var nextJobID: UInt64 = 1
    private var sessions: [UUID: SessionTrace] = [:]
    /// Title ownership is per profile. Two profiles can commit the same URL
    /// without either one stealing the other's title callback.
    private var urlOwners: [PageKey: Owner] = [:]

    private var queue: [Job] = []
    private var active: Job?
    private var worker: Task<Void, Never>?
    private var blockedError: Error?
    private var failedJobID: UInt64?
    private var retryArmed = false
    /// True only while an explicit retry worker has not yet resumed its waiters.
    private var retryInFlight = false
    private var queryWaiters: [QueryWait] = []
    private var drainWaiters: [CheckedContinuation<Void, Error>] = []

    convenience init(fileURL: URL) {
        let opened = OpenedStore()
        self.init(openedStore: opened, open: {
            let store = try await BrowserLibraryStore.open(at: fileURL)
            opened.store = store
            return Operations(
                recordVisit: { url, title, date, profileID in
                    try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID)
                },
                updateTitle: { url, title, profileID in
                    try await store.updateHistoryTitle(url: url, title: title, privacy: .normal, profileID: profileID)
                },
                history: { matching, limit, profileID in
                    try await store.history(matching: matching, limit: limit, profileID: profileID)
                },
                clearHistory: { profileID in
                    try await store.clearHistory(privacy: .normal, profileID: profileID)
                },
                clearHistoryInRange: { profileID, range, now, calendar in
                    try await store.clearHistory(
                        privacy: .normal,
                        profileID: profileID,
                        range: range,
                        now: now,
                        calendar: calendar
                    )
                },
                bookmarks: BookmarkOperations(
                    list: { profileID in
                        try await store.bookmarks(profileID: profileID)
                    },
                    add: { url, title, profileID in
                        try await store.addBookmark(url: url, title: title, privacy: .normal, profileID: profileID)
                    },
                    rename: { id, title, profileID in
                        try await store.renameBookmark(id: id, title: title, privacy: .normal, profileID: profileID)
                    },
                    remove: { id, profileID in
                        try await store.removeBookmark(id: id, privacy: .normal, profileID: profileID)
                    },
                    reorder: { ids, profileID in
                        try await store.reorderBookmarks(ids: ids, privacy: .normal, profileID: profileID)
                    }
                ),
                readingList: ReadingListOperations(
                    list: { profileID in
                        try await store.readingList(profileID: profileID)
                    },
                    add: { url, title, summary, thumbnail, profileID in
                        try await store.addToReadingList(
                            url: url,
                            title: title,
                            summary: summary,
                            thumbnail: thumbnail,
                            privacy: .normal,
                            profileID: profileID
                        )
                    },
                    setRead: { id, isRead, profileID in
                        try await store.setReadingListRead(id: id, isRead: isRead, privacy: .normal, profileID: profileID)
                    },
                    remove: { id, profileID in
                        try await store.removeReadingList(id: id, privacy: .normal, profileID: profileID)
                    }
                ),
                siteShields: store.siteShields,
                siteDarkMode: store.siteDarkMode,
                mediaCapture: store.mediaCapture,
                certificateExceptions: store.certificateExceptions,
                databaseQueue: store.databaseQueue,
                downloads: DownloadOperations(
                    list: {
                        try await store.downloads()
                    },
                    record: { record in
                        try await store.recordDownload(record, privacy: .normal)
                    },
                    remove: { id in
                        try await store.removeDownload(id: id, privacy: .normal)
                    }
                ),
                recordVisitInProfile: { url, title, date, profileID in
                    try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID)
                },
                recordVisitWithContext: { url, title, date, profileID, context in
                    try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID,
                                                kind: context.kind, pick: context.pick)
                },
                updateTitleInProfile: { url, title, profileID in
                    try await store.updateHistoryTitle(url: url, title: title, privacy: .normal, profileID: profileID)
                },
                historyInProfile: { matching, limit, profileID in
                    try await store.history(matching: matching, limit: limit, profileID: profileID)
                },
                commandBarHistory: { matching, limit, profileID in
                    try await store.commandBarHistory(matching: matching, limit: limit, profileID: profileID)
                },
                frequentHistory: { limit, profileID in
                    try await store.frequentHistory(limit: limit, profileID: profileID)
                },
                historyTitles: { urls, profileID in
                    try await store.historyTitles(for: urls, profileID: profileID)
                },
                profiles: ProfileMutations(
                    createProfile: { name, symbol, color in
                        try await store.createProfile(name: name, symbol: symbol, color: color)
                    },
                    renameProfile: { id, name in
                        try await store.renameProfile(id: id, name: name)
                    },
                    setProfileAppearance: { id, symbol, color in
                        try await store.setProfileAppearance(id: id, symbol: symbol, color: color)
                    },
                    deleteProfile: { id in
                        try await store.deleteProfile(id: id)
                    },
                    createTabGroup: { name, profileID in
                        try await store.createTabGroup(name: name, profileID: profileID)
                    },
                    renameTabGroup: { id, name, profileID in
                        try await store.renameTabGroup(id: id, name: name, profileID: profileID)
                    },
                    deleteTabGroup: { id, profileID in
                        try await store.deleteTabGroup(id: id, profileID: profileID)
                    },
                    setSpaceAppearance: { groupID, symbol, color in
                        try await store.setSpaceAppearance(groupID: groupID, symbol: symbol, color: color)
                    },
                    reloadCatalog: {
                        try await LibrarySpaceCatalog.load(from: store)
                    }
                )
            )
        })
    }

    func saveDownload(_ record: BrowserLibraryStore.DownloadRecord) async throws {
        guard isAvailable, let recordDownload = operations?.downloads?.record else { throw Failure.unavailable }
        try await recordDownload(record)
    }

    func savedDownloads() async throws -> [BrowserLibraryStore.DownloadRecord] {
        guard isAvailable, let list = operations?.downloads?.list else { throw Failure.unavailable }
        return try await list()
    }

    func deleteDownload(id: UUID) async throws {
        guard isAvailable, let remove = operations?.downloads?.remove else { throw Failure.unavailable }
        try await remove(id)
    }

    func profiles() async throws -> [BrowserProfile] {
        guard isAvailable, let store = openedStore?.store else { throw Failure.unavailable }
        return try await store.profiles()
    }

    /// Writes an import off the history queue. Refreshes open History and Bookmarks windows.
    func importFromBrowser(
        _ batch: ImportBatch,
        into profileID: UUID,
        kinds: BrowserImportKinds,
        rejections: [BrowserImportRejection]
    ) async throws -> BrowserImportCounts {
        guard !isSuspended else { throw Failure.suspended }
        guard isAvailable, let store = openedStore?.store else { throw Failure.unavailable }
        let counts = try await store.importBatch(batch, into: profileID, kinds: kinds, rejections: rejections)
        revision &+= 1
        bookmarkRevision &+= 1
        return counts
    }

    init(
        loadSpaceLibrary: (@MainActor () async throws -> any SpaceLibraryCatalog)? = nil,
        open: @escaping @MainActor () async throws -> Operations
    ) {
        self.openLibrary = open
        self.openedStore = nil
        self.loadSpaceLibrary = loadSpaceLibrary
    }

    /// File-backed open. `OpenedStore` stays private, so this init is private too.
    private init(
        openedStore: OpenedStore,
        open: @escaping @MainActor () async throws -> Operations
    ) {
        self.openLibrary = open
        self.openedStore = openedStore
        self.loadSpaceLibrary = nil
    }

    /// Coalesced open. Failure leaves the library unavailable and does not replace the file.
    func start() async {
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { @MainActor in
            await self.load()
        }
        startTask = task
        await task.value
    }

    /// First free "Space N" in `profileID`, written through the open store. Names follow the iOS
    /// rule: trimmed, 1...60 characters, unique in the profile without regard to case.
    @discardableResult
    func createNextSpace(in profileID: UUID) async throws -> BrowserTabGroup {
        guard isAvailable, !isSuspended else { throw isSuspended ? Failure.suspended : Failure.unavailable }
        guard isSpaceCatalogReady, let store = openedStore?.store else { throw Failure.unavailable }
        let existing = spaceLibrary.tabGroups(profileID: profileID).map(\.name)
        let group = try await store.createTabGroup(name: Self.nextSpaceName(avoiding: existing), profileID: profileID)
        do {
            spaceLibrary = try await LibrarySpaceCatalog.load(from: store)
        } catch {
            try? await store.deleteTabGroup(id: group.id, profileID: profileID)
            throw error
        }
        return group
    }

    /// Writes the tab-group row and the Mac-only appearance row. Nothing else.
    @discardableResult
    func createSpace(name: String, profileID: UUID, symbol: String, color: String) async throws -> BrowserTabGroup {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        let group = try await profiles.createTabGroup(name, profileID)
        do {
            try await profiles.setSpaceAppearance(group.id, symbol, color)
            spaceLibrary = try await profiles.reloadCatalog()
        } catch {
            try? await profiles.deleteTabGroup(group.id, profileID)
            if let catalog = try? await profiles.reloadCatalog() {
                spaceLibrary = catalog
            }
            throw error
        }
        return group
    }

    @discardableResult
    func renameSpace(id: UUID, profileID: UUID, to name: String) async throws -> BrowserTabGroup {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        let group = try await profiles.renameTabGroup(id, name, profileID)
        if let catalog = try? await profiles.reloadCatalog() {
            spaceLibrary = catalog
        }
        return group
    }

    func setSpaceAppearance(groupID: UUID, symbol: String, color: String) async throws {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        try await profiles.setSpaceAppearance(groupID, symbol, color)
        if let catalog = try? await profiles.reloadCatalog() {
            spaceLibrary = catalog
        }
    }

    func deleteSpace(id: UUID, profileID: UUID) async throws {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        try await profiles.deleteTabGroup(id, profileID)
        if let catalog = try? await profiles.reloadCatalog() {
            spaceLibrary = catalog
        }
    }

    @discardableResult
    func createProfile(name: String, symbol: String, color: String) async throws -> BrowserProfile {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        let profile = try await profiles.createProfile(name, symbol, color)
        if let catalog = try? await profiles.reloadCatalog() {
            spaceLibrary = catalog
        }
        return profile
    }

    @discardableResult
    func renameProfile(id: UUID, to name: String) async throws -> BrowserProfile {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        let profile = try await profiles.renameProfile(id, name)
        if let catalog = try? await profiles.reloadCatalog() {
            spaceLibrary = catalog
        }
        return profile
    }

    @discardableResult
    func setProfileAppearance(id: UUID, symbol: String, color: String) async throws -> BrowserProfile {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        let profile = try await profiles.setProfileAppearance(id, symbol, color)
        if let catalog = try? await profiles.reloadCatalog() {
            spaceLibrary = catalog
        }
        return profile
    }

    func deleteProfile(id: UUID) async throws {
        try requireWritable()
        guard let profiles = operations?.profiles else { throw Failure.unavailable }
        try await profiles.deleteProfile(id)
        if let catalog = try? await profiles.reloadCatalog() {
            spaceLibrary = catalog
        }
    }

    /// Confirms a profile row delete can be written. Does not write.
    func validateWritable() throws {
        try requireWritable()
    }

    private func requireWritable() throws {
        guard isAvailable, !isSuspended else { throw isSuspended ? Failure.suspended : Failure.unavailable }
        guard isSpaceCatalogReady else { throw Failure.unavailable }
    }

    /// Removes a space this controller just created. Used when New Window rolls the insert back.
    func deleteCreatedSpace(id: UUID, profileID: UUID) async {
        guard let store = openedStore?.store else { return }
        try? await store.deleteTabGroup(id: id, profileID: profileID)
        if let catalog = try? await LibrarySpaceCatalog.load(from: store) {
            spaceLibrary = catalog
        }
    }

    // MARK: Import From Browser

    /// The library half of an import, in one transaction. Reloads the space catalog so the new
    /// sessions are known, and refreshes open History and Reading List windows.
    func beginBrowserImport(_ request: BrowserImportLibraryWrite) async throws -> BrowserImportLibraryResult {
        try requireWritable()
        guard let store = openedStore?.store else { throw Failure.unavailable }
        let result = try await store.beginBrowserImport(request)
        if let catalog = try? await LibrarySpaceCatalog.load(from: store) { spaceLibrary = catalog }
        revision &+= 1
        readingListRevision &+= 1
        if result.bookmarksAdded > 0 { bookmarkRevision &+= 1 }
        return result
    }

    /// For the review: how many of the profile's own history pages the import would push out.
    func historyPushedOut(by visits: [ImportedHistoryVisit], profileID: UUID) async -> Int {
        guard isAvailable, let store = openedStore?.store else { return 0 }
        return (try? await store.historyPushedOut(by: visits, profileID: profileID)) ?? 0
    }

    func setBrowserImportState(_ id: UUID, _ state: BrowserImportRecord.State) async throws {
        guard let store = openedStore?.store else { throw Failure.unavailable }
        try await store.setBrowserImportState(id, state)
    }

    func browserImportRecords(profileID: UUID? = nil) async throws -> [BrowserImportRecord] {
        guard isAvailable, let store = openedStore?.store else { throw Failure.unavailable }
        return try await store.browserImportRecords(profileID: profileID)
    }

    /// Removes the import's Reading List items, its bookmarks and the given (empty) sessions' rows.
    @discardableResult
    func removeBrowserImportLibrary(_ recordID: UUID, sessionIDs: [UUID]) async throws -> BrowserLibraryStore.BrowserImportLibraryRemoval {
        guard !isSuspended else { throw Failure.suspended }
        guard isAvailable, let store = openedStore?.store else { throw Failure.unavailable }
        let removed = try await store.removeBrowserImportLibrary(recordID, sessionIDs: sessionIDs)
        if let catalog = try? await LibrarySpaceCatalog.load(from: store) { spaceLibrary = catalog }
        readingListRevision &+= 1
        if removed.bookmarks > 0 { bookmarkRevision &+= 1 }
        return removed
    }

    /// Lowest positive N whose "Space N" is not already a name in the profile.
    static func nextSpaceName(avoiding existing: [String]) -> String {
        var number = 1
        while number < 10_000 {
            let candidate = "Session \(number)"
            let taken = existing.contains { name in
                name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .localizedCaseInsensitiveCompare(candidate) == .orderedSame
            }
            if !taken { return candidate }
            number += 1
        }
        return "Session \(number)"
    }

    /// Title matching tolerates fragment changes and the trailing slash used by redirects.
    /// Storage still uses the original committed URL so an update reaches the exact visit row.
    /// This also widens `urlOwners` collisions: `/a` and `/a#x` share an owner within a profile.
    nonisolated static func historyURLKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        parts.fragment = nil
        var path = parts.percentEncodedPath
        if path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path
        return parts.string ?? url.absoluteString
    }

    func recordCommitted(
        sessionID: UUID,
        navigationID: UUID,
        url: URL,
        date: Date,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID,
        context: BrowserLibraryStore.HistoryVisitContext = .init()
    ) {
        guard privacy == .normal else { return }
        guard isAvailable, !isSuspended else { return }
        var trace = sessions[sessionID] ?? SessionTrace()
        if trace.navigationID == navigationID || trace.lastAdmitted == navigationID {
            return
        }
        let key = Self.historyURLKey(url)
        let page = PageKey(profileID: profileID, url: key)
        if let previous = trace.urlKey {
            let oldPage = PageKey(profileID: trace.profileID, url: previous)
            if oldPage != page, urlOwners[oldPage]?.sessionID == sessionID {
                urlOwners.removeValue(forKey: oldPage)
            }
        }
        trace.lastAdmitted = navigationID
        trace.navigationID = navigationID
        trace.urlKey = key
        trace.visitURL = url
        trace.epoch = historyEpoch
        trace.profileID = profileID
        sessions[sessionID] = trace
        urlOwners[page] = Owner(sessionID: sessionID, navigationID: navigationID, epoch: historyEpoch, profileID: profileID)
        enqueue(.visit(url, url.host ?? "", date, profileID, context))
    }

    func updateTitle(
        sessionID: UUID,
        navigationID: UUID,
        url: URL,
        title: String,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) {
        guard privacy == .normal else { return }
        guard isAvailable, !isSuspended else { return }
        let key = Self.historyURLKey(url)
        let page = PageKey(profileID: profileID, url: key)
        guard let trace = sessions[sessionID],
              trace.profileID == profileID,
              trace.epoch == historyEpoch,
              trace.navigationID == navigationID,
              trace.urlKey == key,
              let visitURL = trace.visitURL,
              let owner = urlOwners[page],
              owner.profileID == profileID,
              owner.epoch == historyEpoch,
              owner.sessionID == sessionID,
              owner.navigationID == navigationID
        else { return }
        enqueue(.title(visitURL, title, profileID))
    }

    /// Drops future title admission for the session. Accepted writes stay queued.
    func forgetSession(_ sessionID: UUID) {
        guard let trace = sessions.removeValue(forKey: sessionID) else { return }
        if let key = trace.urlKey {
            let page = PageKey(profileID: trace.profileID, url: key)
            if urlOwners[page]?.sessionID == sessionID {
                urlOwners.removeValue(forKey: page)
            }
        }
    }

    /// Newest visits in one profile. Waits until writes admitted before this call have landed.
    func history(
        matching: String,
        limit: Int,
        profileID: UUID = BrowserProfile.personalID
    ) async throws -> [BrowserLibraryStore.HistoryEntry] {
        guard isAvailable, let operations else { throw Failure.unavailable }
        let generation = queryGeneration
        let barrier = queue.last?.id ?? active?.id ?? 0
        try await waitForBarrier(barrier)
        let rows: [BrowserLibraryStore.HistoryEntry]
        if let historyInProfile = operations.historyInProfile {
            rows = try await historyInProfile(matching, limit, profileID)
        } else {
            rows = try await operations.history(matching, limit, profileID)
        }
        guard generation == queryGeneration else { throw Failure.staleQuery }
        return rows
    }

    /// Command-bar matches. Host-prefix rows sort ahead of title rows before the fetch limit.
    /// Doubles without `commandBarHistory` keep the recency query.
    func commandBarHistory(
        matching: String,
        limit: Int,
        profileID: UUID = BrowserProfile.personalID
    ) async throws -> [BrowserLibraryStore.HistoryEntry] {
        guard isAvailable, let operations else { throw Failure.unavailable }
        let generation = queryGeneration
        let barrier = queue.last?.id ?? active?.id ?? 0
        try await waitForBarrier(barrier)
        let rows: [BrowserLibraryStore.HistoryEntry]
        if let commandBarHistory = operations.commandBarHistory {
            rows = try await commandBarHistory(matching, limit, profileID)
        } else if let historyInProfile = operations.historyInProfile {
            rows = try await historyInProfile(matching, limit, profileID)
        } else {
            rows = try await operations.history(matching, limit, profileID)
        }
        guard generation == queryGeneration else { throw Failure.staleQuery }
        return rows
    }

    /// Last known titles for restored, unloaded tabs. Empty when the library can't answer.
    func historyTitles(for urls: [URL], profileID: UUID) async -> [URL: String] {
        guard isAvailable, let operations, let fetch = operations.historyTitles, !urls.isEmpty else { return [:] }
        guard (try? await waitForBarrier(queue.last?.id ?? active?.id ?? 0)) != nil else { return [:] }
        return (try? await fetch(urls, profileID)) ?? [:]
    }

    func frequentHistory(limit: Int, profileID: UUID) async throws -> [BrowserLibraryStore.HistoryEntry] {
        guard isAvailable, let operations else { throw Failure.unavailable }
        let generation = queryGeneration
        try await waitForBarrier(queue.last?.id ?? active?.id ?? 0)
        let rows = try await operations.frequentHistory?(limit, profileID) ?? []
        guard generation == queryGeneration else { throw Failure.staleQuery }
        return rows
    }

    func bookmarks(profileID: UUID = BrowserProfile.personalID) async throws -> [BrowserLibraryStore.Bookmark] {
        guard isAvailable, let bookmarks = operations?.bookmarks else { throw Failure.unavailable }
        let generation = bookmarkGeneration
        let barrier = queue.last?.id ?? active?.id ?? 0
        try await waitForBarrier(barrier)
        let rows = try await bookmarks.list(profileID)
        guard generation == bookmarkGeneration else { throw Failure.staleQuery }
        return rows
    }

    func beginAddBookmark(
        url: URL,
        title: String,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Task<BrowserLibraryStore.Bookmark, Error> {
        try rejectPrivate(privacy)
        let gate = Gate<BrowserLibraryStore.Bookmark>()
        try enqueueBookmark { .addBookmark(url, title, profileID, gate) }
        return Task { @MainActor in
            try await gate.wait()
        }
    }

    func beginRenameBookmark(
        id: UUID,
        title: String,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Task<BrowserLibraryStore.Bookmark, Error> {
        try rejectPrivate(privacy)
        let gate = Gate<BrowserLibraryStore.Bookmark>()
        try enqueueBookmark { .renameBookmark(id, title, profileID, gate) }
        return Task { @MainActor in
            try await gate.wait()
        }
    }

    func beginRemoveBookmark(
        id: UUID,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Task<Void, Error> {
        try rejectPrivate(privacy)
        let gate = Gate<Void>()
        try enqueueBookmark { .removeBookmark(id, profileID, gate) }
        return Task { @MainActor in
            try await gate.wait()
        }
    }

    func beginReorderBookmarks(
        ids: [UUID],
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Task<Void, Error> {
        try rejectPrivate(privacy)
        let gate = Gate<Void>()
        try enqueueBookmark { .reorderBookmarks(ids, profileID, gate) }
        return Task { @MainActor in
            try await gate.wait()
        }
    }

    func addBookmark(
        url: URL,
        title: String,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) async throws -> BrowserLibraryStore.Bookmark {
        try await beginAddBookmark(url: url, title: title, privacy: privacy, profileID: profileID).value
    }

    func renameBookmark(
        id: UUID,
        title: String,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) async throws -> BrowserLibraryStore.Bookmark {
        try await beginRenameBookmark(id: id, title: title, privacy: privacy, profileID: profileID).value
    }

    func removeBookmark(
        id: UUID,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) async throws {
        try await beginRemoveBookmark(id: id, privacy: privacy, profileID: profileID).value
    }

    func reorderBookmarks(
        ids: [UUID],
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) async throws {
        try await beginReorderBookmarks(ids: ids, privacy: privacy, profileID: profileID).value
    }

    /// Newest first. Waits for queued Reading List writes, like `bookmarks(profileID:)`.
    func readingList(profileID: UUID = BrowserProfile.personalID) async throws -> [BrowserReadingListEntry] {
        guard isAvailable, let readingList = operations?.readingList else { throw Failure.unavailable }
        let generation = readingListGenerationQuery
        let barrier = queue.last?.id ?? active?.id ?? 0
        try await waitForBarrier(barrier)
        let rows = try await readingList.list(profileID)
        guard generation == readingListGenerationQuery else { throw Failure.staleQuery }
        return rows
    }

    /// A second add of the same `(profileID, url)` updates title and summary, like iOS.
    func beginAddToReadingList(
        url: URL,
        title: String,
        summary: String = "",
        thumbnail: Data? = nil,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Task<BrowserReadingListEntry, Error> {
        try rejectPrivate(privacy)
        let gate = Gate<BrowserReadingListEntry>()
        try enqueueReadingList { .addToReadingList(url, title, summary, thumbnail, profileID, gate) }
        return Task { @MainActor in
            try await gate.wait()
        }
    }

    func beginSetReadingListRead(
        id: UUID,
        isRead: Bool,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Task<Void, Error> {
        try rejectPrivate(privacy)
        let gate = Gate<Void>()
        try enqueueReadingList { .setReadingListRead(id, isRead, profileID, gate) }
        return Task { @MainActor in
            try await gate.wait()
        }
    }

    func beginRemoveReadingList(
        id: UUID,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Task<Void, Error> {
        try rejectPrivate(privacy)
        let gate = Gate<Void>()
        try enqueueReadingList { .removeReadingList(id, profileID, gate) }
        return Task { @MainActor in
            try await gate.wait()
        }
    }

    func addToReadingList(
        url: URL,
        title: String,
        summary: String = "",
        thumbnail: Data? = nil,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) async throws -> BrowserReadingListEntry {
        try await beginAddToReadingList(
            url: url,
            title: title,
            summary: summary,
            thumbnail: thumbnail,
            privacy: privacy,
            profileID: profileID
        ).value
    }

    func setReadingListRead(
        id: UUID,
        isRead: Bool,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) async throws {
        try await beginSetReadingListRead(id: id, isRead: isRead, privacy: privacy, profileID: profileID).value
    }

    func removeReadingList(
        id: UUID,
        privacy: BrowsingMode,
        profileID: UUID = BrowserProfile.personalID
    ) async throws {
        try await beginRemoveReadingList(id: id, privacy: privacy, profileID: profileID).value
    }

    /// Purges per-tab back/forward state before any history clear. That state is
    /// opaque WebKit data and can't be filtered by range, so every range purges it.
    var onWillClearHistory: (@MainActor (UUID) async throws -> Void)?

    func clearHistory(
        profileID: UUID = BrowserProfile.personalID,
        range: BrowserLibraryStore.HistoryClearRange = .all,
        now: Date = Date(),
        calendar: Calendar = .current
    ) async throws {
        guard isAvailable else { throw Failure.unavailable }
        guard !isSuspended else { throw Failure.suspended }
        queryGeneration &+= 1
        let cutoff = range.cutoff(now: now, calendar: calendar)
        // A full clear drops pending titles for this profile. A ranged clear keeps them:
        // a title update does not insert a row, and surviving visits can still be renamed.
        if range == .all {
            invalidateTokens(profileID: profileID)
        }
        queue.removeAll { job in
            switch job.kind {
            case .visit(_, _, let date, let jobProfileID, _):
                guard jobProfileID == profileID else { return false }
                guard let cutoff else { return true }
                return date >= cutoff
            case .title(_, _, let jobProfileID):
                return range == .all && jobProfileID == profileID
            case .clear, .addBookmark, .renameBookmark, .removeBookmark, .reorderBookmarks,
                 .addToReadingList, .setReadingListRead, .removeReadingList:
                return false
            }
        }
        if let failedJobID, !queue.contains(where: { $0.id == failedJobID }) {
            blockedError = nil
            self.failedJobID = nil
        }
        let job = makeJob(.clear(profileID, range, now, calendar))
        queue.append(job)
        if let blockedError {
            job.gate.finish(.failure(blockedError))
        } else {
            kick()
        }
        try await job.gate.wait()
    }

    func suspend() {
        isSuspended = true
    }

    func suspendAndDrain() async throws {
        suspend()
        try await drain()
    }

    /// Unfreezes admission. Does not replay failed work.
    func resume() {
        isSuspended = false
    }

    func retry() async throws {
        try await drain()
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let opened = try await openLibrary()
            operations = opened
            siteShieldStore = opened.siteShields
            siteDarkModeStore = opened.siteDarkMode
            mediaCaptureStore = opened.mediaCapture
            certificateExceptionStore = opened.certificateExceptions
            // On every open, a retry included, and before any tab is restored: a remembered
            // site must not warn again. Not in the test host, whose tests install their own.
            if !TestHostIsolation.isXCTestHost, let certificates = opened.certificateExceptions {
                CertificateExceptions.install(certificates)
            }
            databaseQueue = opened.databaseQueue
            do {
                if let loadSpaceLibrary {
                    spaceLibrary = try await loadSpaceLibrary()
                } else if let store = openedStore?.store {
                    spaceLibrary = try await LibrarySpaceCatalog.load(from: store)
                }
                isSpaceCatalogReady = true
            } catch {
                // The read threw. Leave whatever catalog was already published, and do not
                // pretend Personal-only was confirmed.
                isSpaceCatalogReady = false
            }
            isAvailable = true
        } catch {
            operations = nil
            siteShieldStore = nil
            siteDarkModeStore = nil
            mediaCaptureStore = nil
            certificateExceptionStore = nil
            databaseQueue = nil
            isSpaceCatalogReady = false
            isAvailable = false
            errorMessage = "History is unavailable."
        }
    }

    /// Invalidates pending title matching for `profileID` only. Other profiles keep their
    /// epoch, so a scoped clear does not drop their queued titles.
    private func invalidateTokens(profileID: UUID) {
        urlOwners = urlOwners.filter { $0.key.profileID != profileID }
        for sessionID in sessions.keys {
            guard var trace = sessions[sessionID], trace.profileID == profileID else { continue }
            trace.navigationID = nil
            trace.urlKey = nil
            trace.visitURL = nil
            trace.epoch = historyEpoch &- 1
            sessions[sessionID] = trace
        }
    }

    private func enqueue(_ kind: Job.Kind) {
        queue.append(makeJob(kind))
        if blockedError == nil {
            kick()
        }
    }

    private func makeJob(_ kind: Job.Kind) -> Job {
        let job = Job(id: nextJobID, kind: kind)
        nextJobID &+= 1
        return job
    }

    private func waitForBarrier(_ barrier: UInt64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if !hasOutstanding(atOrBefore: barrier) {
                continuation.resume()
                return
            }
            if let blockedError {
                continuation.resume(throwing: blockedError)
                return
            }
            queryWaiters.append(QueryWait(barrier: barrier, continuation: continuation))
        }
    }

    private func drain() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if queue.isEmpty, active == nil, blockedError == nil {
                continuation.resume()
                return
            }
            drainWaiters.append(continuation)
            // Arm before the worker guard. A failing worker resumes these waiters
            // before it clears `worker`, so a re-entered retry must be visible after that.
            if blockedError != nil && !retryInFlight {
                retryArmed = true
            }
            guard worker == nil else { return }
            kick()
        }
    }

    private func kick() {
        guard worker == nil else { return }
        if blockedError != nil && !retryArmed {
            return
        }
        let allowRetry = retryArmed
        retryArmed = false
        if queue.isEmpty && active == nil {
            resumeDrains(with: nil)
            return
        }
        retryInFlight = allowRetry
        worker = Task { @MainActor in
            await self.runWorker(allowBlockedRetry: allowRetry)
            self.worker = nil
            if self.blockedError == nil || self.retryArmed {
                self.kick()
            }
        }
    }

    private func runWorker(allowBlockedRetry: Bool) async {
        if blockedError != nil && !allowBlockedRetry {
            return
        }
        while !queue.isEmpty {
            let job = queue.removeFirst()
            active = job
            do {
                let outcome = try await perform(job)
                active = nil
                if failedJobID == job.id {
                    failedJobID = nil
                    blockedError = nil
                }
                switch outcome {
                case .history:
                    revision &+= 1
                    errorMessage = nil
                    job.gate.finish(.success(()))
                case .bookmark(let stored, let gate):
                    bookmarkRevision &+= 1
                    gate.finish(.success(stored))
                case .bookmarkDone(let gate):
                    bookmarkRevision &+= 1
                    gate.finish(.success(()))
                case .readingList(let stored, let gate):
                    readingListRevision &+= 1
                    gate.finish(.success(stored))
                case .readingListDone(let gate):
                    readingListRevision &+= 1
                    gate.finish(.success(()))
                }
                releaseQueries()
            } catch {
                active = nil
                if isNonBlockingMutation(job.kind) {
                    failMutation(job, error)
                    releaseQueries()
                    resumeDrains(with: error)
                    continue
                }
                if isRejectedPageInput(error, kind: job.kind) {
                    if failedJobID == job.id {
                        failedJobID = nil
                        blockedError = nil
                    }
                    errorMessage = "Couldn't save that page."
                    job.gate.finish(.success(()))
                    releaseQueries()
                    continue
                }
                queue.insert(job, at: 0)
                blockedError = error
                failedJobID = job.id
                errorMessage = "Couldn't update history."
                var retained: [Job] = []
                for waiting in queue {
                    if isNonBlockingMutation(waiting.kind) {
                        failMutation(waiting, error)
                    } else {
                        waiting.gate.finish(.failure(error))
                        retained.append(waiting)
                    }
                }
                queue = retained
                failQueries(error)
                retryInFlight = false
                resumeDrains(with: error)
                return
            }
        }
        blockedError = nil
        failedJobID = nil
        retryInFlight = false
        resumeDrains(with: nil)
    }

    /// Visit/title validation failures are bad page input. Drop them.
    /// Read, write, permission, and clear failures stay blocking.
    private func isRejectedPageInput(_ error: Error, kind: Job.Kind) -> Bool {
        switch kind {
        case .clear, .addBookmark, .renameBookmark, .removeBookmark, .reorderBookmarks,
             .addToReadingList, .setReadingListRead, .removeReadingList:
            return false
        case .visit, .title:
            break
        }
        guard let libraryError = error as? BrowserLibraryStore.LibraryError else { return false }
        switch libraryError {
        case .invalidURL, .invalidTitle, .invalidTimestamp:
            return true
        case .openFailed, .readFailed, .writeFailed, .invalidQuery, .invalidLimit,
             .privateBrowsingRejected, .bookmarkMissing, .invalidPermutation,
             .personalProfileUndeletable, .profileMissing, .invalidProfileName, .invalidProfileAppearance,
             .readingListMissing, .tabGroupMissing, .invalidHost:
            return false
        }
    }

    private func rejectPrivate(_ privacy: BrowsingMode) throws {
        guard privacy == .normal else {
            throw BrowserLibraryStore.LibraryError.privateBrowsingRejected
        }
    }

    /// Privacy is already rejected. The job closure runs only after the other guards.
    private func enqueueBookmark(_ make: () -> Job.Kind) throws {
        guard isAvailable, operations?.bookmarks != nil else { throw Failure.unavailable }
        guard !isSuspended else { throw Failure.suspended }
        if let blockedError {
            throw blockedError
        }
        bookmarkGeneration &+= 1
        queue.append(makeJob(make()))
        kick()
    }

    /// Like `enqueueBookmark`: a failed read stays non-blocking for the history queue.
    private func enqueueReadingList(_ make: () -> Job.Kind) throws {
        guard isAvailable, operations?.readingList != nil else { throw Failure.unavailable }
        guard !isSuspended else { throw Failure.suspended }
        if let blockedError {
            throw blockedError
        }
        readingListGenerationQuery &+= 1
        queue.append(makeJob(make()))
        kick()
    }

    private enum Outcome {
        case history
        case bookmark(BrowserLibraryStore.Bookmark, Gate<BrowserLibraryStore.Bookmark>)
        case bookmarkDone(Gate<Void>)
        case readingList(BrowserReadingListEntry, Gate<BrowserReadingListEntry>)
        case readingListDone(Gate<Void>)
    }

    private func perform(_ job: Job) async throws -> Outcome {
        guard let operations else { throw Failure.unavailable }
        switch job.kind {
        case .visit(let url, let title, let date, let profileID, let context):
            if let record = operations.recordVisitWithContext {
                try await record(url, title, date, profileID, context)
            } else if let record = operations.recordVisitInProfile {
                try await record(url, title, date, profileID)
            } else {
                try await operations.recordVisit(url, title, date, profileID)
            }
            return .history
        case .title(let url, let title, let profileID):
            if let update = operations.updateTitleInProfile {
                try await update(url, title, profileID)
            } else {
                try await operations.updateTitle(url, title, profileID)
            }
            return .history
        case .clear(let profileID, let range, let now, let calendar):
            try await onWillClearHistory?(profileID)
            if let clearInRange = operations.clearHistoryInRange {
                try await clearInRange(profileID, range, now, calendar)
            } else if range == .all {
                try await operations.clearHistory(profileID)
            } else {
                throw Failure.unavailable
            }
            return .history
        case .addBookmark(let url, let title, let profileID, let gate):
            guard let bookmarks = operations.bookmarks else { throw Failure.unavailable }
            return .bookmark(try await bookmarks.add(url, title, profileID), gate)
        case .renameBookmark(let id, let title, let profileID, let gate):
            guard let bookmarks = operations.bookmarks else { throw Failure.unavailable }
            return .bookmark(try await bookmarks.rename(id, title, profileID), gate)
        case .removeBookmark(let id, let profileID, let gate):
            guard let bookmarks = operations.bookmarks else { throw Failure.unavailable }
            try await bookmarks.remove(id, profileID)
            return .bookmarkDone(gate)
        case .reorderBookmarks(let ids, let profileID, let gate):
            guard let bookmarks = operations.bookmarks else { throw Failure.unavailable }
            try await bookmarks.reorder(ids, profileID)
            return .bookmarkDone(gate)
        case .addToReadingList(let url, let title, let summary, let thumbnail, let profileID, let gate):
            guard let readingList = operations.readingList else { throw Failure.unavailable }
            return .readingList(try await readingList.add(url, title, summary, thumbnail, profileID), gate)
        case .setReadingListRead(let id, let isRead, let profileID, let gate):
            guard let readingList = operations.readingList else { throw Failure.unavailable }
            try await readingList.setRead(id, isRead, profileID)
            return .readingListDone(gate)
        case .removeReadingList(let id, let profileID, let gate):
            guard let readingList = operations.readingList else { throw Failure.unavailable }
            try await readingList.remove(id, profileID)
            return .readingListDone(gate)
        }
    }

    /// Bookmark and Reading List writes carry their own gates; a failure never blocks
    /// ordered history work behind them.
    private func isNonBlockingMutation(_ kind: Job.Kind) -> Bool {
        switch kind {
        case .addBookmark, .renameBookmark, .removeBookmark, .reorderBookmarks,
             .addToReadingList, .setReadingListRead, .removeReadingList:
            return true
        case .visit, .title, .clear:
            return false
        }
    }

    private func failMutation(_ job: Job, _ error: Error) {
        switch job.kind {
        case .addBookmark(_, _, _, let gate):
            gate.finish(.failure(error))
        case .renameBookmark(_, _, _, let gate):
            gate.finish(.failure(error))
        case .removeBookmark(_, _, let gate):
            gate.finish(.failure(error))
        case .reorderBookmarks(_, _, let gate):
            gate.finish(.failure(error))
        case .addToReadingList(_, _, _, _, _, let gate):
            gate.finish(.failure(error))
        case .setReadingListRead(_, _, _, let gate):
            gate.finish(.failure(error))
        case .removeReadingList(_, _, let gate):
            gate.finish(.failure(error))
        case .visit, .title, .clear:
            break
        }
    }

    private func hasOutstanding(atOrBefore barrier: UInt64) -> Bool {
        if let active, active.id <= barrier { return true }
        return queue.contains { $0.id <= barrier }
    }

    private func releaseQueries() {
        var remaining: [QueryWait] = []
        for waiter in queryWaiters {
            if hasOutstanding(atOrBefore: waiter.barrier) {
                remaining.append(waiter)
            } else {
                waiter.continuation.resume()
            }
        }
        queryWaiters = remaining
    }

    private func failQueries(_ error: Error) {
        let waiters = queryWaiters
        queryWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: error)
        }
    }

    private func resumeDrains(with error: Error?) {
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume()
            }
        }
    }

    private struct SessionTrace {
        var navigationID: UUID?
        var urlKey: String?
        var visitURL: URL?
        var epoch: UInt64 = 0
        /// Profile of the recorded visit. Defaulted until the join is admitted.
        var profileID: UUID = BrowserProfile.personalID
        /// Last navigation admitted for this session. Survives Clear; removed with the session.
        var lastAdmitted: UUID?
    }

    private struct PageKey: Hashable {
        var profileID: UUID
        var url: String
    }

    private struct Owner {
        var sessionID: UUID
        var navigationID: UUID
        var epoch: UInt64
        var profileID: UUID
    }

    private struct QueryWait {
        var barrier: UInt64
        var continuation: CheckedContinuation<Void, Error>
    }

    /// Nested types do not inherit the controller's actor. Isolation keeps the
    /// finished-state check and `finish` from losing a continuation.
    @MainActor
    private final class Gate<Success: Sendable> {
        private var continuations: [CheckedContinuation<Success, Error>] = []
        private var finished: Result<Success, Error>?

        func wait() async throws -> Success {
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    self.admit(continuation)
                }
            }
        }

        private func admit(_ continuation: CheckedContinuation<Success, Error>) {
            if let finished {
                continuation.resume(with: finished)
            } else {
                continuations.append(continuation)
            }
        }

        func finish(_ result: Result<Success, Error>) {
            guard finished == nil else { return }
            finished = result
            let pending = continuations
            continuations.removeAll()
            for continuation in pending {
                continuation.resume(with: result)
            }
        }
    }

    @MainActor
    private final class Job {
        enum Kind {
            case visit(URL, String, Date, UUID, BrowserLibraryStore.HistoryVisitContext)
            case title(URL, String, UUID)
            case clear(UUID, BrowserLibraryStore.HistoryClearRange, Date, Calendar)
            case addBookmark(URL, String, UUID, Gate<BrowserLibraryStore.Bookmark>)
            case renameBookmark(UUID, String, UUID, Gate<BrowserLibraryStore.Bookmark>)
            case removeBookmark(UUID, UUID, Gate<Void>)
            case reorderBookmarks([UUID], UUID, Gate<Void>)
            case addToReadingList(URL, String, String, Data?, UUID, Gate<BrowserReadingListEntry>)
            case setReadingListRead(UUID, Bool, UUID, Gate<Void>)
            case removeReadingList(UUID, UUID, Gate<Void>)
        }

        let id: UInt64
        let kind: Kind
        let gate = Gate<Void>()

        init(id: UInt64, kind: Kind) {
            self.id = id
            self.kind = kind
        }
    }
}
