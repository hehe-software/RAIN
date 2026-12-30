// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation

/// The Settings window's pages, in the sidebar's order (`mac-settings-redesign` D2).
enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    case general, appearance, tabs, downloads, passwords, privacy, shortcuts, agents, developer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .tabs: "Tabs"
        case .downloads: "Downloads"
        case .passwords: "Passwords"
        case .privacy: "Privacy"
        case .shortcuts: "Shortcuts"
        case .agents: "Agents"
        case .developer: "Developer"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .appearance: "circle.lefthalf.filled"
        case .tabs: "square.on.square.fill"
        case .downloads: "arrow.down"
        case .passwords: "key.fill"
        case .privacy: "hand.raised.fill"
        case .shortcuts: "command"
        case .agents: "bolt.fill"
        case .developer: "hammer.fill"
        }
    }

    var tint: NSColor {
        switch self {
        case .general, .shortcuts, .developer: .systemGray
        case .appearance: .systemIndigo
        case .tabs: .systemOrange
        case .downloads: .systemGreen
        case .passwords: .systemTeal
        case .privacy: .systemBlue
        case .agents: .systemPurple
        }
    }

    /// The sidebar's three groups.
    var group: Int {
        switch self {
        case .general, .appearance, .tabs: 0
        case .downloads, .passwords, .privacy: 1
        case .shortcuts, .agents, .developer: 2
        }
    }

    /// The page's one grey line under the top band.
    var explanation: String {
        switch self {
        case .general: "How Rain opens links and searches, and what websites may play."
        case .appearance: "How Rain and the websites you visit look and move."
        case .tabs: "When tabs you aren't using go to sleep to free memory."
        case .downloads: "Where downloaded files go."
        case .passwords: "Passwords saved in Rain, and AutoFill in other apps."
        case .privacy: "Website data from normal browsing."
        case .shortcuts: "Your site shortcuts, then every shortcut in Rain's menus. Search for a key, such as ⌘K, to see what it does."
        case .agents: "Coding agents on this Mac that can browse with Rain."
        case .developer: "Tools for people who build websites."
        }
    }
}

/// One setting as search and its row both know it: the row's label is `title`, and its scroll
/// anchor is `id`, so a result can't name a row that isn't there (D4).
struct SettingsEntry: Hashable, Identifiable, Sendable {
    let id: String
    let page: SettingsPage
    let title: String
    /// Other words people search for, lowercased.
    let keywords: String

    init(_ id: String, _ page: SettingsPage, _ title: String, _ keywords: String = "") {
        self.id = id
        self.page = page
        self.title = title
        self.keywords = keywords
    }

    static let defaultBrowser = SettingsEntry("defaultBrowser", .general, "Default browser", "make default links open")
    static let searchEngine = SettingsEntry("searchEngine", .general, "Search engine", "google bing duckduckgo address bar")
    static let autoplaySound = SettingsEntry("autoplaySound", .general, "Allow websites to autoplay sound", "video audio media mute")
    static let appearance = SettingsEntry("appearance", .appearance, "Appearance", "dark light mode theme")
    static let appIcon = SettingsEntry("appIcon", .appearance, "App icon", "dock picture logo rain")
    static let sidebarSide = SettingsEntry("sidebarSide", .appearance, "Sidebar side", "left right")
    static let newTab = SettingsEntry("newTab", .appearance, "New Tab", "start page address field")
    static let motion = SettingsEntry("motion", .appearance, "Motion", "animation reduce motion")
    static let websiteDarkMode = SettingsEntry("websiteDarkMode", .appearance, "Website dark mode", "night pages")
    static let darkModeTheme = SettingsEntry("darkModeTheme", .appearance, "Dark mode theme", "sepia colors pages")
    static let tabSleep = SettingsEntry("tabSleep", .tabs, "Put inactive tabs to sleep", "memory unload suspend discard")
    static let neverSleep = SettingsEntry("neverSleep", .tabs, "Sites that never sleep", "awake exceptions")
    static let downloadFolder = SettingsEntry("downloadFolder", .downloads, "Folder", "downloads location save")
    static let askWhereToSave = SettingsEntry("askWhereToSave", .downloads, "Ask where to save each file", "downloads prompt location")
    static let autoFill = SettingsEntry("autoFill", .passwords, "AutoFill in other apps", "credential provider keychain")
    static let savedPasswords = SettingsEntry("savedPasswords", .passwords, "Saved Passwords", "logins accounts unlock never saved")
    static let moveToRain = SettingsEntry("moveToRain", .passwords, "Move to Rain…", "import passwords export file")
    static let clearWebsiteData = SettingsEntry("clearWebsiteData", .privacy, "Clear Website Data…", "cookies storage cache sign out")
    static let alwaysVisit = SettingsEntry("alwaysVisit", .privacy, "Websites You Always Visit", "certificate warning trust forget not secure")
    static let privacyPolicy = SettingsEntry("privacyPolicy", .privacy, "Rain Privacy Policy", "data collection legal")
    static let siteShortcuts = SettingsEntry("siteShortcuts", .shortcuts, "Site Shortcuts", "website open split custom key binding assign record add")
    static let keyboardSettings = SettingsEntry("keyboardSettings", .shortcuts, "Open Keyboard Settings…", "mission control control sessions ⌃1 system")
    static let agentsSwitch = SettingsEntry("agentsSwitch", .agents, "Let coding agents use Rain", "mcp claude code codex")
    static let agentsList = SettingsEntry("agentsList", .agents, "Add Agent", "agents command claude code codex")
    static let agentsTesting = SettingsEntry("agentsTesting", .agents, "Let agents test sites on this Mac", "localhost local servers test tabs hosts")
    static let agentsActivity = SettingsEntry("agentsActivity", .agents, "Activity", "agent log history calls")
    static let developMenu = SettingsEntry("developMenu", .developer, "Show Develop menu in menu bar", "developer javascript reload cache")
    static let webInspection = SettingsEntry("webInspection", .developer, "Allow Web Inspection", "web inspector inspect element devtools developer tools console")

    static let all: [SettingsEntry] = [
        defaultBrowser, searchEngine, autoplaySound,
        appearance, sidebarSide, newTab, motion, websiteDarkMode, darkModeTheme, appIcon,
        tabSleep, neverSleep,
        downloadFolder, askWhereToSave,
        autoFill, savedPasswords, moveToRain,
        clearWebsiteData,
        alwaysVisit, privacyPolicy,
        siteShortcuts, keyboardSettings,
        agentsSwitch, agentsList, agentsTesting, agentsActivity,
        developMenu, webInspection,
    ]

    /// The anchor id of a shortcut's row on the Shortcuts page.
    static func shortcutAnchor(_ row: ShortcutCatalog.Row) -> String { "shortcut:" + row.id }
}

/// A row in the sidebar's search results.
struct SettingsSearchResult: Hashable, Identifiable, Sendable {
    let id: String
    let page: SettingsPage
    let title: String
    /// The page's name, and a shortcut's keys.
    let detail: String
    let isShortcut: Bool
}

/// Matches what was typed against the settings, then the menus' shortcuts (D4). Only settings
/// are indexed: no saved sites, user names, agent names, hosts or activity.
enum SettingsSearch {
    static let limit = 40

    static func results(
        for query: String,
        pages: Set<SettingsPage>,
        isAvailable: (SettingsEntry) -> Bool,
        shortcuts: ShortcutCatalog
    ) -> [SettingsSearchResult] {
        let words = words(in: query)
        guard !words.isEmpty else { return [] }
        var results: [SettingsSearchResult] = []
        for entry in SettingsEntry.all where pages.contains(entry.page) && isAvailable(entry) {
            let text = (entry.title + " " + entry.keywords + " " + entry.page.title).lowercased()
            guard words.allSatisfy({ text.contains($0) }) else { continue }
            results.append(SettingsSearchResult(id: entry.id, page: entry.page, title: entry.title,
                                                detail: entry.page.title, isShortcut: false))
        }
        if pages.contains(.shortcuts) {
            for section in shortcuts.sections {
                for row in section.rows where results.count < limit {
                    let text = row.searchText + " " + section.title.lowercased() + " shortcuts"
                    guard words.allSatisfy({ text.contains($0) }) else { continue }
                    results.append(SettingsSearchResult(id: SettingsEntry.shortcutAnchor(row), page: .shortcuts,
                                                        title: row.title, detail: "\(SettingsPage.shortcuts.title) · \(row.keys.joined())",
                                                        isShortcut: true))
                }
            }
        }
        return Array(results.prefix(limit))
    }

    static func words(in query: String) -> [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

/// The page you're on, where Back and Forward go, and the row a search result opened (D3, D4).
@MainActor
@Observable
final class SettingsNavigation {
    static let historyLimit = 50
    /// How long an opened row stays highlighted.
    static let highlightDuration: TimeInterval = 1.5

    private(set) var page: SettingsPage = .general
    private(set) var backList: [SettingsPage] = []
    private(set) var forwardList: [SettingsPage] = []
    /// The row the last opened result names; the page scrolls to it. `serial` changes with
    /// every opening, so opening the same row twice scrolls twice.
    private(set) var target: (id: String, serial: Int)?
    /// The row highlighted for a moment after a result opened it.
    private(set) var highlighted: String?

    @ObservationIgnored let pages: [SettingsPage]
    /// True while a sheet is attached: the page can't change under it.
    @ObservationIgnored var isLocked: () -> Bool = { false }
    /// Runs after the page changes, before SwiftUI draws it (title, toolbar, sidebar, "…").
    @ObservationIgnored var didChangePage: () -> Void = {}
    /// Each row's anchor view, weakly, while it is on screen: the jump's fallback, and how tests
    /// see that a result landed on a visible row.
    @ObservationIgnored private let anchors = NSMapTable<NSString, NSView>.strongToWeakObjects()
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var highlightTask: Task<Void, Never>?

    init(pages: [SettingsPage]) {
        self.pages = pages
    }

    var canGoBack: Bool { !backList.isEmpty }
    var canGoForward: Bool { !forwardList.isEmpty }

    /// Choose a page: the one you leave goes on the Back list and Forward clears. Choosing the
    /// page you're on, a page that isn't there, or any page while a sheet is up does nothing.
    @discardableResult
    func show(_ next: SettingsPage) -> Bool {
        guard next != page, pages.contains(next), !isLocked() else { return false }
        backList.append(page)
        if backList.count > Self.historyLimit { backList.removeFirst(backList.count - Self.historyLimit) }
        forwardList.removeAll()
        move(to: next)
        return true
    }

    func goBack() {
        guard let previous = backList.last, !isLocked() else { return }
        backList.removeLast()
        forwardList.append(page)
        move(to: previous)
    }

    func goForward() {
        guard let next = forwardList.last, !isLocked() else { return }
        forwardList.removeLast()
        backList.append(page)
        if backList.count > Self.historyLimit { backList.removeFirst() }
        move(to: next)
    }

    /// Open a search result: its page, scrolled to its row, highlighted for a moment.
    func open(_ result: SettingsSearchResult) {
        if result.page != page {
            guard show(result.page) else { return }
        } else if isLocked() {
            return
        }
        serial += 1
        target = (result.id, serial)
        highlighted = result.id
        highlightTask?.cancel()
        highlightTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.highlightDuration))
            guard !Task.isCancelled, let self, self.highlighted == result.id else { return }
            self.highlighted = nil
        }
        let announcement = "\(result.title), \(result.page.title)"
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: announcement,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    func register(anchor view: NSView, id: String) {
        anchors.setObject(view, forKey: id as NSString)
    }

    func unregister(anchor view: NSView, id: String) {
        if anchors.object(forKey: id as NSString) === view { anchors.removeObject(forKey: id as NSString) }
    }

    func anchorView(_ id: String) -> NSView? {
        guard let view = anchors.object(forKey: id as NSString), view.window != nil else { return nil }
        return view
    }

    /// Whether the row is on screen in its page's scroll view.
    func isAnchorVisible(_ id: String) -> Bool {
        guard let view = anchorView(id) else { return false }
        return !view.visibleRect.isEmpty
    }

    /// Closing the window ends its history; the page stays for the next open.
    func clearHistory() {
        backList.removeAll()
        forwardList.removeAll()
        target = nil
        highlighted = nil
        highlightTask?.cancel()
    }

    private func move(to next: SettingsPage) {
        page = next
        target = nil
        highlighted = nil
        highlightTask?.cancel()
        didChangePage()
    }
}
