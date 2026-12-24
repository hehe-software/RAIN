// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AVKit
import SwiftUI

/// Native player window. Inline controls, Picture in Picture, and full screen
/// come from `AVPlayerView`. Speed, queue, and sleep sit in the bar under it.
@MainActor
final class PlaylistPlayerWindowController: NSWindowController, NSWindowDelegate {
    let playback: PlaybackService
    private let motion: PlaylistMotion
    /// The AVPlayerView's Picture in Picture delegate. Internal so hosted flow
    /// tests can drive the same PiP callbacks AVPlayerView does.
    let surface = PlayerSurfaceBox()
    private let pageOpener = PageOpener()
    private var keyMonitor: Any?

    init(playback: PlaybackService, motion: PlaylistMotion, onOpenPage: @escaping (URL) -> Void) {
        self.playback = playback
        self.motion = motion
        pageOpener.open = onOpenPage
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Playlist"
        window.minSize = NSSize(width: 720, height: 460)
        window.setContentSize(NSSize(width: 960, height: 600))
        window.tabbingIdentifier = "Rain.PlaylistPlayer"
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: makeRoot())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PlaylistPlayerWindowController is created in code")
    }

    func setOpenPageHandler(_ handler: @escaping (URL) -> Void) {
        pageOpener.open = handler
    }

    override func showWindow(_ sender: Any?) {
        installKeyMonitor()
        super.showWindow(sender)
        WindowOrdering.makeKeyAndOrderFront(window, sender: sender)
    }

    func windowWillClose(_ notification: Notification) {
        removeKeyMonitor()
        playback.close(keepingPlayback: surface.pictureInPictureActive)
    }

    private func makeRoot() -> PlaylistPlayerRoot {
        PlaylistPlayerRoot(
            playback: playback,
            motion: motion,
            surface: surface,
            onOpenPage: { [weak self] in
                self?.openCurrentPage()
            },
            onTitle: { [weak self] title in
                self?.window?.title = title
            }
        )
    }

    /// The unavailable panel's Open Source Page action. Internal so hosted flow
    /// tests drive the same entry point the control uses.
    func openCurrentPage() {
        guard let page = playback.sourceItem?.pageURL ?? playback.current?.pageURL else { return }
        pageOpener.open(page)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.window === window else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let relevant = flags.intersection([.command, .shift, .option, .control])
        let bare = relevant.isEmpty
        let commandOnly = relevant == .command
        if bare && event.specialKey == nil && (event.characters == " " || event.keyCode == 49) {
            playback.togglePrimaryPlayPause()
            return true
        }
        if event.specialKey == .leftArrow && bare {
            playback.seek(by: -10)
            return true
        }
        if event.specialKey == .rightArrow && bare {
            playback.seek(by: 10)
            return true
        }
        if event.specialKey == .leftArrow && commandOnly {
            playback.playPrevious()
            return true
        }
        if event.specialKey == .rightArrow && commandOnly {
            playback.playNext()
            return true
        }
        return false
    }
}

final class PlayerSurfaceBox: NSObject, AVPlayerViewPictureInPictureDelegate {
    weak var view: AVPlayerView?
    private(set) var pictureInPictureActive = false

    func playerViewWillStartPicture(inPicture playerView: AVPlayerView) {
        pictureInPictureActive = true
    }

    func playerView(_ playerView: AVPlayerView, failedToStartPictureInPictureWithError error: Error) {
        pictureInPictureActive = false
    }

    func playerViewDidStopPicture(inPicture playerView: AVPlayerView) {
        pictureInPictureActive = false
    }
}

private final class PageOpener {
    var open: (URL) -> Void = { _ in }
}

private struct PlaylistPlayerRoot: View {
    var playback: PlaybackService
    var motion: PlaylistMotion
    let surface: PlayerSurfaceBox
    let onOpenPage: () -> Void
    let onTitle: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                PlayerHost(player: playback.player, surface: surface)
                    .background(.black)
                if let message = playback.playbackError {
                    UnavailablePanel(
                        message: message,
                        showsOpenPage: (playback.sourceItem?.pageURL ?? playback.current?.pageURL) != nil,
                        onOpenPage: onOpenPage
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            PlaylistPlayerControls(playback: playback, motion: motion)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { onTitle(title) }
        .onChange(of: playback.current?.title) { _, _ in onTitle(title) }
        .onChange(of: playback.sourceItem?.title) { _, _ in onTitle(title) }
        .onChange(of: playback.playbackError) { _, _ in onTitle(title) }
    }

    private var title: String {
        if playback.playbackError != nil {
            return playback.sourceItem?.title ?? "Playlist"
        }
        return playback.current?.title ?? playback.sourceItem?.title ?? "Playlist"
    }
}

private struct PlayerHost: NSViewRepresentable {
    let player: AVPlayer
    let surface: PlayerSurfaceBox

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = true
        view.pictureInPictureDelegate = surface
        view.showsSharingServiceButton = false
        view.updatesNowPlayingInfoCenter = false
        view.videoGravity = .resizeAspect
        view.player = player
        surface.view = view
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
        surface.view = view
    }
}

private struct UnavailablePanel: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let message: String
    let showsOpenPage: Bool
    let onOpenPage: () -> Void

    var body: some View {
        VStack(spacing: ChromeTokens.space12) {
            Text(message)
                .font(.title3)
                .multilineTextAlignment(.center)
            if showsOpenPage {
                Button(PlaylistItemDisplay.openSourcePage, action: onOpenPage)
            }
        }
        .padding(ChromeTokens.space24)
        .frame(maxWidth: 420)
        .background(reduceTransparency ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.regularMaterial), in: RoundedRectangle(cornerRadius: ChromeTokens.radiusPanel, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

private struct PlaylistPlayerControls: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var playback: PlaybackService
    var motion: PlaylistMotion

    private static let sleepChoices: [(PlaybackSleep, String)] = [
        (.off, "Off"),
        (.minutes(15), "15 min"),
        (.minutes(30), "30 min"),
        (.minutes(60), "1 hour"),
        (.endOfItem, "End of Item")
    ]

    var body: some View {
        HStack(spacing: ChromeTokens.space12) {
            transport
            Divider()
                .frame(height: ChromeTokens.space16)
            shuffle
            repeatButton
            if playback.isBuffering {
                loading
            }
            Spacer(minLength: ChromeTokens.space12)
            speedMenu
            sleepMenu
        }
        .padding(.horizontal, ChromeTokens.space16)
        .padding(.vertical, ChromeTokens.gutter)
        .background(reduceTransparency ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.bar))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback Controls")
    }

    private var transport: some View {
        HStack(spacing: ChromeTokens.space8) {
            Button(action: { playback.playPrevious() }) {
                Image(systemName: "backward.end.fill")
            }
            .help("Previous")
            .accessibilityLabel("Previous")
            .disabled(playback.current == nil && playback.sourceItem == nil)

            Button(action: { playback.playNext() }) {
                Image(systemName: "forward.end.fill")
            }
            .help("Next")
            .accessibilityLabel("Next")
            .disabled(!playback.canSkipForward)
        }
        .buttonStyle(.borderless)
        .font(.title3)
    }

    private var shuffle: some View {
        Toggle(isOn: Binding(
            get: { playback.queue.isShuffle },
            set: { playback.setShuffle($0) }
        )) {
            Image(systemName: "shuffle")
        }
        .toggleStyle(.button)
        .help("Shuffle")
        .accessibilityLabel("Shuffle")
        .foregroundStyle(playback.queue.isShuffle ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
    }

    private var repeatButton: some View {
        Button(action: { playback.cycleRepeatMode() }) {
            Image(systemName: repeatSymbol)
        }
        .buttonStyle(.borderless)
        .font(.title3)
        .help(repeatTitle)
        .accessibilityLabel("Repeat")
        .accessibilityValue(repeatTitle)
        .foregroundStyle(playback.queue.repeatMode == .off ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
    }

    @ViewBuilder
    private var loading: some View {
        if motion.reduce {
            Text("Loading")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Loading")
        } else {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Loading")
        }
    }

    private var speedMenu: some View {
        Picker("Speed", selection: Binding(
            get: { playback.speed },
            set: { playback.setSpeed($0) }
        )) {
            ForEach(PlaybackService.speeds, id: \.self) { value in
                Text(Self.speedLabel(value)).tag(value)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityLabel("Speed")
    }

    private var sleepMenu: some View {
        Picker("Sleep", selection: Binding(
            get: { playback.sleep },
            set: { playback.setSleep($0) }
        )) {
            ForEach(Self.sleepChoices, id: \.0) { choice in
                Text(choice.1).tag(choice.0)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityLabel("Sleep")
    }

    private var repeatSymbol: String {
        playback.queue.repeatMode == .one ? "repeat.1" : "repeat"
    }

    private var repeatTitle: String {
        switch playback.queue.repeatMode {
        case .off: "Repeat Off"
        case .all: "Repeat All"
        case .one: "Repeat One"
        }
    }

    private static func speedLabel(_ value: Double) -> String {
        if value == floor(value) {
            return String(format: "%.0f×", value)
        }
        return String(format: "%g×", value)
    }
}



