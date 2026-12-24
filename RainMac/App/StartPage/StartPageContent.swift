// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation

struct StartPageFavorite: Identifiable, Equatable, Sendable {
    var id: UUID
    var url: URL
    var title: String
    var host: String
    var monogram: String
}

struct StartPageReadingItem: Identifiable, Equatable, Sendable {
    var id: UUID
    var url: URL
    var title: String
    var host: String
    var summary: String = ""
    var thumbnail: Data? = nil
    var created: Date = .distantPast
    /// From the Mac-only extras table (D11); nil until captured.
    var words: Int? = nil

    /// 230 words a minute, rounded up.
    var minutes: Int? { words.map { max(1, Int((Double($0) / 230).rounded(.up))) } }
    var hasPreview: Bool { !summary.isEmpty || thumbnail != nil }
}

struct StartPageClosedItem: Identifiable, Equatable {
    var id: UUID
    var url: URL
    var title: String
    var host: String
    var path: String
}

struct StartPageContent: Equatable {
    var favorites: [StartPageFavorite]
    var reading: [StartPageReadingItem]
    var playlist: [PlaylistItem]

    var suggestions: [StartPageFavorite] = []
    var recentlyClosed: [StartPageClosedItem] = []

    static let empty = StartPageContent(favorites: [], reading: [], playlist: [])

    static func visible(isPrivate: Bool, content: StartPageContent) -> StartPageContent {
        isPrivate ? .empty : content
    }

    static func favorites(from bookmarks: [BrowserLibraryStore.Bookmark], limit: Int = NewTabTokens.tiles(.large)) -> [StartPageFavorite] {
        bookmarks.sorted { $0.sortOrder < $1.sortOrder }.prefix(limit).map { bookmark in
            let host = AddressResolver.hostForDisplay(bookmark.url)
            let trimmed = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = trimmed.isEmpty ? (host.isEmpty ? "Favorite" : host) : trimmed
            return StartPageFavorite(
                id: bookmark.id,
                url: bookmark.url,
                title: title,
                host: host,
                monogram: monogram(title: title, host: host)
            )
        }
    }

    static func unread(from entries: [BrowserReadingListEntry], words: [UUID: Int] = [:], limit: Int = NewTabTokens.readingItems(.large)) -> [StartPageReadingItem] {
        entries.filter { !$0.isRead }
            .sorted { $0.created > $1.created }
            .prefix(limit)
            .map { entry in
                let host = AddressResolver.hostForDisplay(entry.url)
                let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = trimmed.isEmpty ? (host.isEmpty ? entry.url.absoluteString : host) : trimmed
                return StartPageReadingItem(id: entry.id, url: entry.url, title: title, host: host,
                                            summary: entry.summary.trimmingCharacters(in: .whitespacesAndNewlines),
                                            thumbnail: entry.thumbnail, created: entry.created, words: words[entry.id])
            }
    }

    /// History visited twice or more, one item per site, without Favorites (D6).
    static func frequentlyVisited(from history: [BrowserLibraryStore.HistoryEntry], favorites: Set<URL>,
                                  limit: Int = NewTabTokens.tiles(.large)) -> [StartPageFavorite] {
        var sites = Set<String>()
        var items: [StartPageFavorite] = []
        for entry in history where entry.visitCount >= 2 && !favorites.contains(entry.url) {
            let host = AddressResolver.hostForDisplay(entry.url)
            let site = host.isEmpty ? entry.url.absoluteString : host.lowercased()
            guard sites.insert(site).inserted else { continue }
            let title = entry.title.isEmpty ? host : entry.title
            items.append(StartPageFavorite(id: entry.id, url: entry.url, title: title, host: host,
                                           monogram: monogram(title: entry.title, host: host)))
            if items.count == limit { break }
        }
        return items
    }

    /// A living origin belongs to that profile. NULL and a confirmed-deleted origin belong to Personal.
    /// A failed lookup belongs to nobody: it is not deletion, so it does not fall back to Personal.
    /// Checked before ranking and before the shelf cap, and again when a row plays.
    static func owns(
        _ item: PlaylistItem,
        profileID: UUID,
        profilePresence: (UUID) throws -> PlaylistProfilePresence
    ) -> Bool {
        guard let origin = item.browserProfileID else {
            return profileID == BrowserProfile.personalID
        }
        let presence: PlaylistProfilePresence
        do {
            presence = try profilePresence(origin)
        } catch {
            presence = .unknown
        }
        switch presence {
        case .exists:
            return origin == profileID
        case .confirmedAbsent:
            return profileID == BrowserProfile.personalID
        case .unknown:
            return false
        }
    }

    /// Most recently added or played, newest activity first. Duplicates collapse to one row.
    /// Items from another living profile are dropped before the cap, so they cannot crowd this shelf out.
    /// An unknown origin is dropped from every shelf, including Personal.
    static func playlist(
        recentlyPlayed: [PlaylistItem],
        added: [PlaylistItem],
        profileID: UUID,
        profilePresence: (UUID) throws -> PlaylistProfilePresence,
        limit: Int = NewTabTokens.shelfItems(.large)
    ) -> [PlaylistItem] {
        var best: [UUID: PlaylistItem] = [:]
        for item in recentlyPlayed + added where owns(item, profileID: profileID, profilePresence: profilePresence) {
            if let existing = best[item.id], activity(existing) >= activity(item) { continue }
            best[item.id] = item
        }
        return best.values.sorted { lhs, rhs in
            let left = activity(lhs)
            let right = activity(rhs)
            if left != right { return left > right }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }.prefix(limit).map { $0 }
    }

    static func make(
        bookmarks: [BrowserLibraryStore.Bookmark],
        reading: [BrowserReadingListEntry],
        words: [UUID: Int] = [:],
        recentlyPlayed: [PlaylistItem],
        added: [PlaylistItem],
        profileID: UUID,
        profilePresence: (UUID) throws -> PlaylistProfilePresence
    ) -> StartPageContent {
        StartPageContent(
            favorites: favorites(from: bookmarks),
            reading: unread(from: reading, words: words),
            playlist: playlist(
                recentlyPlayed: recentlyPlayed,
                added: added,
                profileID: profileID,
                profilePresence: profilePresence
            )
        )
    }

    static func monogram(title: String, host: String) -> String {
        guard !host.isEmpty, !SiteMonogram.usesGlobe(host) else { return "" }
        return SiteMonogram.letter(for: host)
    }

    private static func activity(_ item: PlaylistItem) -> Date {
        max(item.dateAdded, item.lastPlayed ?? .distantPast)
    }
}

/// The control room's data (D14), read on demand from the window's workspace.
struct StartPageControlRoom {
    var nowPlaying: () -> [PaletteNowPlaying] = { [] }
    var sessions: () -> [PaletteSession] = { [] }
    var activity: () -> (awake: Int, asleep: Int, playing: Int) = { (0, 0, 0) }
    var toggleMedia: (UUID) -> Void = { _ in }
    var goToTab: (CommandBarTab) -> Void = { _ in }
    var switchSession: (CommandBarSpace) -> Void = { _ in }
    var newSession: () -> Void = {}
    var openTabActivity: () -> Void = {}
}

@MainActor
@Observable
final class StartPageModel {
    /// What a blank New Tab shows; follows Settings ▸ Appearance ▸ New Tab app-wide.
    private(set) var newTabStyle = BrowserAppearanceSettings.shared.newTabStyle
    @ObservationIgnored private var styleObserver: NSObjectProtocol?
    private(set) var isPrivate = false
    private(set) var profileID: UUID?
    private(set) var favorites: [StartPageFavorite] = []
    private(set) var reading: [StartPageReadingItem] = []
    private(set) var playlist: [PlaylistItem] = []

    private(set) var suggestions: [StartPageFavorite] = []
    private(set) var recentlyClosed: [StartPageClosedItem] = []
    /// Set once the first content for this profile has arrived, so empty sections don't
    /// flash their quiet lines while the library loads.
    private(set) var loaded = false

    /// What the field holds while it rests on this page (D3); the page dims and lights matches.
    var query = ""
    /// The customise panel is open (`mac-start-page-customize`; it was edit mode, D12).
    var editing = false
    /// The window's active pane is narrower than the page's full layout (D7).
    var narrow = false
    /// The item the keyboard reached once ↓ or Tab left the field (D4); nil while the field
    /// has the keyboard.
    var focused: StartPageFocusItem?
    /// A Playlist item playing on this New Tab (D9); the window keeps it on the tab, in memory.
    var playingItem: PlaylistItem?
    /// The page player's layer and Picture in Picture, kept across view rebuilds (D9).
    let playerSurface = StartPagePlayerSurface()
    /// The window's active tab: another blank pane in a split draws its page inert.
    var activeSessionID: UUID?
    var onStopPlaying: (() -> Void)?

    /// Back to Page (or Escape): the page returns and playback pauses.
    func stopPlayingHere() {
        guard playingItem != nil else { return }
        if StartPagePlaybackOwner.shared.model === self { PlaylistPlaybackCenter.service?.pausePrimary(origin: "newTabBack") }
        playingItem = nil
        onStopPlaying?()
    }

    private var profileSettings: StartPageProfileSettings?
    var settings: StartPageSettings { profileSettings?.settings ?? StartPageSettings() }
    var background: NSImage? { profileSettings?.background }
    private var settingsStore: StartPageSettingsStore?
    private var imageGeneration = 0
    private var contentGeneration = 0
    private var extrasGeneration = 0
    var spaceTint: (() -> NSColor)?
    var errorMessage: String?
    var onLoadExtras: ((UUID) async -> ([BrowserLibraryStore.HistoryEntry], [ClosedTabEntry]))?
    var onOpenInNewTab: ((URL) -> Void)?
    var faviconForURL: ((URL) -> NSImage?)?
    /// The tab of this window's profile already showing `url`'s origin, for Switch to Tab.
    var tabShowingOrigin: ((URL) -> UUID?)?
    var onSwitchToTab: ((UUID) -> Void)?
    /// A picture of the tab showing `url`'s origin, while one does (D8).
    var pictureForOrigin: ((URL) -> NSImage?)?
    var onOpenReader: ((URL) -> Void)?
    var onShowPlaylist: (() -> Void)?
    var onShowLibrary: ((LibrarySection) -> Void)?
    /// The window's own downloads (D14), this window's privacy only.
    var downloads: () -> [DownloadItem] = { [] }
    var onCancelDownload: ((UUID) -> Void)?
    var onRevealDownload: ((DownloadItem) -> Void)?
    var controlRoom = StartPageControlRoom()
    /// Bumped when the window's favicon store changes, so tiles that read
    /// `favicon(for:)` redraw once their icon arrives.
    var faviconRevision = 0
    /// Bumped when the control room's sources change (tabs, media, sessions, downloads).
    var controlRevision = 0

    func favicon(for url: URL) -> NSImage? {
        _ = faviconRevision
        return faviconForURL?(url)
    }

    func configure(store: StartPageSettingsStore) { settingsStore = store }

    // MARK: Settings (D5, D12)

    /// Every change saves at once; `undo` takes the step back (⌘Z).
    private func mutateSettings(undo: UndoManager? = nil, name: String? = nil, _ mutation: (inout StartPageSettings) -> Void) {
        guard !isPrivate, let profileSettings else { return }
        let before = profileSettings.settings
        do {
            try profileSettings.mutate(mutation)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        guard let undo, before != profileSettings.settings else { return }
        registerRestore(profileSettings, to: before, undo: undo)
        if let name { undo.setActionName(name) }
    }

    /// Undo puts `value` back and registers the way forward again, so ⌘Z and ⇧⌘Z alternate.
    private func registerRestore(_ state: StartPageProfileSettings, to value: StartPageSettings, undo: UndoManager) {
        undo.registerUndo(withTarget: self) { model in
            let current = state.settings
            try? state.mutate { $0 = value }
            model.registerRestore(state, to: current, undo: undo)
        }
    }

    func setHidden(_ section: StartPageSection, hidden: Bool, undo: UndoManager? = nil) {
        mutateSettings(undo: undo, name: hidden ? "Remove Section" : "Add Section") { settings in
            guard let index = settings.entries.firstIndex(where: { $0.section == section }) else { return }
            settings.entries[index].hidden = hidden
        }
    }

    /// Adds a hidden section at the page's end, or before `target` when dropped on it.
    func add(_ section: StartPageSection, before target: StartPageSection? = nil, size: StartPageSize? = nil,
             undo: UndoManager? = nil) {
        mutateSettings(undo: undo, name: "Add Section") { settings in
            guard let index = settings.entries.firstIndex(where: { $0.section == section }) else { return }
            var entry = settings.entries.remove(at: index)
            entry.hidden = false
            if let size { entry.size = size }
            let lastShown = settings.entries.lastIndex { !$0.hidden }.map { $0 + 1 } ?? 0
            let at = target.flatMap { target in settings.entries.firstIndex { $0.section == target } } ?? lastShown
            settings.entries.insert(entry, at: at)
        }
    }

    func setSize(_ section: StartPageSection, size: StartPageSize, undo: UndoManager? = nil) {
        mutateSettings(undo: undo, name: "Change Size") { settings in
            guard let index = settings.entries.firstIndex(where: { $0.section == section }) else { return }
            settings.entries[index].size = size
        }
    }

    func setLayout(_ layout: StartPageLayout, undo: UndoManager? = nil) {
        mutateSettings(undo: undo, name: "Change Layout") { $0.layout = layout }
    }

    /// Moves `section` one place up or down among the shown sections.
    func move(_ section: StartPageSection, by delta: Int, undo: UndoManager? = nil) {
        let shown = settings.visibleSections
        guard let position = shown.firstIndex(of: section) else { return }
        let target = position + delta
        guard shown.indices.contains(target) else { return }
        move(section, before: delta < 0 ? shown[target] : (shown.indices.contains(target + 1) ? shown[target + 1] : nil),
             undo: undo)
    }

    /// Moves `section` before `target`, or to the end of the shown sections.
    func move(_ section: StartPageSection, before target: StartPageSection?, undo: UndoManager? = nil) {
        guard section != target else { return }
        mutateSettings(undo: undo, name: "Move Section") { settings in
            guard let index = settings.entries.firstIndex(where: { $0.section == section }) else { return }
            let entry = settings.entries.remove(at: index)
            let lastShown = settings.entries.lastIndex { !$0.hidden }.map { $0 + 1 } ?? 0
            let at = target.flatMap { target in settings.entries.firstIndex { $0.section == target } } ?? lastShown
            settings.entries.insert(entry, at: at)
        }
    }

    /// The default sections and layout; the background stays (D12).
    func reset(undo: UndoManager? = nil) {
        mutateSettings(undo: undo, name: "Restore Defaults") { settings in
            settings.entries = StartPageSettings.defaultEntries
            settings.layout = .rows
        }
    }

    func markServersSeen() {
        guard !settings.hasSeenServers else { return }
        mutateSettings { $0.hasSeenServers = true }
    }

    func dismissGetStarted() {
        mutateSettings { $0.getStartedDismissed = true }
    }
    func openImport() {
        guard !isPrivate, profileID != nil else { return }
        mutateSettings { $0.getStartedImportOpened = true }
        NotificationCenter.default.post(name: .rainShowMoveToRain, object: nil)
    }
    func setBackground(url: URL) async {
        guard !isPrivate, let profileSettings else { return }
        let state = profileSettings
        imageGeneration += 1
        let generation = imageGeneration
        state.imageGeneration += 1
        let sharedGeneration = state.imageGeneration
        do {
            let prepared = try await state.store.preparedImage(url)
            guard generation == imageGeneration, !isPrivate, self.profileSettings === state,
                  state.imageGeneration == sharedGeneration else { return }
            let name = try state.store.writeImage(prepared.data, profileID: state.profileID)
            try state.mutate { $0.backgroundFileName = name }
            state.background = NSImage(cgImage: prepared.image, size: .zero)
        } catch {
            guard generation == imageGeneration, self.profileSettings === state,
                  state.imageGeneration == sharedGeneration else { return }
            errorMessage = error.localizedDescription
        }
    }
    func removeBackground() {
        guard !isPrivate, let state = profileSettings else { return }
        imageGeneration += 1
        state.imageGeneration += 1
        do {
            try state.store.removeImage(profileID: state.profileID)
            try state.mutate { $0.backgroundFileName = nil }
            state.background = nil
        } catch { errorMessage = error.localizedDescription }
    }

    // MARK: Matching while typing (D3)

    /// The field's text, trimmed and lowercased, once it is long enough to light matches.
    var matchQuery: String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.count >= 2 ? trimmed : nil
    }

    var dimsPage: Bool { matchQuery != nil && !editing }

    func matches(title: String, host: String, port: Int? = nil) -> Bool {
        guard let query = matchQuery else { return false }
        if let port, String(port).hasPrefix(query) { return true }
        return title.lowercased().contains(query) || host.lowercased().contains(query)
    }

    // MARK: Actions

    func openInNewTab(_ url: URL) { onOpenInNewTab?(url) }

    var onOpenURL: ((URL) -> Void)?
    var onShowAllReadingList: (() -> Void)?
    var onPlay: ((PlaylistItem) -> Void)?

    deinit {
        if let styleObserver { NotificationCenter.default.removeObserver(styleObserver) }
    }

    /// Starts following the New Tab style setting (once per model).
    func followNewTabStyle() {
        guard styleObserver == nil else { return }
        newTabStyle = BrowserAppearanceSettings.shared.newTabStyle
        styleObserver = NotificationCenter.default.addObserver(forName: BrowserAppearanceSettings.didChange,
                                                               object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let style = (note.object as? BrowserAppearanceSettings.Values)?.newTabStyle
                    ?? BrowserAppearanceSettings.shared.newTabStyle
                if self.newTabStyle != style { self.newTabStyle = style }
            }
        }
    }

    func note(isPrivate: Bool, profileID: UUID?) {
        contentGeneration += 1
        let changed = isPrivate != self.isPrivate || profileID != self.profileID
        self.isPrivate = isPrivate
        self.profileID = profileID
        if changed {
            imageGeneration += 1
            profileSettings = nil
            editing = false
            if !isPrivate, let profileID, let settingsStore {
                profileSettings = StartPageProfileSettings.shared(store: settingsStore, profileID: profileID)
            }
        }
        if isPrivate || changed {
            suggestions = []
            recentlyClosed = []
            favorites = []
            reading = []
            playlist = []
            loaded = false
        }
    }

    func show(_ content: StartPageContent) {
        let visible = StartPageContent.visible(isPrivate: isPrivate, content: content)
        favorites = visible.favorites
        reading = visible.reading
        playlist = visible.playlist
        suggestions = visible.suggestions
        recentlyClosed = visible.recentlyClosed
        loaded = !isPrivate
        contentGeneration += 1
        Task { @MainActor [weak self] in await self?.refreshExtras() }
    }

    func refreshExtras() async {
        guard !isPrivate, let profileID, let onLoadExtras else { return }
        extrasGeneration += 1
        let request = extrasGeneration
        let generation = contentGeneration
        let (history, closed) = await onLoadExtras(profileID)
        guard !isPrivate, self.profileID == profileID, generation == contentGeneration, request == extrasGeneration else { return }
        suggestions = StartPageContent.frequentlyVisited(from: history, favorites: Set(favorites.map(\.url)))
        recentlyClosed = closed.compactMap { entry in
            guard let url = entry.url else { return nil }
            let host = AddressResolver.hostForDisplay(url)
            return StartPageClosedItem(id: entry.id, url: url, title: entry.title.isEmpty ? host : entry.title,
                                       host: host, path: url.path.isEmpty ? "/" : url.path)
        }
    }

    func open(_ url: URL) {
        onOpenURL?(url)
    }

    func showAllReadingList() {
        onShowAllReadingList?()
    }

    func play(_ item: PlaylistItem) {
        onPlay?(item)
    }
}
