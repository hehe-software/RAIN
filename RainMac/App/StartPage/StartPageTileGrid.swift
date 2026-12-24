// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// Favorites and Frequently Visited: icon tiles, 8, 16 or 32 by size (`mac-start-page-look`).
struct StartPageTileGrid: View {
    var section: StartPageSection
    var items: [StartPageFavorite]
    var model: StartPageModel
    var size: StartPageSize

    private var visibleItems: [StartPageFavorite] {
        Array(items.prefix(NewTabTokens.tiles(size)))
    }

    var body: some View {
        if items.isEmpty {
            StartPageEmptyLine(text: section == .favorites ? "Bookmark a page with ⌘D to add it here."
                                                           : "Sites you visit often show here, one per site.", model: model)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: ChromeTokens.startTile + 16, maximum: ChromeTokens.startTile + 16),
                                         spacing: ChromeTokens.startTileGap, alignment: .top)],
                      alignment: .leading, spacing: ChromeTokens.space20) {
                ForEach(visibleItems) { item in
                    StartPageTile(item: item, model: model)
                }
            }
            // A caption is wider than its plate: pulled back so the first plate stands under the title.
            .padding(.leading, -8)
        }
    }
}

struct StartPageTile: View {
    var item: StartPageFavorite
    var model: StartPageModel
    @State private var hovered = false
    var body: some View {
        Button {
            if NSEvent.modifierFlags.contains(.command) { model.openInNewTab(item.url) } else { model.open(item.url) }
        } label: {
            VStack(spacing: ChromeTokens.Control.gap) {
                StartPageSiteIcon(item: item, image: model.favicon(for: item.url), hovered: hovered)
                    .frame(width: ChromeTokens.startTile, height: ChromeTokens.startTile)
                    .modifier(StartPageSurface(image: model.background != nil, radius: ChromeTokens.radiusStartTile, hovered: hovered))
                Text(item.title).font(.system(size: ChromeTokens.startCaption)).lineLimit(1)
                    .truncationMode(.tail).frame(width: ChromeTokens.startTile + 16, alignment: .top)
                    .foregroundStyle(.primary)
            }
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .startPageFocusRing(model, .tile(item.id), radius: ChromeTokens.radiusStartTile)
        .dimmed(model, lit: model.matches(title: item.title, host: item.host))
        .accessibilityLabel(item.title + ", " + item.host)
        .contextMenu {
            Button("Open") { model.open(item.url) }
            Button("Open in New Tab") { model.openInNewTab(item.url) }
        }
    }
}

struct StartPageSiteIcon: View {
    var item: StartPageFavorite
    var image: NSImage?
    var hovered = false
    @Environment(\.startPageReducedMotion) private var reduceMotion
    var body: some View {
        Group {
            if let image {
                let size = min(ChromeTokens.startFavicon, min(image.size.width, image.size.height) * 2)
                Image(nsImage: image).resizable().scaledToFit().frame(width: size, height: size)
                    .transition(.opacity)
            } else {
                StartPageMonogram(host: item.url.host ?? item.host)
                    .transition(.opacity)
            }
        }
        .animation(StartPageMotion.layout(reduceMotion), value: image)
    }
}

private struct StartPageMonogram: View {
    let host: String

    var body: some View {
        Group {
            if SiteMonogram.usesGlobe(host) {
                Image(systemName: "globe").font(.system(size: 27))
            } else {
                Text(SiteMonogram.letter(for: host)).font(.system(size: 30, weight: .semibold))
            }
        }
        .foregroundStyle(Color(nsColor: .labelColor).opacity(0.85))
        .frame(width: ChromeTokens.startTile, height: ChromeTokens.startTile)
        .accessibilityHidden(true)
    }
}
