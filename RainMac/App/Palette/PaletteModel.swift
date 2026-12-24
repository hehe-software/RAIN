// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A session (internally a space) as the palettes list it, with its tabs in sidebar order.
struct PaletteSession: Equatable, Identifiable, Sendable {
    var space: CommandBarSpace
    var isCurrent: Bool
    var tabs: [CommandBarTab]
    var id: String { space.id }
    var name: String { space.name }
}

/// A tab whose page holds media, playing or paused, for ⌘P's Now Playing rows
/// (mac-now-playing D2).
struct PaletteNowPlaying: Equatable, Identifiable, Sendable {
    var tab: CommandBarTab
    /// What the sidebar tile shows: the tab's title, or the media's when the tab has none.
    var title: String
    var session: String
    var playing: Bool
    var audible: Bool
    var id: UUID { tab.id }
}

/// A menu command for the Command Palette. `handle` finds the menu item again to run it.
struct PaletteCommand: Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var menu: String
    var keys: [String]
}

enum PaletteKind: Equatable, Sendable {
    /// ⌘P: sessions and their tabs.
    case sessionsAndTabs
    /// ⇧⌘P: commands, then sessions and tabs that match.
    case commands
}

enum PaletteScope: String, CaseIterable, Identifiable, Sendable {
    case all = "All", sessions = "Sessions", tabs = "Tabs"
    var id: String { rawValue }
}

enum PaletteItem: Equatable, Identifiable, Sendable {
    case session(PaletteSession)
    case tab(CommandBarTab, session: String)
    case command(PaletteCommand)
    case nowPlaying(PaletteNowPlaying)
    /// "N more tabs" under a session with an empty query; opens the session.
    case more(PaletteSession, count: Int)

    var id: String {
        switch self {
        case let .session(session): "session.\(session.id)"
        case let .tab(tab, _): "tab.\(tab.id.uuidString)"
        case let .command(command): "command.\(command.id)"
        case let .nowPlaying(row): "nowPlaying.\(row.id.uuidString)"
        case let .more(session, _): "more.\(session.id)"
        }
    }
}

struct PaletteSection: Equatable, Identifiable, Sendable {
    var title: String
    var items: [PaletteItem]
    var id: String { title + "." + (items.first?.id ?? "") }
}

/// The palettes' contents (mac-sessions D2). Pure: the panel and the tests feed it.
enum PaletteModel {
    static let tabsPerSessionAtRest = 8
    static let matchLimit = 60

    static func sections(kind: PaletteKind, scope: PaletteScope, query: String,
                         sessions: [PaletteSession], commands: [PaletteCommand],
                         nowPlaying: [PaletteNowPlaying] = []) -> [PaletteSection] {
        let words = Self.words(query)
        var sections: [PaletteSection] = []
        // ⌘P's media tabs go on top, in the order given (D2); the Sessions scope hides them.
        if kind == .sessionsAndTabs, scope != .sessions {
            let rows = nowPlaying.filter { words.isEmpty || score($0.title + " " + $0.tab.host + " " + $0.session, words: words) != nil }
            if !rows.isEmpty { sections.append(PaletteSection(title: "Now Playing", items: rows.map(PaletteItem.nowPlaying))) }
        }
        if kind == .commands {
            let found = commandSections(commands, words: words)
            // Sessions and tabs join the commands only once the user is looking for something;
            // a session whose name matches comes first ("work" opens Work rather than running
            // Move to Session ▸ Work), its tabs after the commands.
            guard !words.isEmpty else { return found }
            let others = Self.sections(kind: .sessionsAndTabs, scope: .all, query: query, sessions: sessions, commands: [])
            let sessionHits = others.filter { $0.title == "Sessions" }
            return sessionHits + found + others.filter { $0.title != "Sessions" }
        }
        let ordered = sessions.filter(\.isCurrent) + sessions.filter { !$0.isCurrent }
        if words.isEmpty {
            // At rest: every session, current first, with its first tabs under it.
            for session in ordered {
                var items: [PaletteItem] = scope == .tabs ? [] : [.session(session)]
                if scope != .sessions {
                    items += session.tabs.prefix(tabsPerSessionAtRest).map { .tab($0, session: session.name) }
                    let rest = session.tabs.count - tabsPerSessionAtRest
                    if rest > 0 { items.append(.more(session, count: rest)) }
                }
                if !items.isEmpty { sections.append(PaletteSection(title: session.name, items: items)) }
            }
            return sections
        }
        var budget = matchLimit
        if scope != .tabs {
            let matching = ordered.compactMap { session -> (Int, PaletteSession)? in
                score(session.name, words: words).map { ($0, session) }
            }.sorted { $0.0 > $1.0 }.map(\.1)
            if !matching.isEmpty {
                sections.append(PaletteSection(title: "Sessions", items: matching.prefix(budget).map(PaletteItem.session)))
                budget -= min(budget, matching.count)
            }
        }
        if scope != .sessions {
            for session in ordered where budget > 0 {
                let tabs = session.tabs.compactMap { tab -> (Int, CommandBarTab)? in
                    score(tab.title + " " + tab.host + " " + session.name, words: words).map { ($0, tab) }
                }.sorted { $0.0 > $1.0 }.map(\.1)
                guard !tabs.isEmpty else { continue }
                sections.append(PaletteSection(title: session.name,
                                               items: tabs.prefix(budget).map { .tab($0, session: session.name) }))
                budget -= min(budget, tabs.count)
            }
        }
        return sections
    }

    private static func commandSections(_ commands: [PaletteCommand], words: [String]) -> [PaletteSection] {
        if words.isEmpty {
            var order: [String] = []
            var byMenu: [String: [PaletteItem]] = [:]
            for command in commands {
                if byMenu[command.menu] == nil { order.append(command.menu) }
                byMenu[command.menu, default: []].append(.command(command))
            }
            return order.map { PaletteSection(title: $0, items: byMenu[$0] ?? []) }
        }
        let matching = commands.compactMap { command -> (Int, PaletteCommand)? in
            score(command.title + " " + command.menu, words: words).map { ($0, command) }
        }.sorted { $0.0 > $1.0 }.map { PaletteItem.command($0.1) }
        return matching.isEmpty ? [] : [PaletteSection(title: "Commands", items: Array(matching.prefix(matchLimit)))]
    }

    /// Every word must appear; a word at the start of a word of the text scores higher, and
    /// a match at the very start highest. Nil when a word is missing.
    static func score(_ text: String, words: [String]) -> Int? {
        let haystack = fold(text)
        var total = 0
        for word in words {
            guard let range = haystack.range(of: word) else { return nil }
            if range.lowerBound == haystack.startIndex {
                total += 3
            } else if let before = haystack[..<range.lowerBound].last, !before.isLetter && !before.isNumber {
                total += 2
            } else {
                total += 1
            }
        }
        return total
    }

    static func words(_ query: String) -> [String] {
        fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
