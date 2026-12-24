// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import ImageIO
import SwiftUI

/// Playlist on the page (`mac-new-tab-page` D9, `mac-start-page-customize`): a shelf of 16:9
/// pictures with progress and the time left, at every size; rows only in a narrow pane. Copy never says download, offline, save, cache, sync or "for later".
struct StartPagePlaylistShelf: View {
    var model: StartPageModel
    var size: StartPageSize
    var compact: Bool
    @Environment(\.startPageGridCard) private var card

    private var items: [PlaylistItem] {
        // A Grid card is half the column unless Large: one row's worth there.
        Array(model.playlist.prefix(NewTabTokens.shelfItems(card && size != .large ? .small : size)))
    }

    var body: some View {
        if model.playlist.isEmpty {
            StartPageEmptyLine(text: "Videos you add to your Playlist show here, ready to continue.", model: model)
        } else if compact {
            VStack(spacing: 0) {
                ForEach(items, id: \.id) { item in
                    StartPageRow(title: item.title, subtitle: StartPagePlaylistText.detail(item), lit: lit(item), model: model,
                                 action: { model.play(item) }) {
                        StartPageArtwork(url: item.artworkURL, progress: StartPagePlaylistText.progress(item))
                            .frame(width: 56, height: 32)
                    } trailing: { EmptyView() }
                    .startPageFocusRing(model, .playlist(item.id), radius: ChromeTokens.Control.radius)
                    .contextMenu { StartPagePlaylistMenu(item: item, model: model) }
                }
            }
        } else {
            // Four across the column; in a Grid card, as many as fit at a card's natural width.
            LazyVGrid(columns: card
                        ? [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: NewTabTokens.shelfCardGap, alignment: .top)]
                        : Array(repeating: GridItem(.flexible(), spacing: NewTabTokens.shelfCardGap, alignment: .top), count: 4),
                      alignment: .leading, spacing: 20) {
                ForEach(items, id: \.id) { item in
                    StartPagePlaylistCard(item: item, model: model, lit: lit(item))
                }
            }
        }
    }

    private func lit(_ item: PlaylistItem) -> Bool {
        model.matches(title: item.title, host: item.pageURL.map(AddressResolver.hostForDisplay) ?? "")
    }
}

enum StartPagePlaylistText {
    /// Watched share, 0…1; nil when it never started or has no duration.
    static func progress(_ item: PlaylistItem) -> Double? {
        guard let duration = item.duration, duration > 0, item.lastPosition > 0 else { return nil }
        return min(1, item.lastPosition / duration)
    }

    static func duration(_ item: PlaylistItem) -> String? {
        guard let duration = item.duration, duration > 0 else { return nil }
        return clock(duration)
    }

    /// "4:05", "42:10", "1:04:20".
    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
                             : String(format: "%d:%02d", total / 60, total % 60)
    }

    /// "18 min left", "1 h 4 min left", or "Not started".
    static func remaining(_ item: PlaylistItem) -> String {
        guard let duration = item.duration, duration > 0, item.lastPosition > 0 else { return "Not started" }
        let left = max(0, duration - item.lastPosition)
        let minutes = Int((left / 60).rounded(.up))
        if minutes >= 60 { return "\(minutes / 60) h \(minutes % 60) min left" }
        return "\(max(1, minutes)) min left"
    }

    static func detail(_ item: PlaylistItem) -> String {
        let host = item.pageURL.map(AddressResolver.hostForDisplay) ?? item.subtitle
        return [host, remaining(item)].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct StartPagePlaylistCard: View {
    var item: PlaylistItem
    var model: StartPageModel
    var lit: Bool
    @State private var hovered = false
    @Environment(\.startPageReducedMotion) private var reduceMotion

    var body: some View {
        Button { model.play(item) } label: {
            VStack(alignment: .leading, spacing: 6) {
                StartPageArtwork(url: item.artworkURL, progress: StartPagePlaylistText.progress(item))
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay(alignment: .topLeading) {
                        Image(systemName: "play.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 22, height: 22).background(Circle().fill(.black.opacity(0.45)))
                            .padding(8).opacity(hovered ? 1 : 0.85)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if let duration = StartPagePlaylistText.duration(item) {
                            Text(duration).font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.6)))
                                .padding(.trailing, 6).padding(.bottom, 9)
                        }
                    }
                    .scaleEffect(hovered && !reduceMotion ? 1.02 : 1)
                    .shadow(color: .black.opacity(hovered ? 0.25 : 0), radius: 8, y: 4)
                    .animation(StartPageMotion.layout(reduceMotion), value: hovered)
                Text(item.title).font(.system(size: NewTabTokens.body, weight: .semibold)).lineLimit(1).padding(.top, 2)
                Text(StartPagePlaylistText.detail(item)).font(.system(size: NewTabTokens.secondary))
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .startPageFocusRing(model, .playlist(item.id), radius: NewTabTokens.pictureRadius)
        .onHover { hovered = $0 }
        .dimmed(model, lit: lit)
        .contextMenu { StartPagePlaylistMenu(item: item, model: model) }
        .accessibilityLabel("Play \(item.title), \(StartPagePlaylistText.remaining(item))")
        .accessibilityIdentifier("startPage.playlist.\(item.id.uuidString)")
    }
}

struct StartPagePlaylistMenu: View {
    var item: PlaylistItem
    var model: StartPageModel
    var body: some View {
        Button("Play Here") { model.play(item) }
        if let page = item.pageURL {
            Button("Open Page") { model.open(page) }
            Button("Open Page in New Tab") { model.openInNewTab(page) }
        }
    }
}

/// A picture with a progress bar along its bottom. Files decode off the main thread; remote
/// pictures load as the Playlist window's do, off the shared cookie jar (`RainNetwork`).
struct StartPageArtwork: View {
    var url: URL?
    var progress: Double?
    @State private var image: NSImage?

    init(url: URL?, progress: Double?) {
        self.url = url
        self.progress = progress
        // A picture already decoded draws at once: no flash, and the overview's off-screen page has it.
        _image = State(initialValue: url.flatMap { $0.isFileURL ? StartPageImages.cached(fileURL: $0, maxPixels: 640) : RainNetwork.cachedImage(at: $0) })
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Rectangle().fill(Color.secondary.opacity(0.16))
            if let image {
                Image(nsImage: image).resizable().scaledToFill().transition(.opacity)
            } else if let url, !url.isFileURL {
                Color.clear
            } else {
                Image(systemName: "play.rectangle").font(.system(size: 18)).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let progress {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.35))
                        Capsule().fill(.white).frame(width: max(3, geometry.size.width * progress))
                    }
                }
                .frame(height: 3)
                .padding(.horizontal, 6).padding(.bottom, 5)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: NewTabTokens.pictureRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: NewTabTokens.pictureRadius, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url else { image = nil; return }
            if !url.isFileURL { image = RainNetwork.cachedImage(at: url) }
            let picture = url.isFileURL ? await StartPageImages.picture(fileURL: url, maxPixels: 640) : await RainNetwork.image(at: url)
            // A newer address took over while this one loaded.
            guard !Task.isCancelled else { return }
            image = picture
        }
    }
}

enum StartPageImages {
    /// Decoded pictures by source, so the page drawn again (another New Tab, the overview's
    /// off-screen picture) shows them at once. The system empties it under memory pressure.
    @MainActor private static let decoded: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    @MainActor static func cached(fileURL: URL, maxPixels: Int) -> NSImage? {
        decoded.object(forKey: "\(fileURL.path)#\(maxPixels)" as NSString)
    }

    @MainActor static func cached(data: Data, maxPixels: Int) -> NSImage? {
        decoded.object(forKey: key(data, maxPixels))
    }

    @MainActor static func picture(fileURL: URL, maxPixels: Int) async -> NSImage? {
        if let image = cached(fileURL: fileURL, maxPixels: maxPixels) { return image }
        let image = await thumbnail(fileURL: fileURL, maxPixels: maxPixels)
        if let image { decoded.setObject(image, forKey: "\(fileURL.path)#\(maxPixels)" as NSString) }
        return image
    }

    @MainActor static func picture(data: Data, maxPixels: Int) async -> NSImage? {
        if let image = cached(data: data, maxPixels: maxPixels) { return image }
        let image = await thumbnail(data: data, maxPixels: maxPixels)
        if let image { decoded.setObject(image, forKey: key(data, maxPixels)) }
        return image
    }

    /// By content, cheaply (rows build this on every redraw): the length and the last bytes,
    /// where a JPEG's coded picture differs. `Data`'s own hash reads only the shared header.
    private static func key(_ data: Data, _ maxPixels: Int) -> NSString {
        var hasher = Hasher()
        data.suffix(512).withUnsafeBytes { hasher.combine(bytes: $0) }
        return "\(data.count)#\(hasher.finalize())#\(maxPixels)" as NSString
    }

    /// ImageIO thumbnail off the main thread; only the finished image crosses back.
    static func thumbnail(fileURL: URL, maxPixels: Int) async -> NSImage? {
        let cg = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels
            ] as CFDictionary)
        }.value
        return cg.map { NSImage(cgImage: $0, size: .zero) }
    }

    static func thumbnail(data: Data, maxPixels: Int) async -> NSImage? {
        let cg = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels
            ] as CFDictionary)
        }.value
        return cg.map { NSImage(cgImage: $0, size: .zero) }
    }
}
