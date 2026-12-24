// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// The control room (`mac-new-tab-page` D14): optional sections built only on what Rain
/// already tracks. Each reads its source when drawn; `controlRevision` redraws them.

struct StartPageNowPlayingSection: View {
    var model: StartPageModel
    var size: StartPageSize

    var body: some View {
        let _ = model.controlRevision
        let rows = model.controlRoom.nowPlaying()
        if rows.isEmpty {
            StartPageEmptyLine(text: "Sound and video playing in your tabs show here.", model: model)
        } else {
            VStack(spacing: 0) {
                ForEach(rows.prefix(size == .small ? 1 : size == .medium ? 2 : 4)) { row in
                    StartPageRow(title: row.title, subtitle: [row.tab.host, row.playing ? nil : "Paused"].compactMap { $0 }.joined(separator: " · "),
                                 lit: model.matches(title: row.title, host: row.tab.host), model: model,
                                 action: { model.controlRoom.goToTab(row.tab) }) {
                        Image(systemName: row.audible ? "speaker.wave.2.fill" : "play.rectangle")
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                    } trailing: {
                        HStack(spacing: 8) {
                            Button { model.controlRoom.toggleMedia(row.id); model.controlRevision &+= 1 } label: {
                                Image(systemName: row.playing ? "pause.fill" : "play.fill").frame(width: 24, height: 24)
                            }
                            .buttonStyle(StartPageWashStyle())
                            .accessibilityLabel(row.playing ? "Pause" : "Play")
                            Button("Go to Tab") { model.controlRoom.goToTab(row.tab) }
                                .buttonStyle(StartPageCapsuleStyle())
                        }
                    }
                    .startPageFocusRing(model, .nowPlaying(row.id), radius: ChromeTokens.Control.radius)
                }
            }
        }
    }
}

struct StartPageSessionsSection: View {
    var model: StartPageModel
    var size: StartPageSize

    var body: some View {
        let _ = model.controlRevision
        let sessions = model.controlRoom.sessions()
        if size == .large {
            VStack(spacing: 0) {
                ForEach(sessions) { session in
                    StartPageRow(title: session.name, subtitle: "\(session.tabs.count) tabs", lit: model.matches(title: session.name, host: ""),
                                 model: model, action: { model.controlRoom.switchSession(session.space) }) {
                        StartPageSessionMark(session: session)
                    } trailing: {
                        if session.isCurrent { Image(systemName: "checkmark").foregroundStyle(.secondary) }
                    }
                    .startPageFocusRing(model, .session(session.id), radius: ChromeTokens.Control.radius)
                }
                newSession
            }
        } else {
            StartPageFlow(spacing: 8) {
                ForEach(sessions) { session in
                    Button { model.controlRoom.switchSession(session.space) } label: {
                        HStack(spacing: 6) {
                            StartPageSessionMark(session: session)
                            Text(session.name).font(.system(size: NewTabTokens.body, weight: session.isCurrent ? .semibold : .regular))
                            if size == .medium {
                                Text("\(session.tabs.count) tabs").font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary)
                            }
                            if session.isCurrent { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary) }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                    }
                    .buttonStyle(StartPageWashStyle())
                    .startPageFocusRing(model, .session(session.id), radius: 8)
                    .dimmed(model, lit: model.matches(title: session.name, host: ""))
                    .accessibilityLabel("\(session.name), \(session.tabs.count) tabs\(session.isCurrent ? ", current" : "")")
                }
                newSession
            }
        }
    }

    private var newSession: some View {
        Button { model.controlRoom.newSession() } label: {
            Label("New Session", systemImage: "plus").font(.system(size: NewTabTokens.body))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
        }
        .buttonStyle(StartPageWashStyle())
        .dimmed(model, lit: false)
    }
}

private struct StartPageSessionMark: View {
    var session: PaletteSession
    var body: some View {
        Image(systemName: session.space.symbol.isEmpty ? SpacePalette.defaultSymbol : session.space.symbol)
            .font(.system(size: 12))
            .foregroundStyle(session.isCurrent ? Color(nsColor: SpaceTint.color(named: session.space.color ?? "blue")) : .secondary)
            .accessibilityHidden(true)
    }
}

struct StartPageActivitySection: View {
    var model: StartPageModel
    var size: StartPageSize

    var body: some View {
        let _ = model.controlRevision
        let counts = model.controlRoom.activity()
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            count(counts.awake, "awake")
            count(counts.asleep, "asleep")
            count(counts.playing, "playing")
            if size != .small {
                Text("Asleep tabs wake when you open them.").font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Open Tab Activity") { model.controlRoom.openTabActivity() }
                    .buttonStyle(StartPageCapsuleStyle())
                    .startPageFocusRing(model, .activity, radius: 12)
            }
        }
        .dimmed(model, lit: false)
        .accessibilityElement(children: .combine)
    }

    private func count(_ value: Int, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(value)").font(.system(size: 17, weight: .semibold).monospacedDigit())
            Text(label).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary)
        }
    }
}

struct StartPageDownloadsSection: View {
    var model: StartPageModel
    var size: StartPageSize

    var body: some View {
        let items = model.downloads()
        if items.isEmpty {
            StartPageEmptyLine(text: "Files you download show here while they arrive.", model: model)
        } else {
            VStack(spacing: 0) {
                ForEach(items.prefix(size == .small ? 1 : size == .medium ? 3 : 5)) { item in
                    StartPageDownloadRow(item: item, model: model)
                }
            }
        }
    }
}

private struct StartPageDownloadRow: View {
    var item: DownloadItem
    var model: StartPageModel

    private var detail: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        if item.phase.isActive, let expected = item.expectedBytes, expected > 0 {
            return "\(formatter.string(fromByteCount: item.receivedBytes)) of \(formatter.string(fromByteCount: expected))"
        }
        return item.phase.label
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc").font(.system(size: 13)).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(item.name).font(.system(size: NewTabTokens.body)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(detail).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary)
                }
                if item.phase.isActive, let expected = item.expectedBytes, expected > 0 {
                    ProgressView(value: Double(item.receivedBytes), total: Double(expected)).controlSize(.small)
                }
            }
            if item.phase.isActive {
                Button { model.onCancelDownload?(item.id) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).accessibilityLabel("Cancel \(item.name)")
            } else if item.phase == .completed {
                Button { model.onRevealDownload?(item) } label: { Image(systemName: "magnifyingglass.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Show in Finder").accessibilityLabel("Show \(item.name) in Finder")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .dimmed(model, lit: model.matches(title: item.name, host: ""))
    }
}

/// Lays chips out in lines, wrapping at the width it is given.
struct StartPageFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { y += line + spacing; x = 0; line = 0 }
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(width, widest), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { y += line + spacing; x = bounds.minX; line = 0 }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            line = max(line, size.height)
        }
    }
}
