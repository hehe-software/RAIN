// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import SwiftUI

/// What the Local Servers grid shows; the Library feeds it after each load.
@Observable @MainActor
final class LocalServersGridModel {
    var servers: [LocalServerTileItem] = []
    var icons: [UUID: NSImage] = [:]
    /// A search narrows the list: the caption then counts matches, not every server.
    var filtered = false
    var onOpen: (UUID, Bool) -> Void = { _, _ in }
    var onCopy: (UUID) -> Void = { _ in }
    var onShowAll: () -> Void = {}
}

struct LocalServerTileItem: Identifiable, Equatable {
    let id: UUID
    let server: LocalServer

    init(id: UUID, server: LocalServer) { self.id = id; self.server = server }
    init(server: LocalServer) { self.init(id: Self.id(port: server.port), server: server) }

    /// A stable id per port keeps a selection across refreshes.
    static func id(port: Int) -> UUID {
        UUID(uuidString: String(format: "5E7E7000-0000-4000-8000-%012d", port)) ?? UUID()
    }

    /// The page title, else the framework, else the port: never "localhost" twice.
    var title: String { server.title ?? server.framework ?? "Port \(server.port)" }
    var help: String {
        let status = server.status >= 400 ? "answers \(server.status)" : nil
        return [server.title, server.url.absoluteString, server.framework, status].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Local Servers as big tiles, in the start page's Favorites style.
struct LocalServersGrid: View {
    var model: LocalServersGridModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ChromeTokens.space20) {
                Text(model.filtered ? (model.servers.count == 1 ? "1 match" : "\(model.servers.count) matches")
                     : (model.servers.count == 1 ? "1 server running on this Mac" : "\(model.servers.count) servers running on this Mac"))
                    .font(.system(size: ChromeTokens.startCaption)).foregroundStyle(.secondary)
                // A tile is wider than its icon: pulled back so the first icon stands on the margin.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: LocalServerTile.width, maximum: LocalServerTile.width),
                                             spacing: ChromeTokens.space20, alignment: .top)],
                          alignment: .leading, spacing: ChromeTokens.space24) {
                    ForEach(model.servers) { item in
                        LocalServerTile(item: item, icon: model.icons[item.id], model: model)
                    }
                }
                .padding(.leading, -(LocalServerTile.width - LocalServerTile.icon) / 2)
            }
            // From the page's leading margin, under the header's title, as the other sections'
            // cards are: centred at 980 the grid started mid-window on a wide one.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, ChromeTokens.Arc.libraryMargin)
            .padding(.vertical, ChromeTokens.space20)
        }
        .accessibilityIdentifier("serversGrid")
    }
}

struct LocalServerTile: View {
    static let width: CGFloat = 96
    static let icon: CGFloat = 72
    var item: LocalServerTileItem
    var icon: NSImage?
    var model: LocalServersGridModel
    @State private var hovered = false
    var body: some View {
        Button {
            model.onOpen(item.id, NSEvent.modifierFlags.contains(.command))
        } label: {
            VStack(spacing: ChromeTokens.space8) {
                LocalServerIcon(item: item, image: icon, size: Self.icon)
                    .scaleEffect(hovered ? 1.04 : 1)
                    .brightness(hovered ? 0.04 : 0)
                VStack(spacing: 2) {
                    // Two lines kept for every title, so a row of tiles has its addresses on one line.
                    Text(item.title).font(.system(size: 12, weight: .medium))
                        .lineLimit(2, reservesSpace: true).multilineTextAlignment(.center).foregroundStyle(.primary)
                    Text(item.server.address).font(.system(size: 11).monospacedDigit())
                        .lineLimit(1).foregroundStyle(.secondary)
                }
                .frame(width: Self.width)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: Motion.reduceMotion ? 0 : 0.15), value: hovered)
        .help(item.help)
        .accessibilityLabel("\(item.title), \(item.server.address)")
        .accessibilityHint(item.server.framework ?? "")
        .contextMenu {
            Button("Open") { model.onOpen(item.id, false) }
            Button("Open in New Tab") { model.onOpen(item.id, true) }
            Divider()
            Button("Copy Address") { model.onCopy(item.id) }
        }
    }
}

/// A server's site icon on a tile, or a colored letter tile when it has none. The color
/// follows the framework, so a Vite app and a Django API read apart at a glance.
struct LocalServerIcon: View {
    var item: LocalServerTileItem
    var image: NSImage?
    var size: CGFloat
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        ZStack {
            if let image {
                shape.fill(Color.primary.opacity(scheme == .dark ? 0.10 : 0.06))
                let vector = !image.representations.contains { $0 is NSBitmapImageRep }
                if !vector, Self.pixelWidth(image) >= 96 {
                    Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size).clipShape(shape)
                } else {
                    // A small bitmap stays at most twice its size: no blurry blow-ups.
                    let side = vector ? size * 0.55 : min(size * 0.5, max(16, image.size.width * 2))
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit().frame(width: side, height: side)
                }
            } else {
                let color = Self.color(for: item)
                shape.fill(LinearGradient(colors: [Color(nsColor: color.blended(withFraction: 0.14, of: .white) ?? color),
                                                   Color(nsColor: color)], startPoint: .top, endPoint: .bottom))
                if item.server.title == nil && item.server.framework == nil {
                    // An untitled server reads by its port.
                    Text(String(item.server.port))
                        .font(.system(size: size * 0.24, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                } else {
                    Text(Self.letter(for: item.title))
                        .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.3 : 0.12), radius: 2, y: 1)
        .accessibilityHidden(true)
    }

    static func pixelWidth(_ image: NSImage) -> Int {
        image.representations.map(\.pixelsWide).max().flatMap { $0 > 0 ? $0 : nil } ?? Int(image.size.width)
    }

    static func letter(for title: String) -> String {
        title.first(where: \.isLetter).map { String($0).uppercased() } ?? (title.first(where: \.isNumber).map(String.init) ?? "•")
    }

    /// Deep enough for a white letter in both appearances (about 4.5:1 or better).
    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    private static let purple = rgb(0x7B3FD6), gray = rgb(0x5E5E66), green = rgb(0x1F7A3A), orange = rgb(0xB8530C)
    private static let teal = rgb(0x0B6E78), indigo = rgb(0x4840C4), red = rgb(0xC2302A), pink = rgb(0xB0185A)
    private static let blue = rgb(0x0B5CC4), brown = rgb(0x7A5230)

    static func color(for item: LocalServerTileItem) -> NSColor {
        let byFramework: [String: NSColor] = [
            "Vite": purple, "Next.js": gray, "Nuxt": green, "SvelteKit": orange, "Astro": orange, "Remix": indigo,
            "React Router": red, "Angular": red, "Storybook": pink, "Django": green, "Flask": gray, "Uvicorn": teal,
            "Rails": red, "Express": gray, ".NET": indigo, "PHP": indigo, "Python": blue, "Ollama": gray,
            "MinIO": red, "MinIO Console": red,
        ]
        if let framework = item.server.framework, let color = byFramework[framework] { return color }
        let palette = [blue, indigo, teal, orange, pink, green, purple, brown]
        let seed = item.title.unicodeScalars.reduce(UInt32(item.server.port)) { ($0 &* 31) &+ $1.value }
        return palette[Int(seed % UInt32(palette.count))]
    }
}

/// The toolbar button's popover: the servers as rows, and the way to the full page.
struct LocalServersPopover: View {
    var model: LocalServersGridModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Local Servers").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(model.servers.count) running").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 6)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.servers) { item in
                        LocalServerRow(item: item, icon: model.icons[item.id], model: model)
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            Divider().padding(.top, 6)
            LocalServersShowAll(model: model)
        }
        .frame(width: 300)
        .accessibilityIdentifier("localServersPopover")
    }
}

/// A popover row's highlight: the same rounded fill under the pointer and under keyboard
/// focus, in place of the system's square ring around a plain button (`mac-sidebar-details`).
private struct PopoverRowHighlight: ViewModifier {
    var hovered: Bool
    var focused: Bool
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(focused ? 0.12 : hovered ? 0.08 : 0)))
            .contentShape(Rectangle())
    }
}

private struct LocalServersShowAll: View {
    var model: LocalServersGridModel
    @State private var hovered = false
    @FocusState private var focused: Bool
    var body: some View {
        Button { model.onShowAll() } label: {
            HStack {
                Text("Show All Local Servers")
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .modifier(PopoverRowHighlight(hovered: hovered, focused: focused))
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .onHover { hovered = $0 }
        .font(.system(size: 13))
        .padding(.horizontal, 6).padding(.vertical, 5)
    }
}

private struct LocalServerRow: View {
    var item: LocalServerTileItem
    var icon: NSImage?
    var model: LocalServersGridModel
    @State private var hovered = false
    @FocusState private var focused: Bool
    /// The address, then the framework when the title doesn't already say it. On its own at the
    /// row's end the framework was cut to one letter by a long title.
    private var detail: String {
        guard let framework = item.server.framework, framework != item.title else { return item.server.address }
        return "\(item.server.address) · \(framework)"
    }
    var body: some View {
        Button { model.onOpen(item.id, NSEvent.modifierFlags.contains(.command)) } label: {
            HStack(spacing: 10) {
                LocalServerIcon(item: item, image: icon, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(detail).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .modifier(PopoverRowHighlight(hovered: hovered, focused: focused))
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .onHover { hovered = $0 }
        .help(item.help)
        .accessibilityLabel("\(item.title), \(detail)")
        .contextMenu {
            Button("Open in New Tab") { model.onOpen(item.id, true) }
            Button("Copy Address") { model.onCopy(item.id) }
        }
    }
}
