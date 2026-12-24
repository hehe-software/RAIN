// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

/// Window ▸ Playlist. Folders on the side, items on the right.
/// Closing this window leaves playback running.
@MainActor
final class PlaylistWindowController: NSWindowController, NSWindowDelegate, NSUserInterfaceValidations {
    let model: PlaylistWindowModel
    let playback: PlaybackService
    var onOpenPage: (URL) -> Void

    private let canInteract: () -> Bool
    private let motion = PlaylistMotion()
    /// The player window, when shown. Internal so hosted flow tests drive the
    /// same controller the Play action presents.
    private(set) var playerController: PlaylistPlayerWindowController?

    init(
        playback: PlaybackService,
        canInteract: @escaping () -> Bool,
        onOpenPage: @escaping (URL) -> Void
    ) {
        self.playback = playback
        self.canInteract = canInteract
        self.onOpenPage = onOpenPage
        self.model = PlaylistWindowModel(playlist: playback.playlist)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Playlist"
        window.minSize = NSSize(width: 640, height: 420)
        window.setContentSize(NSSize(width: 840, height: 560))
        window.tabbingIdentifier = "Rain.Playlist"
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        installPlaybackHooks()
        window.contentView = PlaylistHostingView(rootView: makeRoot())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PlaylistWindowController is created in code")
    }

    func setOpenPageHandler(_ handler: @escaping (URL) -> Void) {
        onOpenPage = handler
        playerController?.setOpenPageHandler(handler)
    }

    override func showWindow(_ sender: Any?) {
        playback.playlist.reload()
        if !playback.playlist.folders.contains(where: { $0.id == model.selectedFolderID }) {
            model.selectedFolderID = PlaylistFolder.defaultID
        }
        super.showWindow(sender)
    }

    private func installPlaybackHooks() {
        playback.onPlaybackStarted = { [weak self] in
            self?.showPlayer()
        }
        playback.onOpenPage = { [weak self] url in
            self?.playerController?.close()
            self?.onOpenPage(url)
        }
    }

    private func makeRoot() -> PlaylistWindowRoot {
        PlaylistWindowRoot(
            model: model,
            playback: playback,
            motion: motion,
            onActivate: { [weak self] item in self?.activate(item) },
            onOpenPage: { [weak self] item in self?.openSource(item) },
            onRemove: { [weak self] id in self?.remove(id) },
            onLibraryEdited: { [weak self] in self?.playback.reloadFromLibrary() },
            onNewFolder: { [weak self] in self?.requestNewFolder() },
            onRenameFolder: { [weak self] id in self?.requestRename(id) },
            onDeleteFolder: { [weak self] id in self?.requestDelete(id) }
        )
    }

    private func showPlayer() {
        let page = onOpenPage
        if playerController == nil {
            playerController = PlaylistPlayerWindowController(
                playback: playback,
                motion: motion,
                onOpenPage: page
            )
        } else {
            playerController?.setOpenPageHandler(page)
        }
        playerController?.showWindow(nil)
    }

    /// The row's Play action and double-click. Internal so hosted flow tests
    /// drive the same entry point the controls use.
    func activate(_ item: PlaylistItem) {
        guard canInteract() else { return }
        let blocked = item.storageState == .invalid
            || (item.streamURL == nil && !playback.resolvesPageOnlyItems)
        if blocked {
            if let page = item.pageURL {
                onOpenPage(page)
            } else {
                playback.play(item: item)
            }
            return
        }
        playback.play(item: item)
    }

    /// The row's Open Source Page action. Internal for the hosted flow tests.
    func openSource(_ item: PlaylistItem) {
        guard canInteract(), let page = item.pageURL else { return }
        onOpenPage(page)
    }

    private var canDeleteSelection: Bool {
        guard canInteract(), window?.attachedSheet == nil else { return false }
        if model.foldersFocused {
            return model.selectedFolderID != PlaylistFolder.defaultID
                && model.playlist.folders.contains { $0.id == model.selectedFolderID }
        }
        return model.visibleItems.contains { $0.id == model.selectedItemID }
    }

    @objc func delete(_ sender: Any?) {
        guard canDeleteSelection else { return }
        if model.foldersFocused { requestDelete(model.selectedFolderID) }
        else if let id = model.selectedItemID { remove(id) }
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(delete(_:)) && canDeleteSelection
    }

    /// The row's Remove action. Internal for the hosted flow tests.
    func remove(_ id: UUID) {
        guard canInteract() else { return }
        playback.deleteQueueItems([id])
    }

    /// The sidebar's New Folder button. Internal for the hosted flow tests.
    func requestNewFolder() {
        promptForName(title: "New Folder", value: "", confirm: "Create") { [weak self] name in
            _ = self?.model.createFolder(title: name)
        }
    }

    /// The folder context menu's Rename. Internal for the hosted flow tests.
    func requestRename(_ id: UUID) {
        guard id != PlaylistFolder.defaultID,
              let folder = model.playlist.folders.first(where: { $0.id == id }) else { return }
        promptForName(title: "Rename Folder", value: folder.title, confirm: "Rename") { [weak self] name in
            self?.model.renameFolder(id: id, title: name)
        }
    }

    /// The folder context menu's Delete. Internal for the hosted flow tests.
    func requestDelete(_ id: UUID) {
        guard canInteract(), let proposal = model.proposeFolderDeletion(id), let window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(proposal.title)”?"
        alert.informativeText = proposal.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.model.confirmPendingDeletion()
                self.playback.reloadFromLibrary()
            } else {
                self.model.cancelPendingDeletion()
            }
        }
    }

    private func promptForName(
        title: String,
        value: String,
        confirm: String,
        onConfirm: @escaping (String) -> Void
    ) {
        guard canInteract(), let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = value
        alert.accessoryView = field
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            onConfirm(field.stringValue)
        }
    }
}

/// Keep NavigationSplitView's own toggle and style its actual AppKit item. On
/// macOS 26, isBordered also controls the toolbar item's glass background.
private final class PlaylistHostingView: NSHostingView<PlaylistWindowRoot> {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSToolbar.willAddItemNotification, object: nil)
        if window != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(toolbarWillAddItem(_:)),
                name: NSToolbar.willAddItemNotification, object: nil)
        }
        styleSidebarToggle()
    }

    override func layout() {
        super.layout()
        // SwiftUI can install or rebuild the toolbar after the host attaches.
        styleSidebarToggle()
    }

    @objc private func toolbarWillAddItem(_ notification: Notification) {
        guard let toolbar = notification.object as? NSToolbar, toolbar === window?.toolbar,
              let item = notification.userInfo?["item"] as? NSToolbarItem else { return }
        styleSidebarToggle(item)
    }

    private func styleSidebarToggle() {
        window?.toolbar?.items.forEach { styleSidebarToggle($0) }
    }

    private func styleSidebarToggle(_ item: NSToolbarItem) {
        guard item.itemIdentifier == .toggleSidebar else { return }
        if item.isBordered { item.isBordered = false }
        if let button = item.view as? NSButton {
            if button.isBordered { button.isBordered = false }
            button.setAccessibilityIdentifier("playlistToggleSidebar")
        }
    }
}

private struct PlaylistWindowRoot: View {
    @Bindable var model: PlaylistWindowModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @FocusState private var focusedList: SelectionList?
    private enum SelectionList: Hashable { case folders, items }
    var playback: PlaybackService
    var motion: PlaylistMotion
    let onActivate: (PlaylistItem) -> Void
    let onOpenPage: (PlaylistItem) -> Void
    let onRemove: (UUID) -> Void
    let onLibraryEdited: () -> Void
    let onNewFolder: () -> Void
    let onRenameFolder: (UUID) -> Void
    let onDeleteFolder: (UUID) -> Void

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            VStack(spacing: 0) {
                ZStack {
                    itemList
                    if model.visibleItems.isEmpty {
                        PlaylistEmptyState()
                    }
                }
                if !model.visibleItems.isEmpty {
                    Divider()
                    footer
                }
            }
        }
        .onChange(of: focusedList) { _, value in model.foldersFocused = value == .folders }
        .onChange(of: model.selectedFolderID) { _, _ in model.selectedItemID = nil }
        .navigationSplitViewStyle(.balanced)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebar: some View {
        List(selection: $model.selectedFolderID) {
            ForEach(model.playlist.folders) { folder in
                Text(folder.title)
                    .tag(folder.id)
                    .contextMenu { folderMenu(folder) }
                    .dropDestination(for: String.self) { dropped, _ in
                        guard let id = dropped.first.flatMap(UUID.init(uuidString:)) else { return false }
                        model.moveItem(id, to: folder.id)
                        onLibraryEdited()
                        return true
                    }
            }
        }
        .focused($focusedList, equals: .folders)
        .onDeleteCommand {
            model.foldersFocused = true
            NSApp.sendAction(#selector(PlaylistWindowController.delete(_:)), to: nil, from: nil)
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("playlistFolders")
        .navigationSplitViewColumnWidth(min: 168, ideal: 200, max: 280)
        .safeAreaInset(edge: .bottom) {
            Button(action: onNewFolder) {
                Label("New Folder", systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .accessibilityLabel("New Folder")
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: PlaylistFolder) -> some View {
        if folder.id != PlaylistFolder.defaultID {
            Button("Rename Folder") { onRenameFolder(folder.id) }
            Button("Delete Folder") { onDeleteFolder(folder.id) }
        }
    }

    private var itemList: some View {
        List(selection: $model.selectedItemID) {
            ForEach(model.visibleItems) { item in
                PlaylistItemRow(
                    item: item,
                    playing: playingID == item.id,
                    reduceMotion: motion.reduce
                )
                .tag(item.id)
                .draggable(item.id.uuidString)
                .dropDestination(for: String.self) { dropped, location in
                    guard let id = dropped.first.flatMap(UUID.init(uuidString:)) else { return false }
                    model.moveItem(
                        id,
                        beside: item.id,
                        placeAfter: location.y > 32,
                        in: model.selectedFolderID
                    )
                    onLibraryEdited()
                    return true
                }
                .contextMenu { itemMenu(item) }
                .simultaneousGesture(TapGesture(count: 2).onEnded { onActivate(item) })
            }
        }
        .focused($focusedList, equals: .items)
        .onDeleteCommand {
            model.foldersFocused = false
            NSApp.sendAction(#selector(PlaylistWindowController.delete(_:)), to: nil, from: nil)
        }
        .accessibilityIdentifier("playlistItems")
    }

    private var footer: some View {
        Text(model.allowanceLabel)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
            .accessibilityIdentifier("playlistCount")
            .accessibilityLabel("Playlist count")
            .accessibilityValue(model.allowanceLabel)
    }

    private var playingID: UUID? {
        playback.current?.playlistItemID ?? playback.sourceItem?.id
    }

    private var otherFolders: [PlaylistFolder] {
        model.playlist.folders.filter { $0.id != model.selectedFolderID }
    }

    @ViewBuilder
    private func itemMenu(_ item: PlaylistItem) -> some View {
        Button("Play") { onActivate(item) }
        Button(PlaylistItemDisplay.openSourcePage) { onOpenPage(item) }
            .disabled(item.pageURL == nil)
        Menu("Move to Folder") {
            ForEach(otherFolders) { folder in
                Button(folder.title) {
                    model.moveItem(item.id, to: folder.id)
                    onLibraryEdited()
                }
            }
        }
        .disabled(otherFolders.isEmpty)
        Divider()
        Button("Remove") { onRemove(item.id) }
    }
}

private struct PlaylistEmptyState: View {
    var body: some View {
        ContentUnavailableView {
            Label {
                Text("No Videos")
                    .font(.system(size: 17, weight: .semibold))
            } icon: {
                Image(systemName: "play.rectangle")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        } description: {
            Text("Open a video page, then choose Add to Playlist.")
        }
        .allowsHitTesting(false)
    }
}

private struct PlaylistItemRow: View {
    let item: PlaylistItem
    var playing: Bool
    var reduceMotion: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            PlaylistRowArtwork(url: item.artworkURL, reduceMotion: reduceMotion)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if playing {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: ChromeTokens.symbolInline))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(playing ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                }
                let subtitle = PlaylistItemDisplay.subtitle(for: item)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if PlaylistItemDisplay.rowState(for: item) == .needsSourcePage {
                    Text(PlaylistItemDisplay.needsSourcePage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let fraction = PlaylistItemDisplay.resumeFraction(for: item) {
                    ResumeBar(fraction: fraction)
                }
            }
            Spacer(minLength: 8)
            if PlaylistItemDisplay.rowState(for: item) == .ready {
                Text(PlaylistItemDisplay.durationText(item.duration))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Duration")
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

private struct PlaylistRowArtwork: View {
    var url: URL?
    var reduceMotion: Bool
    @State private var loaded: (url: URL, image: NSImage)?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.16)
            content
        }
        .frame(width: 112, height: 63)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
        // Off the shared cookie jar, which is Personal's (`RainNetwork`).
        .task(id: url) {
            guard let url, !url.isFileURL, RainNetwork.cachedImage(at: url) == nil else { return }
            let picture = await RainNetwork.image(at: url)
            guard !Task.isCancelled, let picture else { return }
            withAnimation(artworkFade) { loaded = (url, picture) }
        }
    }

    /// The web picture for this row's address: the one loaded for it, or one already in Rain's
    /// picture cache, so a recycled row draws it at once.
    private var remote: NSImage? {
        guard let url, !url.isFileURL else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return RainNetwork.cachedImage(at: url)
    }

    @ViewBuilder
    private var content: some View {
        if let url, url.isFileURL, let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
        } else if let remote {
            Image(nsImage: remote)
                .resizable()
                .scaledToFill()
        } else {
            placeholder
        }
    }

    private var artworkFade: Animation? {
        #if DEBUG
        if TestHostIsolation.isXCTestHost && !Motion.playsInTestHost { return nil }
        #endif
        var first: [Float] = [0, 0]
        var second: [Float] = [0, 0]
        Motion.curve.getControlPoint(at: 1, values: &first)
        Motion.curve.getControlPoint(at: 2, values: &second)
        return .timingCurve(Double(first[0]), Double(first[1]), Double(second[0]), Double(second[1]),
                            duration: reduceMotion ? Motion.reduced : Motion.crossFade)
    }

    private var placeholder: some View {
        Image(systemName: "play.rectangle")
            .font(.body)
            .foregroundStyle(.secondary)
    }
}

private struct ResumeBar: View {
    var fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(.secondary)
                    .frame(width: max(2, geo.size.width * fraction))
            }
        }
        .frame(height: 3)
        .accessibilityLabel("Resume")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }
}



