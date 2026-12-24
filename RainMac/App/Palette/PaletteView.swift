// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// The palette: a search field, scopes for ⌘P, sections of rows and a key-hint footer.
/// Each part is its own view (the SwiftUI structure rule).
struct PaletteView: View {
    @Bindable var state: PaletteState
    var onChoose: (PaletteItem) -> Void
    var onToggleMedia: (UUID) -> Void
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // The search field is AppKit (`PalettePanelController`), above this view, so the
            // keyboard is the field editor's: it takes focus deterministically.
            if state.kind == .sessionsAndTabs { PaletteScopeBar(state: state) }
            PaletteList(state: state, onChoose: onChoose, onToggleMedia: onToggleMedia)
            Divider().opacity(0.4)
            PaletteFooter(kind: state.kind, media: state.selectedMedia, playPause: state.playPauseTarget)
        }
        .onExitCommand(perform: onClose)
    }
}


private struct PaletteScopeBar: View {
    @Bindable var state: PaletteState

    var body: some View {
        HStack(spacing: 6) {
            ForEach(PaletteScope.allCases) { scope in
                Button { state.scope = scope } label: {
                    HStack(spacing: 5) {
                        Text(scope.rawValue)
                        KeycapLabel(keys: scope.surfaceKey.glyphs, compact: true)
                    }
                }
                .buttonStyle(PaletteChipStyle(selected: state.scope == scope))
                .help(scope.surfaceKey.tooltip)
                .accessibilityLabel(scope.rawValue)
                .accessibilityAddTraits(state.scope == scope ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }
}

/// A scope chip (`mac-controls`): a 24 pt capsule, quiet until hovered, the selected wash when
/// chosen.
private struct PaletteChipStyle: ButtonStyle {
    var selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        PaletteChip(label: configuration.label, selected: selected, pressed: configuration.isPressed)
    }
}

private struct PaletteChip<Label: View>: View {
    var label: Label
    var selected: Bool
    var pressed: Bool
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let step: ChromeTokens.Control.Wash? = selected || pressed ? .pressed : hovering ? .hover : nil
        label
            .font(.system(size: ChromeTokens.Control.fontDetail, weight: .medium))
            .padding(.leading, ChromeTokens.Control.padChip)
            .padding(.trailing, 4)
            .frame(height: ChromeTokens.Control.small)
            .background(Capsule().fill(step.map { Color(nsColor: ChromeTokens.Control.wash($0, dark: scheme == .dark)) } ?? .clear))
            .foregroundStyle(selected ? .primary : .secondary)
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }
}

private struct PaletteList: View {
    @Bindable var state: PaletteState
    var onChoose: (PaletteItem) -> Void
    var onToggleMedia: (UUID) -> Void

    var body: some View {
        let sections = state.sections
        let selectedID = state.selectedItem?.id
        let playPauseTargetID = state.playPauseTarget?.id
        if sections.isEmpty {
            Text(state.query.isEmpty ? "Nothing to show" : "No matches")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(sections) { section in
                            PaletteSectionHeader(title: section.title)
                            ForEach(section.items) { item in
                                PaletteRow(item: item, section: section.title, selected: item.id == selectedID,
                                           playPauseTargetID: playPauseTargetID, onToggleMedia: onToggleMedia)
                                    .id(item.id)
                                    .onTapGesture { onChoose(item) }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .onChange(of: selectedID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }
}

private struct PaletteSectionHeader: View {
    var title: String
    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct PaletteRow: View {
    var item: PaletteItem
    var section: String
    var selected: Bool
    /// The Now Playing row ⌥P acts on, whose button says so.
    var playPauseTargetID: UUID?
    var onToggleMedia: (UUID) -> Void

    var body: some View {
        HStack(spacing: 10) {
            PaletteRowIcon(item: item)
            Text(title).font(.system(size: ChromeTokens.Control.fontLabel)).lineLimit(1)
            if let detail {
                Text(detail).font(.system(size: ChromeTokens.Control.fontDetail)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            if case let .command(command) = item, !command.keys.isEmpty {
                KeycapLabel(keys: command.keys.joined())
            }
            if case let .nowPlaying(row) = item {
                PaletteMediaButton(row: row, isPlayPauseTarget: row.id == playPauseTargetID, onToggle: onToggleMedia)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: ChromeTokens.Control.listRow)
        .foregroundStyle(.primary)
        .background(PaletteRowWash(selected: selected))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, detail, media].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityIdentifier("palette.row")
        .modifier(PaletteMediaAction(item: item, onToggle: onToggleMedia))
    }

    private var media: String? {
        guard case let .nowPlaying(row) = item else { return nil }
        return row.playing ? "Playing" : "Paused"
    }

    private var title: String {
        switch item {
        case let .session(session): session.name
        case let .tab(tab, _): tab.title.isEmpty ? (tab.host.isEmpty ? "New Tab" : tab.host) : tab.title
        case let .command(command): command.title
        case let .nowPlaying(row): row.title.isEmpty ? (row.tab.host.isEmpty ? "New Tab" : row.tab.host) : row.title
        case let .more(_, count): count == 1 ? "1 more tab" : "\(count) more tabs"
        }
    }

    private var detail: String? {
        switch item {
        case let .session(session): session.tabs.count == 1 ? "1 tab" : "\(session.tabs.count) tabs"
        case let .tab(tab, _): tab.host.isEmpty ? nil : tab.host
        // Under its own menu's header the menu name would only repeat it.
        case let .command(command): command.menu == section ? nil : command.menu
        case let .nowPlaying(row): [row.tab.host, row.session].filter { !$0.isEmpty }.joined(separator: " · ")
        case .more: nil
        }
    }
}

private struct PaletteRowIcon: View {
    var item: PaletteItem
    var body: some View {
        // Commands carry their shortcut on the right instead of an icon.
        Image(systemName: symbol ?? "circle")
            .font(.system(size: 12, weight: .medium))
            .frame(width: 18)
            .opacity(symbol == nil ? 0 : 0.8)
    }
    private var symbol: String? {
        switch item {
        case let .session(session): session.space.symbol
        case .tab: "globe"
        case .command: nil
        case let .nowPlaying(row): !row.playing ? "speaker.fill" : row.audible ? "speaker.wave.2.fill" : "speaker.slash.fill"
        case .more: "ellipsis"
        }
    }
}

/// The selected row's neutral wash (`mac-controls`), not the accent colour.
private struct PaletteRowWash: View {
    var selected: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        RoundedRectangle(cornerRadius: ChromeTokens.Control.radius, style: .continuous)
            .fill(selected ? Color(nsColor: ChromeTokens.Control.wash(.pressed, dark: scheme == .dark)) : .clear)
    }
}

/// A Now Playing row's Play or Pause, without leaving the palette (D2).
private struct PaletteMediaButton: View {
    var row: PaletteNowPlaying
    var isPlayPauseTarget: Bool
    var onToggle: (UUID) -> Void
    var body: some View {
        Button { onToggle(row.id) } label: {
            Image(systemName: row.playing ? "pause.fill" : "play.fill")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(isPlayPauseTarget ? "\(row.playing ? "Pause" : "Play") (\(SurfaceKeys.playPause.glyphs))"
                                : (row.playing ? "Pause" : "Play"))
    }
}

/// VoiceOver reaches the row's Play or Pause as an action of the row.
private struct PaletteMediaAction: ViewModifier {
    var item: PaletteItem
    var onToggle: (UUID) -> Void
    func body(content: Content) -> some View {
        if case let .nowPlaying(row) = item {
            content.accessibilityAction(named: row.playing ? "Pause" : "Play") { onToggle(row.id) }
        } else {
            content
        }
    }
}

private struct PaletteFooter: View {
    var kind: PaletteKind
    /// The selected Now Playing row, whose Space plays or pauses it.
    var media: PaletteNowPlaying?
    /// The Now Playing row ⌥P plays or pauses.
    var playPause: PaletteNowPlaying?
    var body: some View {
        HStack(spacing: 14) {
            Spacer()
            if let row = media ?? playPause {
                PaletteHint(keys: media == nil ? SurfaceKeys.playPause.glyphs : "Space", label: row.playing ? "Pause" : "Play")
            }
            if kind == .sessionsAndTabs { PaletteHint(keys: "⇥", label: "Scope") }
            PaletteHint(keys: "↑↓", label: "Move")
            PaletteHint(keys: "↩", label: kind == .commands ? "Run" : "Open")
            PaletteHint(keys: "esc", label: "Close")
        }
        .padding(.horizontal, 14)
        .frame(height: ChromeTokens.Control.listRow)
    }
}

private struct PaletteHint: View {
    var keys: String
    var label: String
    var body: some View {
        HStack(spacing: 5) {
            Text(label).font(.system(size: ChromeTokens.Control.fontCaption)).foregroundStyle(.secondary)
            KeycapLabel(keys: keys)
        }
    }
}
