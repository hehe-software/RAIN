// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// A section's content at its size, and the rules for when a section shows, is empty, what
/// and where "Title ›" leads (`mac-new-tab-page` D6).
struct StartPageSectionContent: View {
    var section: StartPageSection
    var model: StartPageModel
    var size: StartPageSize
    var compact: Bool

    var body: some View {
        switch section {
        case .localServers: StartPageServersSection(model: model, size: size, compact: compact)
        case .playlist: StartPagePlaylistShelf(model: model, size: size, compact: compact)
        case .readingList: StartPageReadingSection(model: model, size: size)
        case .favorites: StartPageTileGrid(section: section, items: model.favorites, model: model, size: size)
        case .frequentlyVisited: StartPageTileGrid(section: section, items: model.suggestions, model: model, size: size)
        case .recentlyClosed: StartPageRecentlyClosedSection(model: model, size: size)
        case .nowPlaying: StartPageNowPlayingSection(model: model, size: size)
        case .sessions: StartPageSessionsSection(model: model, size: size)
        case .tabActivity: StartPageActivitySection(model: model, size: size)
        case .downloads: StartPageDownloadsSection(model: model, size: size)
        case .boards, .notes: EmptyView()
        }
    }

    /// Whether a shown section takes a place on the page at all (D6, D8).
    @MainActor
    static func shows(_ section: StartPageSection, model: StartPageModel) -> Bool {
        switch section {
        case .localServers: return !model.isPrivate && model.settings.hasSeenServers
        case .playlist: return PlaylistAvailability.isEnabled
        case .nowPlaying: return !model.controlRoom.nowPlaying().isEmpty
        case .downloads: return !model.downloads().isEmpty
        case .boards, .notes: return false
        default: return true
        }
    }

    @MainActor
    static func isEmpty(_ section: StartPageSection, model: StartPageModel) -> Bool {
        switch section {
        case .localServers: return LocalServersMonitor.shared.servers.isEmpty
        case .playlist: return model.playlist.isEmpty
        case .readingList: return model.reading.isEmpty
        case .favorites: return model.favorites.isEmpty
        case .frequentlyVisited: return model.suggestions.isEmpty
        case .recentlyClosed: return model.recentlyClosed.isEmpty
        case .nowPlaying: return model.controlRoom.nowPlaying().isEmpty
        case .sessions: return model.controlRoom.sessions().isEmpty
        case .tabActivity: return false
        case .downloads: return model.downloads().isEmpty
        case .boards, .notes: return true
        }
    }

    /// "Title ›" opens the whole list.
    @MainActor
    static func showAll(_ section: StartPageSection, model: StartPageModel) {
        switch section {
        case .localServers: model.onShowLibrary?(.servers)
        case .playlist: model.onShowPlaylist?()
        case .readingList: model.onShowLibrary?(.readingList)
        case .favorites: model.onShowLibrary?(.bookmarks)
        case .frequentlyVisited, .recentlyClosed: model.onShowLibrary?(.history)
        case .tabActivity, .nowPlaying: model.onShowLibrary?(.activity)
        case .downloads: model.onShowLibrary?(.downloads)
        case .sessions, .boards, .notes: break
        }
    }
}

/// One quiet line in place of a section's items (D6).
struct StartPageEmptyLine: View {
    var text: String
    var model: StartPageModel
    var body: some View {
        Text(text)
            .font(.system(size: NewTabTokens.body))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .dimmed(model, lit: false)
    }
}

/// A list row with an icon slot, a title and a second line: Recently Closed, the compact
/// forms of servers and Playlist, the control room.
struct StartPageRow<Leading: View, Trailing: View>: View {
    var title: String
    var subtitle: String
    var lit: Bool
    var model: StartPageModel
    var action: () -> Void
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                leading().frame(minWidth: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: NewTabTokens.body)).foregroundStyle(.primary).lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: ChromeTokens.Control.radius))
        }
        .buttonStyle(StartPageWashStyle())
        .dimmed(model, lit: lit)
        .accessibilityLabel(subtitle.isEmpty ? title : "\(title), \(subtitle)")
    }
}

extension DownloadPhase {
    var isActive: Bool { self == .inProgress }
}
