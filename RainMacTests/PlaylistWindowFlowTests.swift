// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFoundation
import AVKit
import XCTest
@testable import RainMac

/// W2/W3: the Playlist window's edit-and-play loop and the player window,
/// driven through the real window controllers with real media key events. The
/// library is a temp store; media is the generated fixture on loopback.
@MainActor
final class PlaylistWindowFlowTests: XCTestCase {
    private var directory: URL!
    private var store: BrowserLibraryStore!
    private var model: PlaylistModel!
    private var service: PlaybackService?
    private var redetector: FlowRedetector?
    private var server: RangeMediaServer?
    private var controllers: [NSWindowController] = []
    /// Albums the test seeds beside the media clip. Filled in setUp.
    private var clip: URL!
    private var page: URL!
    private var openedPages: [URL] = []
    private var interactable = true

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-playlist-windows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("library.sqlite"))
        model = PlaylistModel(store: PlaylistStore(queue: store.databaseQueue), flags: { .shipping })
        let body = try Data(contentsOf: await ClipFixture.mp4())
        let server = try RangeMediaServer(body: body)
        self.server = server
        clip = url(server, "/clip.mp4")
        page = url(server, "/watch")
    }

    override func tearDown() async throws {
        let closing = controllers
        controllers = []
        closing.forEach { $0.close() }
        service?.stop()
        service = nil
        redetector = nil
        server?.stop()
        server = nil
        model = nil
        store = nil
        clip = nil
        page = nil
        openedPages = []
        interactable = true
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// W2: adds and the allowance, folders and placement, activate / open the
    /// source page / remove, an expired stream recovering, and resume.
    func testPlaylistWindowFlow() async throws {
        executionTimeAllowance = 180
        let controller = try makeController()
        let window = try XCTUnwrap(controller.window)
        let windowModel = controller.model
        let library = PlaylistLibrary(store: PlaylistStore(queue: store.databaseQueue))

        // MARK: Adds: page-only, duplicates, separate identities, failed probe
        let pageOnly = try await addPageOnly("Page Only", page: page)
        XCTAssertNil(pageOnly.streamURL)
        let pageAgain = await model.add(DetectedMedia(
            name: "Other title",
            src: nil,
            pageSrc: page,
            pageTitle: "Watch"
        ))
        guard case .duplicate(let samePage) = pageAgain else {
            return XCTFail("expected page duplicate, got \(pageAgain)")
        }
        XCTAssertEqual(samePage.id, pageOnly.id)

        let direct = try await addDirect("Direct", page: page, stream: clip)
        let again = try library.add(PlaylistCandidate(
            title: "Second title",
            pageURL: page,
            streamURL: clip,
            contentType: "video/mp4"
        ))
        guard case .duplicate(let duplicate) = again else {
            return XCTFail("expected duplicate, got \(again)")
        }
        XCTAssertEqual(duplicate.id, direct.id)
        let fragment = try await addDirect(
            "Fragment",
            page: page,
            stream: try XCTUnwrap(URL(string: clip.absoluteString + "#two"))
        )
        XCTAssertNotEqual(fragment.id, direct.id)
        XCTAssertNotEqual(pageOnly.id, direct.id)
        XCTAssertEqual(direct.pageURL, pageOnly.pageURL)
        XCTAssertEqual(model.totalCount, 3)
        XCTAssertEqual(windowModel.visibleItems.map(\.id), [pageOnly.id, direct.id, fragment.id])
        XCTAssertEqual(PlaylistItemDisplay.rowState(for: pageOnly), .needsSourcePage)
        XCTAssertEqual(PlaylistItemDisplay.rowState(for: direct), .ready)
        XCTAssertEqual(PlaylistItemDisplay.subtitle(for: pageOnly), "127.0.0.1")

        let failed = await model.add(DetectedMedia(
            name: "Dead",
            src: url(server, "/dead.mp4"),
            pageSrc: url(server, "/dead-page"),
            pageTitle: "Dead"
        ))
        XCTAssertEqual(failed, .unavailable)
        XCTAssertEqual(model.totalCount, 3)

        // MARK: The free limit is the whole library; a duplicate never counts
        // Count through the model, never against an assumed tally.
        let firstFillerPage = url(server, "/p/first")
        _ = try await addPageOnly("Filler first", page: firstFillerPage)
        var index = 0
        while model.totalCount < PlaylistLibrary.freeItemLimit {
            index += 1
            _ = try await addPageOnly("Filler \(index)", page: url(server, "/p/\(index)"))
        }
        XCTAssertEqual(model.totalCount, PlaylistLibrary.freeItemLimit)
        XCTAssertEqual(try library.allItems().count, PlaylistLibrary.freeItemLimit)

        let blocked = await model.add(DetectedMedia(
            name: "Extra",
            src: nil,
            pageSrc: url(server, "/p/extra"),
            pageTitle: "Extra"
        ))
        XCTAssertEqual(blocked, .limitReached)
        XCTAssertEqual(model.totalCount, PlaylistLibrary.freeItemLimit)
        let refill = await model.add(DetectedMedia(
            name: "Again",
            src: nil,
            pageSrc: firstFillerPage,
            pageTitle: "Again"
        ))
        guard case .duplicate(let atLimit) = refill else {
            return XCTFail("expected duplicate at the limit, got \(refill)")
        }
        XCTAssertEqual(atLimit.pageURL, firstFillerPage)
        let unlimited = PlaylistLibrary(
            store: PlaylistStore(queue: store.databaseQueue),
            allowance: AllowAll()
        )
        _ = try added(unlimited.add(PlaylistCandidate(
            title: "Beyond",
            pageURL: url(server, "/p/beyond"),
            streamURL: url(server, "/media/beyond.mp4")
        )))
        model.reload()
        XCTAssertEqual(model.totalCount, PlaylistLibrary.freeItemLimit + 1)

        // MARK: New Folder, the protected default folder, moves and placement
        controller.requestNewFolder()
        try await completeSheet(on: window, field: "Shows", button: "Create")
        let other = try XCTUnwrap(windowModel.playlist.folders.first { $0.title == "Shows" })
        XCTAssertEqual(windowModel.selectedFolderID, other.id)

        controller.requestRename(other.id)
        try await completeSheet(on: window, field: "Series", button: "Rename")
        XCTAssertTrue(windowModel.playlist.folders.contains { $0.title == "Series" })

        controller.requestRename(PlaylistFolder.defaultID)
        controller.requestDelete(PlaylistFolder.defaultID)
        XCTAssertTrue(window.sheets.isEmpty, "the default folder must not offer rename or delete")
        XCTAssertThrowsError(try library.renameFolder(id: PlaylistFolder.defaultID, title: "Other")) { error in
            XCTAssertEqual(error as? PlaylistLibraryError, .defaultFolderProtected)
        }
        XCTAssertThrowsError(try library.deleteFolder(id: PlaylistFolder.defaultID)) { error in
            XCTAssertEqual(error as? PlaylistLibraryError, .defaultFolderProtected)
        }
        try await store.databaseQueue.write { db in
            try db.execute(
                sql: "UPDATE playlistFolder SET title = ? WHERE id = ?",
                arguments: ["Other", PlaylistFolder.defaultID]
            )
        }
        XCTAssertEqual(
            try library.folders().first { $0.id == PlaylistFolder.defaultID }?.title,
            PlaylistFolder.defaultTitle
        )

        windowModel.moveItem(fragment.id, to: other.id)
        windowModel.moveItem(pageOnly.id, to: other.id)
        XCTAssertFalse(ids(in: PlaylistFolder.defaultID).contains(fragment.id))
        XCTAssertEqual(ids(in: other.id), [fragment.id, pageOnly.id])
        windowModel.moveItem(pageOnly.id, beside: fragment.id, placeAfter: false, in: other.id)
        XCTAssertEqual(ids(in: other.id), [pageOnly.id, fragment.id])

        // A placement failure leaves both folders as they were, on disk too.
        model.placementCommitFailure = { throw PlaylistLibraryError.invalidReorder }
        windowModel.moveItem(fragment.id, beside: pageOnly.id, placeAfter: true, in: other.id)
        XCTAssertEqual(ids(in: other.id), [pageOnly.id, fragment.id])
        model.placementCommitFailure = nil
        windowModel.moveItem(fragment.id, beside: pageOnly.id, placeAfter: true, in: other.id)
        XCTAssertEqual(ids(in: other.id), [pageOnly.id, fragment.id])
        let reread = PlaylistModel(store: PlaylistStore(queue: store.databaseQueue))
        XCTAssertEqual(reread.items(in: other.id).map(\.id), [pageOnly.id, fragment.id])
        XCTAssertFalse(reread.items(in: PlaylistFolder.defaultID).contains { $0.id == fragment.id })

        // MARK: Delete folder: ask, cancel, confirm; items return in order
        controller.requestDelete(other.id)
        try await completeSheet(on: window, field: nil, button: "Cancel")
        XCTAssertTrue(windowModel.playlist.folders.contains { $0.id == other.id })
        XCTAssertEqual(ids(in: other.id), [pageOnly.id, fragment.id])
        controller.requestDelete(other.id)
        try await completeSheet(on: window, field: nil, button: "Delete")
        XCTAssertFalse(windowModel.playlist.folders.contains { $0.id == other.id })
        XCTAssertEqual(windowModel.selectedFolderID, PlaylistFolder.defaultID)
        let defaultIDs = ids(in: PlaylistFolder.defaultID)
        XCTAssertEqual(defaultIDs.filter { $0 == pageOnly.id || $0 == fragment.id }, [pageOnly.id, fragment.id])
        let afterDelete = PlaylistModel(store: PlaylistStore(queue: store.databaseQueue))
        XCTAssertNil(afterDelete.folders.first { $0.id == other.id })

        // MARK: Origin-profile presence against the live library queue
        let previousModel = PlaylistCenter.model
        let previousQueue = PlaylistCenter.queue
        PlaylistCenter.install(queue: store.databaseQueue)
        XCTAssertEqual(PlaylistOriginStore.profilePresence(BrowserProfile.personalID), .exists)
        XCTAssertEqual(PlaylistOriginStore.profilePresence(UUID()), .confirmedAbsent)

        // A profile that existed and was then removed reads confirmedAbsent;
        // a row still naming it recovers onto a fresh nonpersistent store.
        let gone = try await store.createProfile(name: "Gone")
        XCTAssertEqual(PlaylistOriginStore.profilePresence(gone.id), .exists)
        XCTAssertTrue(PlaylistOriginStore.profileExists(gone.id))
        try await store.deleteProfile(id: gone.id)
        XCTAssertEqual(PlaylistOriginStore.profilePresence(gone.id), .confirmedAbsent)
        XCTAssertFalse(PlaylistOriginStore.profileExists(gone.id))
        var orphaned = direct
        orphaned.browserProfileID = gone.id
        XCTAssertFalse(PlaylistOriginStore.dataStore(for: orphaned).isPersistent)
        PlaylistCenter.restoreForTesting(model: previousModel, queue: previousQueue)

        // MARK: Activate plays; the player window appears. Page-only opens the page.
        interactable = false
        controller.activate(direct)
        XCTAssertNil(service?.current)
        interactable = true

        controller.openSource(pageOnly)
        controller.activate(pageOnly)
        XCTAssertEqual(openedPages, [page, page])

        let freshDirect = try XCTUnwrap(model.item(id: direct.id))
        controller.activate(freshDirect)
        let playing = await waitUntil(timeout: 20) {
            (self.service?.player.rate ?? 0) > 0 && (self.service?.player.currentTime().seconds ?? 0) >= 3
        }
        XCTAssertTrue(
            playing,
            "playback did not reach 3s: \(service?.playbackError ?? "")"
        )
        let playerAppears = await waitUntil(timeout: 10) {
            NSApp.windows.contains { $0.title == "Direct" && $0.isVisible }
        }
        XCTAssertTrue(playerAppears, "the player window never appeared")
        let playerWindow = NSApp.windows.first { $0.title == "Direct" }

        // MARK: Closing the player stores the position; activating again resumes
        playerWindow?.performClose(nil)
        let stored = await waitUntil(timeout: 5) {
            self.storedPosition(direct.id) != nil
        }
        XCTAssertTrue(stored)
        let position = try XCTUnwrap(storedPosition(direct.id))
        XCTAssertGreaterThan(position, 2.5)
        XCTAssertLessThan(position, 5)
        let storedItem = try XCTUnwrap(
            PlaylistModel(store: PlaylistStore(queue: store.databaseQueue)).item(id: direct.id)
        )
        XCTAssertEqual(storedItem.lastPosition, position, accuracy: 0.001)
        XCTAssertNotNil(PlaylistItemDisplay.resumeFraction(for: storedItem))
        XCTAssertEqual(PlaylistItemDisplay.durationText(65), "1:05")

        controller.activate(storedItem)
        let resumed = await waitUntil(timeout: 15) {
            self.service?.appliedResumeSeconds != nil
        }
        XCTAssertTrue(resumed)
        XCTAssertEqual(service?.appliedResumeSeconds ?? -1, position, accuracy: 0.05)

        // MARK: Removing the playing item stops playback
        controller.remove(direct.id)
        let stopped = await waitUntil {
            (self.service?.player.rate ?? 0) == 0 && self.service?.player.currentItem == nil
        }
        XCTAssertTrue(stopped)
        XCTAssertNil(model.item(id: direct.id))

        // MARK: An expired stream redetects once and the row gains the new stream
        // The library is past the free limit now; the unlimited allowance adds here.
        redetector?.next = .stream(clip)
        let expired = try added(unlimited.add(PlaylistCandidate(
            title: "Expired",
            pageURL: url(server, "/watch-gone"),
            streamURL: url(server, "/gone.mp4"),
            contentType: "video/mp4"
        )))
        model.reload()
        let expiredItem = try XCTUnwrap(model.item(id: expired.id))
        controller.activate(expiredItem)
        let recovered = await waitUntil(timeout: 25) {
            self.service?.player.currentItem?.status == .readyToPlay && self.service?.current?.url == self.clip
        }
        XCTAssertTrue(
            recovered,
            "error=\(service?.playbackError ?? "") calls=\(redetector?.calls ?? -1)"
        )
        XCTAssertEqual(redetector?.calls, 1)
        XCTAssertEqual(model.item(id: expired.id)?.streamURL, clip)
        service?.stop()
    }

    /// W3: the player window's key monitor, title, Open Source Page, and
    /// close-during-Picture-in-Picture keep playing.
    func testPlayerWindowFlow() async throws {
        executionTimeAllowance = 120
        let controller = try makeController()
        let window = try XCTUnwrap(controller.window)
        let clip = clip!
        let pageA = url(server, "/a")
        let pageB = url(server, "/b")
        let a = try await addDirect("Item A", page: pageA, stream: clip)
        let b = try await addDirect(
            "Item B",
            page: pageB,
            stream: try XCTUnwrap(URL(string: clip.absoluteString + "#b"))
        )

        controller.activate(a)
        let playing = await waitUntil(timeout: 20) { (self.service?.player.rate ?? 0) > 0 }
        XCTAssertTrue(playing, service?.playbackError ?? "A did not start")
        let shown = await waitUntil(timeout: 10) { controller.playerController?.window?.isVisible == true }
        XCTAssertTrue(shown, "the player window never appeared")
        let player = try XCTUnwrap(controller.playerController)
        let playerWindow = try XCTUnwrap(player.window)
        let titled = await waitUntil(timeout: 10) { player.window?.title == "Item A" }
        XCTAssertTrue(titled, "title stayed \(player.window?.title ?? "")")

        // Space toggles play and pause. A space aimed at the Playlist window is ignored.
        pressSpace(on: window)
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(service?.isPrimaryPaused ?? true, "space on the Playlist window reached the player")
        pressSpace(on: playerWindow)
        let paused = await waitUntil { self.service?.isPrimaryPaused == true }
        XCTAssertTrue(paused, "space did not pause")

        // Arrows seek by 10 s while paused, clamping at the clip's bounds.
        await service?.player.seek(to: CMTime(seconds: 3, preferredTimescale: 600))
        let atThree = await waitUntil {
            abs((self.service?.player.currentTime().seconds ?? -1) - 3) < 0.75
        }
        XCTAssertTrue(atThree, "paused seek to 3s did not land")
        pressArrow(left: true, on: playerWindow)
        let rewound = await waitUntil { (self.service?.player.currentTime().seconds ?? 99) < 1.5 }
        XCTAssertTrue(rewound, "← did not seek back")
        pressArrow(left: false, command: false, on: playerWindow)
        let advanced = await waitUntil { (self.service?.player.currentTime().seconds ?? 0) > 3.5 }
        XCTAssertTrue(advanced, "→ did not seek forward")
        pressSpace(on: playerWindow)
        let resumed = await waitUntil { self.service?.isPrimaryPaused == false }
        XCTAssertTrue(resumed, "space did not resume")

        pressArrow(left: false, command: true, on: playerWindow)
        let onB = await waitUntil(timeout: 15) { self.service?.current?.playlistItemID == b.id }
        XCTAssertTrue(onB, "⌘→ did not advance to the next item")
        let retitled = await waitUntil(timeout: 10) { player.window?.title == "Item B" }
        XCTAssertTrue(retitled, "title stayed \(player.window?.title ?? "")")
        pressArrow(left: true, command: true, on: playerWindow)
        let onA = await waitUntil(timeout: 15) { self.service?.current?.playlistItemID == a.id }
        XCTAssertTrue(onA, "⌘← did not return to the previous item")

        // The player window's Open Source Page uses the forwarded handler.
        var openedFromPlayer: [URL] = []
        controller.setOpenPageHandler { url in openedFromPlayer.append(url) }
        player.openCurrentPage()
        XCTAssertEqual(openedFromPlayer, [pageA])

        // Closing during Picture in Picture keeps playback; otherwise it stops.
        let playerView = AVPlayerView()
        player.surface.playerViewWillStartPicture(inPicture: playerView)
        XCTAssertTrue(player.surface.pictureInPictureActive)
        playerWindow.performClose(nil)
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNotNil(service?.current, "closing during Picture in Picture dropped playback")
        XCTAssertTrue((service?.player.rate ?? 0) > 0, "closing during Picture in Picture paused")

        player.showWindow(nil)
        player.surface.playerViewDidStopPicture(inPicture: playerView)
        player.window?.performClose(nil)
        let stopped = await waitUntil {
            (self.service?.player.rate ?? 0) == 0 && self.service?.isPrimaryPaused == true
        }
        XCTAssertTrue(stopped, "closing outside Picture in Picture kept playing")
        XCTAssertEqual(service?.pauseOrigin, "close")
        XCTAssertNotNil(service?.current, "closing outside Picture in Picture dropped the item")
    }

    // MARK: - Fixtures and window driving

    private func makeController() throws -> PlaylistWindowController {
        let redetector = FlowRedetector()
        self.redetector = redetector
        let service = PlaybackService(
            playlist: model,
            redetector: redetector,
            probe: PlaylistProbe(timeout: 8),
            flags: { .shipping },
            scheduler: SystemPlaybackScheduler(),
            defaults: TestHostIsolation.defaults
        )
        service.player.volume = 0
        service.player.automaticallyWaitsToMinimizeStalling = false
        self.service = service
        let controller = PlaylistWindowController(
            playback: service,
            canInteract: { [self] in interactable },
            onOpenPage: { [weak self] url in self?.openedPages.append(url) }
        )
        controllers.append(controller)
        controller.showWindow(nil)
        return controller
    }

    private func addPageOnly(_ name: String, page: URL) async throws -> PlaylistItem {
        let result = await model.add(DetectedMedia(name: name, src: nil, pageSrc: page, pageTitle: name))
        let item = try added(result)
        return item
    }

    private func addDirect(_ name: String, page: URL, stream: URL) async throws -> PlaylistItem {
        // `browserProfileID` takes the probe's cookie lookup through PlaylistOriginStore.
        let result = await model.add(
            DetectedMedia(name: name, src: stream, pageSrc: page, pageTitle: name),
            browserProfileID: BrowserProfile.personalID
        )
        return try added(result)
    }

    private func added(_ outcome: PlaylistAddResult) throws -> PlaylistItem {
        guard case .added(let item) = outcome else {
            XCTFail("add failed: \(outcome)")
            throw FlowError.addFailed
        }
        return item
    }

    private func added(_ outcome: PlaylistAddOutcome) throws -> PlaylistItem {
        guard case .added(let item) = outcome else {
            XCTFail("add failed: \(outcome)")
            throw FlowError.addFailed
        }
        return item
    }

    private func ids(in folderID: UUID) -> [UUID] {
        model.items(in: folderID).map(\.id)
    }

    private func storedPosition(_ id: UUID) -> Double? {
        PlaylistModel(store: PlaylistStore(queue: store.databaseQueue)).item(id: id)?.lastPosition
    }

    private func url(_ server: RangeMediaServer?, _ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(server!.port)\(path)")!
    }

    /// Sets the prompt sheet's editable text field and clicks the named sheet button.
    private func completeSheet(on window: NSWindow, field value: String?, button title: String) async throws {
        let attach = await waitUntil(timeout: 5) { !window.sheets.isEmpty }
        guard let sheet = window.sheets.first, attach else {
            throw FlowError.noSheet
        }
        sheet.contentView?.layoutSubtreeIfNeeded()
        if let value {
            let found = await waitUntil(timeout: 5) { firstEditableField(in: sheet.contentView) != nil }
            guard found, let field = firstEditableField(in: sheet.contentView) else {
                throw FlowError.noSheetButton("editable field")
            }
            field.stringValue = value
        }
        guard let button = firstButton(in: sheet.contentView, titled: title) else {
            throw FlowError.noSheetButton(title)
        }
        button.performClick(nil)
        let dismissed = await waitUntil(timeout: 5) { window.sheets.isEmpty }
        guard dismissed else { throw FlowError.sheetStuck }
        // The completion applies the edit after the sheet order-out.
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    /// Delivers a synthesized key event the way the player's local monitor gets it.
    private func pressSpace(on window: NSWindow) {
        sendKey(keyCode: 49, characters: " ", on: window)
    }

    private func pressArrow(left: Bool, command: Bool = false, on window: NSWindow) {
        sendKey(
            keyCode: left ? 123 : 124,
            characters: left ? "\u{F702}" : "\u{F703}",
            modifiers: command ? [.command] : [],
            on: window
        )
    }

    private func sendKey(keyCode: UInt16, characters: String, modifiers: NSEvent.ModifierFlags = [], on window: NSWindow) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            return XCTFail("could not build key event")
        }
        NSApp.sendEvent(event)
    }

    private func firstEditableField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        for sub in view.subviews {
            if let found = firstEditableField(in: sub) { return found }
        }
        return nil
    }

    private func firstButton(in view: NSView?, titled title: String) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        for sub in view.subviews {
            if let found = firstButton(in: sub, titled: title) { return found }
        }
        return nil
    }

    private func waitUntil(timeout: TimeInterval = 10, _ body: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !body() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }
}

private enum FlowError: Error {
    case addFailed
    case noSheet
    case noSheetButton(String)
    case sheetStuck
}

@MainActor
private final class FlowRedetector: PlaylistRedetecting {
    var calls = 0
    var next: PlaylistRedetectOutcome = .notFound

    func redetect(_ item: PlaylistItem) async -> PlaylistRedetectOutcome {
        calls += 1
        return next
    }

    func cancel() {}
}

private struct AllowAll: PlaylistAllowance {
    var allowsUnlimitedItems: Bool { true }
}
