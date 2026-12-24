// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import ImageIO
import Observation

/// The New Tab page's sections (`mac-new-tab-page` D6), stored by raw value.
enum StartPageSection: String, CaseIterable, Identifiable, Sendable {
    case localServers, playlist, readingList, boards, notes
    case favorites, frequentlyVisited, recentlyClosed
    case nowPlaying, sessions, tabActivity, downloads

    enum Group: String, CaseIterable, Sendable {
        case page = "On This Page"
        case controlRoom = "Control Room"
        case more = "More"
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .localServers: "Local Servers"
        case .playlist: "Playlist"
        case .readingList: "Reading List"
        case .boards: "Boards"
        case .notes: "Notes"
        case .favorites: "Favorites"
        case .frequentlyVisited: "Frequently Visited"
        case .recentlyClosed: "Recently Closed"
        case .nowPlaying: "Now Playing"
        case .sessions: "Sessions"
        case .tabActivity: "Tab Activity"
        case .downloads: "Downloads"
        }
    }

    var symbol: String {
        switch self {
        case .localServers: "server.rack"
        case .playlist: "play.rectangle"
        case .readingList: "eyeglasses"
        case .boards: "rectangle.on.rectangle.angled"
        case .notes: "note.text"
        case .favorites: "star"
        case .frequentlyVisited: "clock"
        case .recentlyClosed: "arrow.uturn.backward"
        case .nowPlaying: "play.circle"
        case .sessions: "square.stack"
        case .tabActivity: "moon.zzz"
        case .downloads: "arrow.down.circle"
        }
    }

    var group: Group {
        switch self {
        case .favorites, .localServers, .playlist, .readingList, .boards, .notes: .page
        case .nowPlaying, .sessions, .tabActivity, .downloads: .controlRoom
        case .frequentlyVisited, .recentlyClosed: .more
        }
    }

    /// Boards and Notes wait on `mac-boards` and `mac-page-notes`: until then they appear
    /// neither on the page nor in the gallery.
    var ships: Bool { self != .boards && self != .notes }

    /// What a profile's first page shows (D5), in this order.
    /// Favorites lead (`mac-start-page-look`): the page
    /// opens on the owner's own sites, as a start page does.
    static let shownByDefault: [StartPageSection] = [.favorites, .localServers, .playlist, .readingList, .boards, .notes]
}

enum StartPageSize: String, CaseIterable, Sendable {
    case small, medium, large
    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }
    var letter: String { String(title.prefix(1)) }
}

enum StartPageLayout: String, CaseIterable, Sendable {
    case rows, grid
    var title: String { self == .rows ? "Rows" : "Grid" }
}

/// The page's settings for one profile (D5). Every enum is stored as its raw string and
/// read leniently: a value this build doesn't know is dropped or defaulted, never a reason
/// to throw the whole file away.
struct StartPageSettings: Equatable, Sendable, Codable {
    struct Entry: Equatable, Sendable {
        var section: StartPageSection
        var size: StartPageSize = .medium
        var hidden: Bool
    }

    var layout: StartPageLayout = .rows
    var entries: [Entry] = StartPageSettings.defaultEntries
    var backgroundFileName: String?
    var getStartedDismissed = false
    var getStartedImportOpened = false
    /// Set once the monitor has found a server while this profile's page showed (D8). A
    /// flag only: no server data is kept.
    var hasSeenServers = false
    /// Which defaults this file has taken. Below 2 it was written when Favorites was off by
    /// default: reading it puts Favorites on and first, once.
    static let defaultsRevision = 2

    static var defaultEntries: [Entry] {
        let shown = StartPageSection.shownByDefault
        let rest = StartPageSection.allCases.filter { !shown.contains($0) }
        return shown.map { Entry(section: $0, hidden: false) } + rest.map { Entry(section: $0, hidden: true) }
    }

    init() {}

    /// Shown sections in order, without the ones that haven't shipped.
    var visibleSections: [StartPageSection] {
        entries.filter { !$0.hidden && $0.section.ships }.map(\.section)
    }

    func isHidden(_ section: StartPageSection) -> Bool {
        entries.first { $0.section == section }?.hidden ?? true
    }

    func size(of section: StartPageSection) -> StartPageSize {
        entries.first { $0.section == section }?.size ?? .medium
    }

    /// Every known section exactly once: stored order first, new sections after, hidden.
    fileprivate mutating func normalize() {
        var seen = Set<StartPageSection>()
        entries = entries.filter { seen.insert($0.section).inserted }
        for section in StartPageSection.allCases where !seen.contains(section) {
            entries.append(Entry(section: section, hidden: !StartPageSection.shownByDefault.contains(section)))
        }
    }

    // MARK: Coding

    private struct StoredEntry: Codable {
        var id: String
        var size: String?
        var hidden: Bool?
    }

    private enum CodingKeys: String, CodingKey {
        case version, layout, sections, backgroundFileName, getStartedDismissed, getStartedImportOpened, hasSeenServers
        case defaultsRevision
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let layoutName = (try? values.decodeIfPresent(String.self, forKey: .layout)) ?? nil
        layout = layoutName.flatMap(StartPageLayout.init(rawValue:)) ?? .rows
        let stored = (try? values.decodeIfPresent([StoredEntry].self, forKey: .sections)) ?? nil
        entries = stored.map { list in
            list.compactMap { item in
                StartPageSection(rawValue: item.id).map {
                    Entry(section: $0, size: item.size.flatMap(StartPageSize.init(rawValue:)) ?? .medium,
                          hidden: item.hidden ?? false)
                }
            }
        } ?? Self.defaultEntries
        backgroundFileName = (try? values.decodeIfPresent(String.self, forKey: .backgroundFileName)) ?? nil
        getStartedDismissed = ((try? values.decodeIfPresent(Bool.self, forKey: .getStartedDismissed)) ?? nil) ?? false
        getStartedImportOpened = ((try? values.decodeIfPresent(Bool.self, forKey: .getStartedImportOpened)) ?? nil) ?? false
        hasSeenServers = ((try? values.decodeIfPresent(Bool.self, forKey: .hasSeenServers)) ?? nil) ?? false
        normalize()
        let revision = ((try? values.decodeIfPresent(Int.self, forKey: .defaultsRevision)) ?? nil) ?? 1
        // Only a Favorites that is off and not already first: one shown elsewhere keeps its place,
        // and one removed after this step sits first and hidden, so the step never repeats, even
        // when an earlier build has rewritten the file without the revision.
        if revision < Self.defaultsRevision, let index = entries.firstIndex(where: { $0.section == .favorites }),
           index != 0, entries[index].hidden {
            var favorites = entries.remove(at: index)
            favorites.hidden = false
            entries.insert(favorites, at: 0)
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(2, forKey: .version)
        try values.encode(layout.rawValue, forKey: .layout)
        try values.encode(entries.map { StoredEntry(id: $0.section.rawValue, size: $0.size.rawValue, hidden: $0.hidden) },
                          forKey: .sections)
        try values.encodeIfPresent(backgroundFileName, forKey: .backgroundFileName)
        try values.encode(getStartedDismissed, forKey: .getStartedDismissed)
        try values.encode(getStartedImportOpened, forKey: .getStartedImportOpened)
        try values.encode(hasSeenServers, forKey: .hasSeenServers)
        try values.encode(Self.defaultsRevision, forKey: .defaultsRevision)
    }

    /// Takes over the earlier start page's settings (D5), read as loosely as v2: the
    /// Shields Report goes, Suggestions becomes Frequently Visited, a section the owner
    /// hid stays hidden, the expanded flags become Large, the background and Get Started
    /// carry over.
    static func migrating(v1 data: Data) -> StartPageSettings? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var settings = StartPageSettings()
        let hidden = Set(((object["hidden"] as? [String]) ?? []).map { $0 == "suggestions" ? "frequentlyVisited" : $0 })
        for index in settings.entries.indices {
            let section = settings.entries[index].section
            if hidden.contains(section.rawValue) { settings.entries[index].hidden = true }
        }
        if object["favoritesExpanded"] as? Bool == true, let index = settings.entries.firstIndex(where: { $0.section == .favorites }) {
            settings.entries[index].size = .large
        }
        if object["suggestionsExpanded"] as? Bool == true,
           let index = settings.entries.firstIndex(where: { $0.section == .frequentlyVisited }) {
            settings.entries[index].size = .large
        }
        settings.backgroundFileName = object["backgroundFileName"] as? String
        settings.getStartedDismissed = object["getStartedDismissed"] as? Bool ?? false
        settings.getStartedImportOpened = object["getStartedImportOpened"] as? Bool ?? false
        return settings
    }
}

struct StartPageSettingsStore: Sendable {
    let root: URL

    init(root: URL = StorageLayout.startPageRoot) {
        self.root = root
    }

    private var directory: URL { root.appendingPathComponent("StartPage", isDirectory: true) }

    /// The page's own file (v2). An older Rain keeps reading its v1 file, which this build
    /// reads once to migrate and never writes (D5).
    func load(profileID: UUID) -> StartPageSettings {
        var settings: StartPageSettings
        if let data = try? Data(contentsOf: pageURL(profileID)), let decoded = try? JSONDecoder().decode(StartPageSettings.self, from: data) {
            settings = decoded
        } else if let data = try? Data(contentsOf: legacyURL(profileID)), let migrated = StartPageSettings.migrating(v1: data) {
            settings = migrated
        } else {
            settings = StartPageSettings()
        }
        if let name = settings.backgroundFileName, name != "\(profileID.uuidString)-background.png" { settings.backgroundFileName = nil }
        return settings
    }
    func write(_ settings: StartPageSettings, profileID: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(settings).write(to: pageURL(profileID), options: .atomic)
    }
    func imageURL(profileID: UUID) -> URL { directory.appendingPathComponent("\(profileID.uuidString)-background.png") }
    func removeImage(profileID: UUID) throws {
        let url = imageURL(profileID: profileID)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
    /// ImageIO eagerly decodes on the worker; only an already prepared CGImage crosses back.
    func preparedImage(_ url: URL) async throws -> StartPagePreparedImage {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 4096
                  ] as CFDictionary),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return StartPagePreparedImage(data: data, image: image)
        }.value
    }
    func writeImage(_ data: Data, profileID: UUID) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = imageURL(profileID: profileID)
        try data.write(to: target, options: .atomic)
        return target.lastPathComponent
    }
    func pageURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString)-page.json") }
    func legacyURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }
}

/// CGImage is immutable; creation and eager decoding finish before publication.
struct StartPagePreparedImage: @unchecked Sendable {
    let data: Data
    let image: CGImage
}

/// One observable snapshot and decoded image per profile and support directory.
/// All read-modify-write operations serialize on the main actor across windows.
@MainActor
@Observable
final class StartPageProfileSettings {
    private final class WeakEntry {
        weak var value: StartPageProfileSettings?
        init(_ value: StartPageProfileSettings) { self.value = value }
    }
    private static var shared: [URL: WeakEntry] = [:]
    private(set) var settings: StartPageSettings
    var background: NSImage?
    var imageGeneration = 0
    let store: StartPageSettingsStore
    let profileID: UUID

    static func shared(store: StartPageSettingsStore, profileID: UUID) -> StartPageProfileSettings {
        let key = store.imageURL(profileID: profileID).standardizedFileURL
        if let existing = shared[key]?.value { return existing }
        shared = shared.filter { $0.value.value != nil }
        let state = StartPageProfileSettings(store: store, profileID: profileID)
        shared[key] = WeakEntry(state)
        return state
    }

    private init(store: StartPageSettingsStore, profileID: UUID) {
        self.store = store
        self.profileID = profileID
        settings = store.load(profileID: profileID)
        guard settings.backgroundFileName != nil else { return }
        let generation = imageGeneration
        Task { [weak self] in
            let prepared = try? await store.preparedImage(store.imageURL(profileID: profileID))
            guard let self, self.imageGeneration == generation, let prepared else { return }
            self.background = NSImage(cgImage: prepared.image, size: .zero)
        }
    }

    func mutate(_ mutation: (inout StartPageSettings) -> Void) throws {
        var next = settings
        mutation(&next)
        guard next != settings else { return }
        try store.write(next, profileID: profileID)
        settings = next
    }
}
