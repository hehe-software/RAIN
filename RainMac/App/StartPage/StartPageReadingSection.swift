// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// Reading List on the page (`mac-new-tab-page` D11): unread items with an excerpt, a picture,
/// the reading time and the date added. A row opens the page; Reader opens it in Reader.
struct StartPageReadingSection: View {
    var model: StartPageModel
    var size: StartPageSize
    @Environment(\.startPageGridCard) private var card
    @Environment(\.startPageNarrow) private var narrow

    private var items: [StartPageReadingItem] {
        Array(model.reading.prefix(NewTabTokens.readingItems(size)))
    }

    var body: some View {
        if model.reading.isEmpty {
            StartPageEmptyLine(text: "Pages you add with ⇧⌘D show here to read.", model: model)
        } else {
            // Cells, two across: a picture, the title and where it is from. The date added and
            // the Reader button are in the cell's menu (`mac-start-page-look`; these were full-width
            // text rows between hairlines).
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: NewTabTokens.readingGap, alignment: .top),
                                     count: card || narrow ? 1 : 2),
                      alignment: .leading, spacing: NewTabTokens.tileGap) {
                ForEach(items) { item in
                    StartPageReadingRow(item: item, model: model)
                }
            }
            // The cells' pictures line up with the header; their hover wash reaches past it.
            .padding(.horizontal, -8)
        }
    }
}

struct StartPageReadingRow: View {
    var item: StartPageReadingItem
    var model: StartPageModel
    @State private var picture: NSImage?

    init(item: StartPageReadingItem, model: StartPageModel) {
        self.item = item
        self.model = model
        // A picture already decoded draws at once (see `StartPageImages`).
        _picture = State(initialValue: item.thumbnail.flatMap { StartPageImages.cached(data: $0, maxPixels: 480) })
    }

    private var meta: String {
        var parts = [item.host]
        if let minutes = item.minutes { parts.append("\(minutes) min read") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme

    private func open() {
        if NSEvent.modifierFlags.contains(.command) { model.openInNewTab(item.url) } else { model.open(item.url) }
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .center, spacing: 14) {
                StartPageReadingPicture(item: item, picture: picture, model: model)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.system(size: NewTabTokens.body, weight: .semibold)).lineLimit(2)
                        .multilineTextAlignment(.leading).foregroundStyle(.primary)
                    if !item.summary.isEmpty {
                        Text(item.summary).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(meta).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: NewTabTokens.tileRadius, style: .continuous)
                .fill(hovered ? Color(nsColor: ChromeTokens.Control.wash(.hover, dark: scheme == .dark)) : .clear))
            .contentShape(RoundedRectangle(cornerRadius: NewTabTokens.tileRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .startPageFocusRing(model, .reading(item.id), radius: NewTabTokens.tileRadius)
        .dimmed(model, lit: model.matches(title: item.title, host: item.host))
        .contextMenu {
            Button("Open") { model.open(item.url) }
            Button("Open in New Tab") { model.openInNewTab(item.url) }
            Button("Open in Reader") { model.onOpenReader?(item.url) }
            if item.created > .distantPast {
                Divider()
                Text("Added " + item.created.formatted(.relative(presentation: .named, unitsStyle: .wide)))
            }
        }
        .accessibilityLabel([item.title, item.host, item.minutes.map { "\($0) minute read" }].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAction(named: "Open in Reader") { model.onOpenReader?(item.url) }
        .accessibilityIdentifier("startPage.reading.\(item.id.uuidString)")
        .task(id: item.thumbnail) {
            guard let data = item.thumbnail else { picture = nil; return }
            picture = await StartPageImages.picture(data: data, maxPixels: 480)
        }
    }
}

/// A cell's square picture: the page's own, else the site's icon on a plate.
private struct StartPageReadingPicture: View {
    var item: StartPageReadingItem
    var picture: NSImage?
    var model: StartPageModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: NewTabTokens.pictureRadius, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
            if let picture {
                Image(nsImage: picture).resizable().scaledToFill()
            } else {
                StartPageFavicon(url: item.url, model: model, side: 28)
            }
        }
        .frame(width: NewTabTokens.readingCell, height: NewTabTokens.readingCell)
        .clipShape(RoundedRectangle(cornerRadius: NewTabTokens.pictureRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: NewTabTokens.pictureRadius, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// The window's favicon for `url`, or its monogram.
struct StartPageFavicon: View {
    var url: URL
    var model: StartPageModel
    var side: CGFloat = 14
    var body: some View {
        Group {
            if let image = model.favicon(for: url) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                SiteMonogramView(host: url.host ?? "")
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}
