// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Actions later slices can install. Nil means the command row is shown disabled.
@MainActor
enum CommandBarFeatures {
    static var shields: (() -> Void)?
    static var split: (() -> Void)?
    static var unsplit: (() -> Void)?
    static var compact: (() -> Void)?
    /// Nil sends New Private Window through the application menu action.
    static var newPrivateWindow: (() -> Void)?
    /// Nil plays through `PlaylistPlaybackCenter`.
    static var playPlaylist: ((PlaylistItem) -> Void)?

    static func resetForTesting() {
        shields = nil
        split = nil
        unsplit = nil
        compact = nil
        newPrivateWindow = nil
        playPlaylist = nil
    }
}

enum CommandBarCommand: String, Equatable, Sendable, CaseIterable {
    case newSpace
    case copyAddress
    case pin
    case unpin
    case resetPinned
    case addEssential
    case reader
    case shields
    case readingList
    case showDownloads, showHistory, showBookmarks, showReadingList, showLocalServers, showTabActivity
    case newPrivateWindow
    case split
    case unsplit
    case compact
    case websiteDarkOff, websiteDarkMatch, websiteDarkAlways, websiteDarkSite

    var symbolName: String {
        switch self {
        case .newSpace: return "plus.square"
        case .copyAddress: return "doc.on.doc"
        case .pin: return "pin"
        case .unpin: return "pin.slash"
        case .resetPinned: return "arrow.counterclockwise"
        case .addEssential: return "square.grid.2x2"
        case .reader: return "doc.plaintext"
        case .shields: return "shield"
        case .readingList: return "text.book.closed"
        case .showDownloads: return "arrow.down.circle"
        case .showHistory: return "clock"
        case .showBookmarks: return "bookmark"
        case .showReadingList: return "eyeglasses"
        case .showLocalServers: return "server.rack"
        case .showTabActivity: return "moon.zzz"
        case .newPrivateWindow: return "hand.raised"
        case .split: return "rectangle.split.2x1"
        case .unsplit: return "rectangle"
        case .websiteDarkOff, .websiteDarkMatch, .websiteDarkAlways, .websiteDarkSite: return "moon"
        case .compact: return "rectangle.compress.vertical"
        }
    }
}

struct CommandBarCommandOffer: Equatable, Sendable, Identifiable {
    var kind: CommandBarCommand
    var title: String
    var enabled: Bool
    var tabID: UUID?
    var id: String { kind.rawValue }
}

struct CommandBarTab: Equatable, Sendable, Identifiable {
    var id: UUID
    var windowID: UUID
    var title: String
    var host: String
    /// Nil represents an empty tab, which must use the empty-tab creation path.
    var url: URL?
    var isEssential: Bool = false
}

struct CommandBarSpace: Equatable, Sendable, Identifiable {
    var key: SpaceKey
    var name: String
    var profileID: UUID
    var profileName: String
    var symbol: String = "circle"
    var color: String? = nil
    var id: String { "\(profileID.uuidString).\(name)" }
}

struct CommandBarLocation: Equatable, Sendable, Identifiable {
    var id: UUID
    var url: URL
    var title: String
    var visitCount: Int
    var recency: Date
    /// The visit score at `scoreAt`, and how strongly the typed text led here before
    /// (`mac-address-suggestions` D4).
    var score: Double = 0
    var scoreAt: Date? = nil
    var pickExact: Double = 0
    var pickPrefix: Double = 0
}

struct CommandBarAddress: Equatable, Sendable {
    var url: URL
    var title: String
    var subtitle: String
    var isSearch: Bool
}

enum CommandBarRow: Equatable, Sendable, Identifiable {
    case address(CommandBarAddress)
    case tab(CommandBarTab)
    case space(CommandBarSpace)
    case favorite(CommandBarLocation)
    case history(CommandBarLocation)
    case command(CommandBarCommandOffer)
    /// A web server running on this Mac (`mac-new-tab-page` D10).
    case server(CommandBarLocation)

    var id: String {
        switch self {
        case .address:
            return "commandBar.address"
        case let .tab(tab):
            return "commandBar.tab.\(tab.id.uuidString)"
        case let .space(space):
            return "commandBar.space.\(space.profileID.uuidString).\(space.name)"
        case let .favorite(location):
            return "commandBar.favorite.\(location.id.uuidString)"
        case let .history(location):
            return "commandBar.history.\(location.id.uuidString)"
        case let .server(location):
            return "commandBar.server.\(location.url.port ?? 0)"
        case let .command(offer):
            return "commandBar.command.\(offer.kind.rawValue)"
        }
    }

    var title: String {
        switch self {
        case let .address(address): return address.title
        case let .tab(tab): return tab.title
        case let .space(space): return space.name
        case let .favorite(location), let .history(location), let .server(location): return location.title
        case let .command(offer): return offer.title
        }
    }

    var subtitle: String {
        switch self {
        case let .address(address): return address.subtitle
        case let .tab(tab): return tab.host
        case let .space(space): return space.profileName
        case let .favorite(location):
            return AddressResolver.hostForDisplay(location.url)
        case let .history(location):
            let host = AddressResolver.hostForDisplay(location.url)
            let title = location.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let repeatsHost = [host, location.url.host ?? ""].contains {
                title.caseInsensitiveCompare($0) == .orderedSame
            }
            return repeatsHost ? "" : host
        case let .server(location):
            return "localhost:\(location.url.port ?? 0)"
        case .command:
            return ""
        }
    }

    var isEnabled: Bool {
        switch self {
        case let .command(offer): return offer.enabled
        default: return true
        }
    }

    /// ⌘Return opens this row in a new tab. Commands and spaces run as Return does.
    var opensInNewTab: Bool {
        switch self {
        case .address, .tab, .favorite, .history, .server: return true
        case .space, .command: return false
        }
    }

    /// Trailing secondary label, one column for every row. A search
    /// row keeps its query as the subtitle; an address row's action is "Open".
    var kindHint: String {
        switch self {
        case let .address(address): return address.isSearch ? "" : "Open"
        case .tab: return "Switch to Tab"
        case .space: return "Session"
        case .history: return "History"
        case .favorite: return "Favorite"
        case .server: return "Local Server"
        case .command: return "Command"
        }
    }

    var glyph: CommandBarGlyph {
        switch self {
        case let .address(address):
            return .symbol(address.isSearch ? "magnifyingglass" : "globe")
        case let .tab(tab):
            return .monogram(StartPageContent.monogram(title: tab.title, host: tab.host), seed: tab.host.isEmpty ? tab.title : tab.host)
        case let .space(space):
            let name = space.symbol.isEmpty ? SpacePalette.defaultSymbol : space.symbol
            return .symbol(name)
        case let .favorite(location), let .history(location):
            let host = AddressResolver.hostForDisplay(location.url)
            return .monogram(
                StartPageContent.monogram(title: location.title, host: host),
                seed: host.isEmpty ? location.title : host
            )
        case let .command(offer):
            return .symbol(offer.kind.symbolName)
        case .server:
            return .symbol("server.rack")
        }
    }
}

enum CommandBarGlyph: Equatable, Sendable {
    case symbol(String)
    case monogram(String, seed: String)
}

struct CommandBarInput: Equatable {
    var query: String
    var engine: SearchEngine
    var isPrivate: Bool
    var windowID: UUID
    var tabs: [CommandBarTab]
    var spaces: [CommandBarSpace]
    var favorites: [CommandBarLocation]
    var history: [CommandBarLocation]
    var commands: [CommandBarCommandOffer]
    /// The window's own selected tab. It is never offered as "Switch to Tab".
    var currentTabID: UUID? = nil
    /// The monitor's running servers; typing never probes (`mac-new-tab-page` D10).
    var servers: [LocalServer] = []
}

enum CommandBarModel {
    static let rowLimit = 12
    /// Both candidate pools (D3): the best host matches and the best of any match.
    static let historyFetchLimit = 80

    static func rank(_ input: CommandBarInput) -> [CommandBarRow] {
        let trimmed = input.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var rows: [CommandBarRow] = []
        if let address = address(for: trimmed, engine: input.engine) {
            rows.append(.address(address))
        }

        let tabs = matchingTabs(input.tabs.filter { $0.id != input.currentTabID }, query: trimmed,
                                isPrivate: input.isPrivate, windowID: input.windowID)
        let spaces = input.isPrivate ? [] : matchingSpaces(input.spaces, query: trimmed)
        // One row per address: an open tab wins over a favorite, a favorite over history,
        // and repeated history entries collapse to the best-ranked one.
        var seen = Set(tabs.compactMap { row -> String? in
            if case let .tab(tab) = row { return tab.url.map(placeKey) }
            return nil
        })
        // Nor the page this window is already showing.
        if let current = input.tabs.first(where: { $0.id == input.currentTabID })?.url { seen.insert(placeKey(current)) }
        // A running server is offered as itself, not again as a History row (D10).
        for server in input.servers where !input.isPrivate { seen.insert(placeKey(server.url)) }
        let places = input.isPrivate ? [] : matchingPlaces(favorites: input.favorites, history: input.history, query: trimmed)
            .filter { row in
                switch row {
                case let .favorite(location), let .history(location): return seen.insert(placeKey(location.url)).inserted
                default: return true
                }
            }
        let commands = matchingCommands(input.commands, query: trimmed)
        var tabRows = tabs
        var servers = input.isPrivate ? [] : matchingServers(input.servers, query: trimmed)
        // A server a tab already shows is offered as that tab.
        servers.removeAll { server in tabRows.contains { row in
            if case let .tab(tab) = row, let url = tab.url { return sameOrigin(url, server.url) }
            return false
        } }
        // Digits that start a running server's port put it first (D10), or the tab showing it.
        if trimmed.allSatisfy(\.isNumber) {
            if let index = tabRows.firstIndex(where: { row in
                if case let .tab(tab) = row, let url = tab.url, url.host == "localhost" || url.host == "127.0.0.1",
                   let port = url.port { return String(port).hasPrefix(trimmed) }
                return false
            }) {
                rows.insert(tabRows.remove(at: index), at: 0)
            } else if let index = servers.firstIndex(where: { String($0.port).hasPrefix(trimmed) }) {
                rows.insert(serverRow(servers.remove(at: index)), at: 0)
            }
        }

        // At most three more servers before sessions, Favorites and History.
        for row in tabRows + servers.prefix(3).map(serverRow) + spaces + places + commands {
            guard rows.count < rowLimit else { break }
            rows.append(row)
        }
        return rows
    }

    /// Running servers matching two or more characters: a port prefix, or the title, the
    /// framework, `localhost` or `127.0.0.1`.
    static func matchingServers(_ servers: [LocalServer], query: String) -> [LocalServer] {
        let needle = query.lowercased()
        guard needle.count >= 2 else { return [] }
        // "localhost" and "127.0.0.1" match every server, so they count from three characters.
        let loopback = needle.count >= 3 && ("localhost".hasPrefix(needle) || "127.0.0.1".hasPrefix(needle))
        return servers.filter { server in
            String(server.port).hasPrefix(needle)
                || (server.title?.lowercased().contains(needle) ?? false)
                || (server.framework?.lowercased().contains(needle) ?? false)
                || loopback
        }.sorted { $0.port < $1.port }
    }

    private static func serverRow(_ server: LocalServer) -> CommandBarRow {
        .server(CommandBarLocation(id: LocalServerTileItem.id(port: server.port), url: server.url,
                                   title: server.title ?? server.framework ?? "Port \(server.port)", visitCount: 0, recency: .distantPast))
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.host?.lowercased() == rhs.host?.lowercased() && lhs.port == rhs.port
    }

    static func address(for query: String, engine: SearchEngine) -> CommandBarAddress? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = AddressResolver.resolve(trimmed, engine: engine) else { return nil }
        let searchURL = engine.queryURL(trimmed)
        if url == searchURL {
            return CommandBarAddress(
                url: url,
                title: "Search with \(engine.displayName)",
                subtitle: trimmed,
                isSearch: true
            )
        }
        return CommandBarAddress(url: url, title: url.absoluteString, subtitle: "", isSearch: false)
    }

    private static func placeKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        let host = parts.host?.lowercased()
        parts.fragment = nil
        parts.host = host
        return parts.string ?? url.absoluteString
    }

    static func commandMatches(title: String, query: String) -> Bool {
        let tokens = query.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard !tokens.isEmpty else { return false }
        let words = title.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        var start = words.startIndex
        for token in tokens {
            let rest = words[start...]
            guard let offset = rest.firstIndex(where: { $0.hasPrefix(token) }) else { return false }
            start = words.index(after: offset)
        }
        return true
    }

    private static func matchingTabs(
        _ tabs: [CommandBarTab],
        query: String,
        isPrivate: Bool,
        windowID: UUID
    ) -> [CommandBarRow] {
        let visible = isPrivate ? tabs.filter { $0.windowID == windowID } : tabs
        return ranked(visible.enumerated().map { index, tab in
            Candidate(tier: matchTier(host: tab.host, title: tab.title, query: query), index: index, row: .tab(tab))
        })
    }

    private static func matchingSpaces(_ spaces: [CommandBarSpace], query: String) -> [CommandBarRow] {
        spaces.compactMap { space in
            guard matchesSpace(space.name, query: query) else { return nil }
            return CommandBarRow.space(space)
        }
    }

    /// Favorites and history, ranked by how they match the typed text, then their visit
    /// score, then what this text led to before (`mac-address-suggestions` D4). A favorite
    /// takes the score and picks of the history row at its address, which isn't listed again.
    private static func matchingPlaces(
        favorites: [CommandBarLocation],
        history: [CommandBarLocation],
        query: String,
        now: Date = Date()
    ) -> [CommandBarRow] {
        struct Place {
            var total: Double
            var recency: Date
            var index: Int
            var row: CommandBarRow
        }
        var historyByKey: [String: CommandBarLocation] = [:]
        for location in history where historyByKey[placeKey(location.url)] == nil {
            historyByKey[placeKey(location.url)] = location
        }
        var places: [Place] = []
        var favoriteKeys = Set<String>()
        for (index, favorite) in favorites.enumerated() {
            let key = placeKey(favorite.url)
            var merged = favorite
            if let visits = historyByKey[key] {
                merged.score = visits.score
                merged.scoreAt = visits.scoreAt
                merged.pickExact = visits.pickExact
                merged.pickPrefix = visits.pickPrefix
            }
            guard let total = placeTotal(merged, query: query, bonus: 100, now: now) else { continue }
            favoriteKeys.insert(key)
            places.append(Place(total: total, recency: max(favorite.recency, historyByKey[key]?.recency ?? .distantPast),
                                index: index, row: .favorite(merged)))
        }
        for (index, location) in history.enumerated() where !favoriteKeys.contains(placeKey(location.url)) {
            guard let total = placeTotal(location, query: query, bonus: 0, now: now) else { continue }
            places.append(Place(total: total, recency: location.recency, index: favorites.count + index, row: .history(location)))
        }
        places.sort { lhs, rhs in
            if lhs.total != rhs.total { return lhs.total > rhs.total }
            if lhs.recency != rhs.recency { return lhs.recency > rhs.recency }
            return lhs.index < rhs.index
        }
        return places.map(\.row)
    }

    /// What the field completes `typed` to (`mac-address-suggestions` D7): the first favorite
    /// or history row, in rank order, whose address without its scheme and "www." starts with
    /// the typed text. While the host is being typed it completes the host (with its port) and
    /// opens that site's front page; past the host it completes the row's address. Nil for a
    /// typed scheme, spaces, or nothing to add.
    static func inlineCompletion(typed: String, rows: [CommandBarRow]) -> (text: String, url: URL)? {
        guard !typed.isEmpty, !typed.contains(where: \.isWhitespace), !typed.contains("://") else { return nil }
        let lower = typed.lowercased()
        for row in rows {
            let location: CommandBarLocation
            switch row {
            case let .favorite(place), let .history(place): location = place
            default: continue
            }
            guard let scheme = location.url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  location.url.user == nil, let realHost = location.url.host?.lowercased() else { continue }
            // Matched and shown without "www.", opened on the host the site really uses.
            let host = realHost.hasPrefix("www.") ? String(realHost.dropFirst(4)) : realHost
            let port = location.url.port.map { ":\($0)" } ?? ""
            let authority = host + port
            if authority.hasPrefix(lower) {
                guard authority.count > lower.count, let url = URL(string: "\(scheme)://\(realHost)\(port)/") else { return nil }
                return (typed + authority.dropFirst(lower.count), url)
            }
            var address = location.url.absoluteString.lowercased()
            for prefix in ["\(scheme)://www.", "\(scheme)://"] where address.hasPrefix(prefix) {
                address.removeFirst(prefix.count)
                break
            }
            if let hash = address.firstIndex(of: "#") { address = String(address[..<hash]) }
            if address.hasPrefix(lower), address.count > lower.count, !address.contains("?") {
                return (typed + address.dropFirst(lower.count), location.url)
            }
        }
        return nil
    }

    /// How opening `row` from the address field counts (`mac-address-suggestions` D2): a
    /// search is a link visit that learns nothing; an address, a history row or a favorite is
    /// a typed visit that learns from `typed`. Nil for rows that don't navigate.
    static func visitContext(for row: CommandBarRow, typed: String) -> BrowserLibraryStore.HistoryVisitContext? {
        switch row {
        case let .address(address): address.isSearch ? .init(kind: .link) : .init(kind: .typed, pick: typed)
        case .history, .favorite: .init(kind: .typed, pick: typed)
        default: nil
        }
    }

    /// The match class, plus visit quality up to 200 (the score now, on a log scale that a
    /// daily site's ~45 still climbs), plus a favorite's bonus, plus the pick boost (D4). A
    /// page this exact text led to counts as a substring match even when it doesn't contain it.
    static func placeTotal(_ location: CommandBarLocation, query: String, bonus: Double, now: Date = Date()) -> Double? {
        guard let match = matchClass(url: location.url, title: location.title, query: query)
                ?? (location.pickExact > 0 ? 450 : nil) else { return nil }
        let current = location.scoreAt.map {
            BrowserLibraryStore.decayed(location.score, from: $0.timeIntervalSince1970, to: now.timeIntervalSince1970)
        } ?? 0
        let quality = min(200, 36 * log2(1 + current))
        return match + quality + bonus + 400 * location.pickExact + 250 * location.pickPrefix
    }

    /// Exact address or host 1000, address or host prefix 850, exact title 800, title prefix
    /// 650, and 450 for the rest; nil unless every typed word appears in the title or the
    /// address. Case and accents are ignored (D4).
    static func matchClass(url: URL, title: String, query: String) -> Double? {
        let words = query.split(whereSeparator: \.isWhitespace).map { fold(String($0)) }
        guard !words.isEmpty else { return nil }
        let host = comparableHost(AddressResolver.hostForDisplay(url))
        var address = fold(url.absoluteString)
        for scheme in ["https://", "http://"] where address.hasPrefix(scheme) { address.removeFirst(scheme.count) }
        if address.hasPrefix("www.") { address.removeFirst(4) }
        let foldedTitle = fold(title)
        guard words.allSatisfy({ foldedTitle.contains($0) || address.contains($0) }) else { return nil }
        let typed = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let needle = hostNeedle(from: query)
        // Exact: the typed address itself, or the host's own front page when the host was typed.
        if !needle.isEmpty, address == typed || address == typed + "/" || (host == needle && (address == host || address == host + "/")) {
            return 1000
        }
        if !needle.isEmpty, host.hasPrefix(needle) || address.hasPrefix(typed) { return 850 }
        if foldedTitle == typed { return 800 }
        if foldedTitle.hasPrefix(typed) { return 650 }
        return 450
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }

    private static func matchingCommands(_ commands: [CommandBarCommandOffer], query: String) -> [CommandBarRow] {
        commands.filter { commandMatches(title: $0.title, query: query) }.map { .command($0) }
    }

    private struct Candidate {
        var tier: Int?
        var index: Int
        var row: CommandBarRow
    }

    private static func ranked(_ candidates: [Candidate]) -> [CommandBarRow] {
        candidates.compactMap { candidate -> (Int, Int, CommandBarRow)? in
            guard let tier = candidate.tier else { return nil }
            return (tier, candidate.index, candidate.row)
        }
        .sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }
        .map(\.2)
    }

    /// 0 when the host starts with the query. 1 when only the title contains it.
    private static func matchTier(host: String, title: String, query: String) -> Int? {
        if hostHasPrefix(host, query: query) { return 0 }
        if titleMatches(title, query: query) { return 1 }
        return nil
    }

    private static func matchesSpace(_ name: String, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if name.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil { return true }
        return commandMatches(title: name, query: trimmed)
    }

    private static func titleMatches(_ title: String, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return title.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private static func hostHasPrefix(_ host: String, query: String) -> Bool {
        let needle = hostNeedle(from: query)
        guard !needle.isEmpty else { return false }
        return comparableHost(host).hasPrefix(needle)
    }

    static func hostNeedle(from query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return "" }
        var text = trimmed.lowercased()
        if let url = URL(string: text),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let host = url.host()?.lowercased() {
            text = host
        }
        if text.hasPrefix("www.") {
            text.removeFirst(4)
        }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        return text
    }

    private static func comparableHost(_ host: String) -> String {
        var text = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("www.") {
            text.removeFirst(4)
        }
        return text
    }
}

extension CommandBarCommand {
    var librarySection: LibrarySection? {
        switch self {
        case .showDownloads: .downloads
        case .showHistory: .history
        case .showBookmarks: .bookmarks
        case .showReadingList: .readingList
        case .showLocalServers: .servers
        case .showTabActivity: .activity
        default: nil
        }
    }
}

extension LibrarySection {
    var showCommand: CommandBarCommand {
        switch self {
        case .downloads: .showDownloads
        case .history: .showHistory
        case .bookmarks: .showBookmarks
        case .readingList: .showReadingList
        case .servers: .showLocalServers
        case .activity: .showTabActivity
        }
    }
}
