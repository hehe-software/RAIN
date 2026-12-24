// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFoundation
import AVKit
import SwiftUI

/// A Playlist item playing right on the New Tab (`mac-new-tab-page` D9): Rain's own player on
/// the Playlist's one playback, under the docked field, with no web page loaded. Leaving the
/// tab pauses, unless the owner started Picture in Picture.
struct StartPagePlayer: View {
    var model: StartPageModel
    var item: PlaylistItem
    var service: PlaybackService
    @Environment(\.colorScheme) private var scheme

    private var surface: StartPagePlayerSurface { model.playerSurface }
    private var owns: Bool { StartPagePlaybackOwner.shared.owns(model) }

    var body: some View {
        GeometryReader { geometry in
            let width = min(NewTabTokens.column, geometry.size.width - 2 * NewTabTokens.side)
            // 16:9, capped so the title row and a little of Up Next fit the pane (D9).
            let height = min(width * 9 / 16, max(160, geometry.size.height - NewTabTokens.contentTop - 150))
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Playlist").font(.system(size: NewTabTokens.headerSize, weight: .semibold))
                    Spacer()
                    Text("Playing on this New Tab").font(.system(size: NewTabTokens.countSize)).foregroundStyle(.secondary)
                }
                ZStack(alignment: .bottom) {
                    StartPagePlayerLayer(player: service.player, surface: surface)
                        .background(Color.black)
                    if owns {
                        StartPagePlayerControls(service: service, surface: surface, onBack: model.stopPlayingHere)
                            .environment(\.colorScheme, .dark)
                    } else {
                        // Rain's Playlist has one playback; another window took it (D9).
                        VStack(spacing: 10) {
                            Text("Playing in another window").font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                            HStack(spacing: 10) {
                                Button("Play Here") { model.play(item) }.buttonStyle(StartPageCapsuleStyle())
                                Button("Back to Page", action: model.stopPlayingHere).buttonStyle(StartPageCapsuleStyle())
                            }
                        }
                        .environment(\.colorScheme, .dark)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.6))
                    }
                }
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(scheme == .dark ? 0.4 : 0.15), radius: 16, y: 6)
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        Text([item.pageURL.map(AddressResolver.hostForDisplay), "From Playlist"].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let page = item.pageURL {
                        Button("Open Page") { model.stopPlayingHere(); model.open(page) }.buttonStyle(StartPageCapsuleStyle())
                    }
                }
                let next = model.playlist.filter { $0.id != item.id }.prefix(4)
                if !next.isEmpty {
                    Text("Up Next").font(.system(size: NewTabTokens.headerSize, weight: .semibold)).padding(.top, 8)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: NewTabTokens.shelfGap, alignment: .top), count: 4),
                              alignment: .leading, spacing: NewTabTokens.shelfGap) {
                        ForEach(Array(next), id: \.id) { upcoming in
                            StartPagePlaylistCard(item: upcoming, model: model, lit: false)
                        }
                    }
                }
            }
            .frame(width: width, alignment: .leading)
            .padding(.top, NewTabTokens.contentTop)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .onDisappear {
            // Leaving the tab pauses, unless Picture in Picture keeps it playing (D9). A page
            // that lost the playback to another window leaves it alone.
            if owns, !surface.pictureInPictureActive { service.pausePrimary(origin: "newTabLeft") }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playing \(item.title)")
        .accessibilityIdentifier("startPage.player")
    }
}

/// Which page holds the Playlist's one playback (D9).
@MainActor
@Observable
final class StartPagePlaybackOwner {
    static let shared = StartPagePlaybackOwner()
    private(set) var ownerID: ObjectIdentifier?
    /// The tab whose New Tab plays: only its sidebar row shows the playing mark.
    var sessionID: UUID?
    @ObservationIgnored private weak var owner: StartPageModel?
    var model: StartPageModel? {
        get { owner }
        set { owner = newValue; ownerID = newValue.map(ObjectIdentifier.init) }
    }
    func owns(_ model: StartPageModel) -> Bool { ownerID == ObjectIdentifier(model) && owner != nil }
}

/// The page player's layer view and Picture in Picture, owned by the page's model so a view
/// rebuild or a tab switch doesn't drop them (D9).
@MainActor
@Observable
final class StartPagePlayerSurface: NSObject, AVPictureInPictureControllerDelegate {
    @ObservationIgnored private var view: NSView?
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var possibleObservation: NSKeyValueObservation?
    private(set) var pictureInPictureActive = false
    private(set) var pictureInPicturePossible = false

    /// An `AVPlayerLayer`, not an `AVPlayerView`: only a layer gives Picture in Picture a public start.
    func view(for player: AVPlayer) -> NSView {
        if let view, let layer = view.layer?.sublayers?.first as? AVPlayerLayer {
            if layer.player !== player { layer.player = player }
            view.removeFromSuperview()
            return view
        }
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(layer)
        self.view = view
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let controller = AVPictureInPictureController(contentSource: .init(playerLayer: layer))
            controller.delegate = self
            self.controller = controller
            possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
                let possible = controller.isPictureInPicturePossible
                Task { @MainActor in self?.pictureInPicturePossible = possible }
            }
        }
        return view
    }

    func togglePictureInPicture() {
        guard let controller else { return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() } else { controller.startPictureInPicture() }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { pictureInPictureActive = true }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { pictureInPictureActive = false }
    }
}

private struct StartPagePlayerLayer: NSViewRepresentable {
    var player: AVPlayer
    var surface: StartPagePlayerSurface

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let view = surface.view(for: player)
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {}
}

private struct StartPagePlayerControls: View {
    var service: PlaybackService
    var surface: StartPagePlayerSurface
    var onBack: () -> Void
    @State private var scrubbing: Double?

    private var duration: Double { max(service.durationSeconds, 0) }
    private var time: Double { scrubbing ?? service.currentTimeSeconds }

    var body: some View {
        VStack {
            HStack {
                Button(action: onBack) {
                    Label("Back to Page", systemImage: "chevron.left").font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .modifier(StartPageGlassCapsule())
                .accessibilityIdentifier("startPage.player.back")
                Spacer()
                if surface.pictureInPicturePossible || surface.pictureInPictureActive {
                    Button { surface.togglePictureInPicture() } label: {
                        Image(systemName: surface.pictureInPictureActive ? "pip.exit" : "pip.enter").frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain).modifier(StartPageGlassCapsule())
                    .help("Picture in Picture").accessibilityLabel("Picture in Picture")
                }
            }
            Spacer()
            HStack(spacing: 12) {
                Button { service.seek(by: -15) } label: { Image(systemName: "gobackward.15") }
                    .accessibilityLabel("Back 15 seconds")
                Button { service.togglePrimaryPlayPause() } label: {
                    Image(systemName: service.isPrimaryPaused ? "play.fill" : "pause.fill").frame(width: 16)
                }
                .accessibilityLabel(service.isPrimaryPaused ? "Play" : "Pause")
                Button { service.seek(by: 15) } label: { Image(systemName: "goforward.15") }
                    .accessibilityLabel("Forward 15 seconds")
                Text(Self.clock(time)).font(.system(size: 11).monospacedDigit())
                Slider(value: Binding(get: { min(time, duration) }, set: { scrubbing = $0 }), in: 0...max(duration, 1)) { editing in
                    if !editing, let scrubbing { service.seek(toSeconds: scrubbing); self.scrubbing = nil }
                }
                .controlSize(.small)
                .accessibilityLabel("Position")
                Text("−" + Self.clock(max(0, duration - time))).font(.system(size: 11).monospacedDigit())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .modifier(StartPageGlassCapsule())
        }
        .foregroundStyle(.white)
        .padding(12)
    }

    static func clock(_ seconds: Double) -> String { StartPagePlaylistText.clock(seconds) }
}

/// The player's controls: glass on macOS 26, a dark material on 15, opaque under Reduce
/// Transparency (D16).
private struct StartPageGlassCapsule: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Capsule().fill(Color.black.opacity(0.85)))
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule()).environment(\.colorScheme, .dark)
        }
    }
}
