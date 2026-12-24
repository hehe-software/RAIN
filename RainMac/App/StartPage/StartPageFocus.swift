// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// One item the keyboard can reach on the page (`mac-new-tab-page` D4).
enum StartPageFocusItem: Hashable, Sendable {
    case server(Int)
    case playlist(UUID)
    case reading(UUID)
    case tile(UUID)
    case closed(UUID)
    case nowPlaying(UUID)
    case session(String)
    case activity
}

extension StartPageModel {
    /// The page's items in reading order: shown sections in order, each at its size.
    func focusOrder() -> [StartPageFocusItem] {
        // Nothing under the player is reachable, nor anything while the customise panel is open (D4).
        guard !isPrivate, !editing, playingItem == nil else { return [] }
        var order: [StartPageFocusItem] = []
        for section in settings.visibleSections where StartPageSectionContent.shows(section, model: self) {
            // Only servers shrink in a narrow pane; the other sections keep their size (D7).
            let size = settings.size(of: section)
            switch section {
            case .localServers:
                let servers = LocalServersMonitor.shared.servers
                let rendered: StartPageSize = narrow ? .small : size
                let count = rendered == .small ? 4 : rendered == .medium ? 8 : servers.count
                order += servers.prefix(count).map { .server($0.port) }
            case .playlist:
                // As the shelf draws: a Grid card that isn't Large shows one row's worth.
                let card = !narrow && settings.layout == .grid && size != .large
                order += playlist.prefix(NewTabTokens.shelfItems(card ? .small : size)).map { .playlist($0.id) }
            case .readingList:
                order += reading.prefix(NewTabTokens.readingItems(size)).map { .reading($0.id) }
            case .favorites:
                order += favorites.prefix(NewTabTokens.tiles(size)).map { .tile($0.id) }
            case .frequentlyVisited:
                order += suggestions.prefix(NewTabTokens.tiles(size)).map { .tile($0.id) }
            case .recentlyClosed:
                order += recentlyClosed.prefix(size == .small ? 3 : size == .medium ? 5 : 10).map { .closed($0.id) }
            case .nowPlaying:
                order += controlRoom.nowPlaying().prefix(size == .small ? 1 : size == .medium ? 2 : 4).map { .nowPlaying($0.id) }
            case .sessions:
                order += controlRoom.sessions().map { .session($0.id) }
            case .tabActivity:
                if size != .small { order.append(.activity) }
            case .downloads, .boards, .notes:
                break
            }
        }
        return order
    }

    /// ↓ or Tab from the empty field: the first item takes the focus ring. False when the
    /// page has nothing to reach.
    @discardableResult
    func focusFirst() -> Bool {
        guard let first = focusOrder().first else { return false }
        focused = first
        return true
    }

    /// Moves along the reading order. False when moving before the first item: the caller
    /// gives the field the keyboard again.
    func moveFocus(by delta: Int) -> Bool {
        let order = focusOrder()
        guard let current = focused, let index = order.firstIndex(of: current) else {
            focused = order.first
            return focused != nil
        }
        let next = index + delta
        guard next >= 0 else { focused = nil; return false }
        focused = order[min(next, order.count - 1)]
        return true
    }

    /// Return on the focused item: what a click does; ⌘Return opens a page in a new tab.
    func activateFocused(newTab: Bool) {
        guard let focused else { return }
        switch focused {
        case .server(let port):
            guard let server = LocalServersMonitor.shared.servers.first(where: { $0.port == port }) else { return }
            if !newTab, let tab = tabShowingOrigin?(server.url) { onSwitchToTab?(tab) }
            else if newTab { openInNewTab(server.url) } else { open(server.url) }
        case .playlist(let id):
            guard let item = playlist.first(where: { $0.id == id }) else { return }
            if newTab, let page = item.pageURL { openInNewTab(page) } else { play(item) }
        case .reading(let id):
            guard let item = reading.first(where: { $0.id == id }) else { return }
            if newTab { openInNewTab(item.url) } else { open(item.url) }
        case .tile(let id):
            guard let item = (favorites + suggestions).first(where: { $0.id == id }) else { return }
            if newTab { openInNewTab(item.url) } else { open(item.url) }
        case .closed(let id):
            guard let item = recentlyClosed.first(where: { $0.id == id }) else { return }
            openInNewTab(item.url)
        case .nowPlaying(let id):
            guard let row = controlRoom.nowPlaying().first(where: { $0.id == id }) else { return }
            controlRoom.goToTab(row.tab)
        case .session(let id):
            guard let session = controlRoom.sessions().first(where: { $0.id == id }) else { return }
            controlRoom.switchSession(session.space)
        case .activity:
            controlRoom.openTabActivity()
        }
    }
}

extension View {
    /// The system focus ring on the item the keyboard reached (D4).
    func startPageFocusRing(_ model: StartPageModel, _ item: StartPageFocusItem, radius: CGFloat = NewTabTokens.tileRadius) -> some View {
        modifier(StartPageFocusRing(model: model, item: item, radius: radius))
    }
}

private struct StartPageFocusRing: ViewModifier {
    var model: StartPageModel
    var item: StartPageFocusItem
    var radius: CGFloat
    @Environment(\.startPageActive) private var active
    func body(content: Content) -> some View {
        content
            .overlay {
                if active, model.focused == item {
                    RoundedRectangle(cornerRadius: radius + 2, style: .continuous)
                        .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                        .padding(-3)
                        .allowsHitTesting(false)
                }
            }
            .id(item)
            .accessibilityAddTraits(model.focused == item ? .isSelected : [])
    }
}
