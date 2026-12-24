// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// Local Servers on the page (`mac-new-tab-page` D8): the monitor's shared list, never a probe
/// of its own. Tiles four across (two in a Grid card), rows in a narrow pane.
struct StartPageServersSection: View {
    var model: StartPageModel
    var size: StartPageSize
    var compact: Bool
    @State private var iconRevision = 0
    @State private var iconListener: UUID?
    @Environment(\.startPageGridCard) private var card
    @Environment(\.startPageIsPicture) private var isPicture

    private var monitor: LocalServersMonitor { LocalServersMonitor.shared }

    private var items: [LocalServerTileItem] {
        let all = monitor.servers.map(LocalServerTileItem.init(server:))
        switch compact ? .small : size {
        case .small: return Array(all.prefix(4))
        case .medium: return Array(all.prefix(8))
        case .large: return all
        }
    }

    /// Titles more than one shown server carries.
    private var repeated: Set<String> {
        Set(Dictionary(grouping: items, by: \.title).filter { $0.value.count > 1 }.keys)
    }

    var body: some View {
        let _ = iconRevision
        Group {
            if monitor.servers.isEmpty {
                switch monitor.pageState {
                case .looking: StartPageEmptyLine(text: "Looking for servers…", model: model)
                case .paused: StartPageEmptyLine(text: "Not checking in Low Power Mode.", model: model)
                case .ready: StartPageEmptyLine(text: "Dev servers running on this Mac, like localhost:3000, show here.", model: model)
                }
            } else if compact {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        StartPageRow(title: item.title, subtitle: subtitle(item), lit: lit(item), model: model,
                                     action: { open(item) }) {
                            LocalServerIcon(item: item, image: LocalServerIcons.shared.image(for: item.server), size: 18)
                        } trailing: {
                            StartPageServerStatus(server: item.server, switchTab: tab(item).map { id in { model.onSwitchToTab?(id) } })
                        }
                        .startPageFocusRing(model, .server(item.server.port), radius: ChromeTokens.Control.radius)
                        .contextMenu { menu(item) }
                    }
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: NewTabTokens.tileGap, alignment: .top),
                                         count: card ? 2 : 4),
                          alignment: .leading, spacing: NewTabTokens.tileGap) {
                    ForEach(items) { item in
                        StartPageServerTile(item: item, model: model, picture: model.pictureForOrigin?(item.server.url),
                                            switchTab: tab(item), lit: lit(item), sameTitle: repeated.contains(item.title)) { open(item) }
                            .contextMenu { menu(item) }
                    }
                }
            }
        }
        .onAppear {
            // The overview's off-screen picture is drawn once; it listens for nothing.
            if !isPicture { iconListener = LocalServerIcons.shared.addListener { iconRevision &+= 1 } }
        }
        .onDisappear {
            if let iconListener { LocalServerIcons.shared.removeListener(iconListener) }
        }
    }

    private func subtitle(_ item: LocalServerTileItem) -> String {
        [item.server.address, item.server.framework].compactMap { $0 }.joined(separator: " · ")
    }

    private func lit(_ item: LocalServerTileItem) -> Bool {
        model.matches(title: item.title, host: item.server.address, port: item.server.port)
    }

    private func tab(_ item: LocalServerTileItem) -> UUID? { model.tabShowingOrigin?(item.server.url) }

    private func open(_ item: LocalServerTileItem) {
        if NSEvent.modifierFlags.contains(.command) { model.openInNewTab(item.server.url) } else { model.open(item.server.url) }
    }

    @ViewBuilder
    private func menu(_ item: LocalServerTileItem) -> some View {
        Button("Open") { model.open(item.server.url) }
        Button("Open in New Tab") { model.openInNewTab(item.server.url) }
        if let id = tab(item) { Button("Switch to Tab") { model.onSwitchToTab?(id) } }
        Divider()
        Button("Copy Address") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.server.url.absoluteString, forType: .string)
        }
    }
}

struct StartPageServerTile: View {
    var item: LocalServerTileItem
    var model: StartPageModel
    var picture: NSImage?
    var switchTab: UUID?
    var lit: Bool
    /// Another tile carries the same title: the address leads, so the tiles can be told apart.
    var sameTitle = false
    var action: () -> Void
    @State private var hovered = false

    private var detail: String {
        // Short enough to read whole in a quarter of the column: the error, else the framework.
        var parts = sameTitle ? [item.title] : [item.server.address]
        if item.server.status >= 400 { parts.append("\(item.server.status)") }
        else if let framework = item.server.framework, !sameTitle { parts.append(framework) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            HStack(alignment: .center, spacing: 12) {
                Group {
                    if let picture {
                        Image(nsImage: picture).resizable().scaledToFill()
                            .frame(width: 56, height: NewTabTokens.serverIcon)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                    } else {
                        LocalServerIcon(item: item, image: LocalServerIcons.shared.image(for: item.server), size: NewTabTokens.serverIcon)
                    }
                }
                // Two lines: what it is and where. A server that answers well says nothing more;
                // one that answers with an error says so, and an open tab shows as a mark
                // (`mac-start-page-look`; a third line read "Running" on every tile).
                VStack(alignment: .leading, spacing: 2) {
                    Text(sameTitle ? item.server.address : item.title)
                        .font(.system(size: NewTabTokens.body, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 5) {
                        if item.server.status >= 400 {
                            Circle().fill(Color.orange).frame(width: 6, height: 6).accessibilityHidden(true)
                        }
                        Text(detail).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if switchTab != nil {
                    Image(systemName: "macwindow").font(.system(size: 11)).foregroundStyle(.tertiary)
                        .help("Already open in a tab").accessibilityLabel("Already open in a tab")
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: NewTabTokens.serverTileHeight, alignment: .leading)
            .modifier(StartPageSurface(image: model.background != nil, radius: NewTabTokens.tileRadius, hovered: hovered))
            .contentShape(RoundedRectangle(cornerRadius: NewTabTokens.tileRadius, style: .continuous))
            .onTapGesture(perform: action)
        }
        .startPageFocusRing(model, .server(item.server.port))
        .onHover { hovered = $0 }
        .dimmed(model, lit: lit)
        .help(item.help)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(item.title), \(item.server.address)" + (item.server.status >= 400 ? ", answers \(item.server.status)" : ""))
        .accessibilityAction(named: "Open", action)
        .accessibilityIdentifier("startPage.server.\(item.server.port)")
    }
}

/// A compact row's trailing end: the HTTP status when 400 or above, and Switch to Tab when a
/// tab already shows the server.
struct StartPageServerStatus: View {
    var server: LocalServer
    var switchTab: (() -> Void)?
    var body: some View {
        HStack(spacing: 5) {
            // A server that answers well says nothing (`mac-start-page-look`).
            if server.status >= 400 {
                Circle().fill(Color.orange).frame(width: 6, height: 6).accessibilityHidden(true)
                Text("\(server.status)").font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary)
            }
            if let switchTab {
                Spacer(minLength: 6)
                Button("Switch to Tab", action: switchTab)
                    .buttonStyle(.plain).font(.system(size: NewTabTokens.secondary, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("startPage.server.\(server.port).switch")
            }
        }
    }
}

private struct StartPageGridCardKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Inside a Grid card: content lays out for half the column (D7).
    var startPageGridCard: Bool {
        get { self[StartPageGridCardKey.self] }
        set { self[StartPageGridCardKey.self] = newValue }
    }
}
