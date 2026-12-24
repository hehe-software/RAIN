// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AVFoundation
import Foundation
import MediaPlayer
import Observation

/// AVPlayer session for Playlist items: queue, speed, sleep, resume, and
/// Now Playing. Audio-session interruption handling is not part of the Mac port.
@MainActor
@Observable
final class PlaybackService {
    let playlist: PlaylistModel
    @ObservationIgnored let player: AVPlayer

    private(set) var current: PlaybackItem?
    private(set) var sourceItem: PlaylistItem?
    private(set) var queue = PlaybackQueue()
    private(set) var speed: Double = 1
    private(set) var sleep: PlaybackSleep = .off
    private(set) var isBuffering = false
    private(set) var isPrimaryPaused = true
    private(set) var currentTimeSeconds: Double = 0
    private(set) var durationSeconds: Double = 0
    private(set) var playbackError: String?
    /// Resume seek issued for the item that is loading. Tests read this.
    private(set) var appliedResumeSeconds: Double?
    /// Assignments to `rate` or `defaultRate`. A second identical request adds none.
    private(set) var rateWriteCount = 0
    /// Origin passed to the latest `pausePrimary` that actually paused.
    private(set) var pauseOrigin: String?
    /// Entries into the time-control observer. An unguarded rate write re-enters it.
    private(set) var timeControlEntries = 0

    var isActive: Bool { current != nil }

    @ObservationIgnored var onPlaybackStarted: (() -> Void)?
    /// Opens the item's page when there is no playable stream.
    @ObservationIgnored var onOpenPage: ((URL) -> Void)?
    /// True after `play` opened the page instead of starting the player.
    private(set) var didOpenPage = false

    @ObservationIgnored private var playbackRate: Double = 1
    @ObservationIgnored private var isAudioKind = false
    @ObservationIgnored private var pendingResumeSeconds: Double?
    @ObservationIgnored private var pendingSeekSeconds: Double?
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private var positionWasReset = false
    @ObservationIgnored private var playGeneration = 0
    @ObservationIgnored private var isRestarting = false
    /// True while an issued restart seek still intends to resume. Pause, close
    /// and stop clear it; the seek completion checks it before calling `play()`.
    @ObservationIgnored private var restartPlayIntent = false
    @ObservationIgnored private var artworkGeneration = 0
    @ObservationIgnored private var artwork: NSImage?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var sleepToken: UUID?
    @ObservationIgnored private var playerItemObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var periodicTimeObserver: Any?
    @ObservationIgnored private var itemEndObserver: NSObjectProtocol?
    @ObservationIgnored private var lastNowPlayingSecond: Int = -1
    @ObservationIgnored private var didPersistItemDuration = false
    @ObservationIgnored private var recoveryUsed = false
    @ObservationIgnored private var recoveryInFlight = false
    @ObservationIgnored private var assetCookies: [HTTPCookie] = []
    /// Awaited before a failed-item callback applies. Tests hold that callback here.
    @ObservationIgnored var beforeFailedItemCallback: (@MainActor () async -> Void)?
    @ObservationIgnored private var membershipWatch = 0
    @ObservationIgnored private let redetector: (any PlaylistRedetecting)?
    @ObservationIgnored private let probe: any PlaylistProbing
    @ObservationIgnored private let flags: () -> PlaylistSettings
    @ObservationIgnored private let scheduler: any PlaybackScheduling
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var resolveGeneration = 0
    /// While set, time-control updates must not clear the buffering spinner.
    @ObservationIgnored private(set) var isResolvingStream = false

    static let speeds: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    static let unavailableMessage = "This item is no longer available"

    private static let progressInterval: Duration = .seconds(5)
    private static let videoSpeedKey = "playlist_speed_video"
    private static let audioSpeedKey = "playlist_speed_audio"
    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "flac", "oga", "opus", "aiff", "caf"
    ]

    var loadTimeout: Duration = .seconds(30)

    /// Page-only rows can be recovered when a redetector is installed and the flag is on.
    var resolvesPageOnlyItems: Bool { flags().resolvePageOnly && redetector != nil }

    init(
        playlist: PlaylistModel,
        redetector: (any PlaylistRedetecting)? = nil,
        probe: any PlaylistProbing = PlaylistProbe(timeout: 8),
        flags: @escaping () -> PlaylistSettings = { RainConfiguration.playlistFlags() },
        scheduler: (any PlaybackScheduling)? = nil,
        defaults: UserDefaults = TestHostIsolation.defaults
    ) {
        self.playlist = playlist
        self.redetector = redetector
        self.probe = probe
        self.flags = flags
        self.scheduler = scheduler ?? SystemPlaybackScheduler()
        self.defaults = defaults
        let player = Self.makePlayer()
        self.player = player
        observeTimeControl()
        observePlaybackTime()
        configureRemoteCommands()
        speed = storedSpeed(isAudio: false)
        playbackRate = speed
        watchPlayingFolder()
    }

    private static func makePlayer() -> AVPlayer {
        let player = AVPlayer()
        player.allowsExternalPlayback = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.actionAtItemEnd = .pause
        return player
    }

    deinit {
        timeControlObservation?.invalidate()
        playerItemObservation?.invalidate()
        if let periodicTimeObserver {
            player.removeTimeObserver(periodicTimeObserver)
        }
        if let itemEndObserver {
            NotificationCenter.default.removeObserver(itemEndObserver)
        }
    }

    // MARK: - Transport

    func play(item: PlaylistItem) {
        FilterLog.log("player", "play origin=item")
        resolveTask?.cancel()
        redetector?.cancel()
        resolveGeneration += 1
        let generation = resolveGeneration
        recoveryUsed = false
        recoveryInFlight = false
        didOpenPage = false

        let item = playlist.item(id: item.id) ?? item
        if let currentID = current?.playlistItemID, currentID != item.id {
            persistProgress()
        }
        positionWasReset = false
        sourceItem = item
        playbackError = nil
        attach(folderID: item.folderID)
        prepareSpeed(for: item)
        onPlaybackStarted?()
        beginStreamResolve()
        resolveTask = Task { @MainActor [weak self] in
            await self?.resolveAndPlay(item, generation: generation)
        }
    }

    private func resolveAndPlay(_ item: PlaylistItem, generation: Int) async {
        guard isCurrentResolve(generation) else { return }
        let fresh = playlist.item(id: item.id) ?? item
        sourceItem = fresh
        if let stream = fresh.streamURL {
            if stream.isFileURL {
                commitPlayback(fresh, url: stream, isLocal: true, generation: generation)
                return
            }
            let cookies = await PlaylistCookieJar.cookies(for: stream, profileID: fresh.browserProfileID)
            guard isCurrentResolve(generation) else { return }
            let cookie = cookies.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: cookies)["Cookie"]
            if await probe.isPlayable(stream, pageURL: fresh.pageURL, cookieHeader: cookie) {
                guard isCurrentResolve(generation) else { return }
                assetCookies = cookies
                commitPlayback(fresh, url: stream, isLocal: false, generation: generation)
                return
            }
            guard isCurrentResolve(generation) else { return }
            await recover(fresh, generation: generation)
            return
        }
        guard isCurrentResolve(generation) else { return }
        if resolvesPageOnlyItems {
            await recover(fresh, generation: generation)
            return
        }
        openPage(fresh)
    }

    /// One recovery attempt. A second failure leaves the unavailable state.
    private func recover(_ item: PlaylistItem, generation: Int, claim: Bool = true) async {
        guard isCurrentResolve(generation) else { return }
        let fresh = playlist.item(id: item.id) ?? item
        if claim {
            guard !recoveryUsed else {
                failUnavailable()
                return
            }
            recoveryUsed = true
        }
        guard let redetector else {
            openPage(fresh)
            return
        }
        beginStreamResolve()
        FilterLog.log("player", "redetect host=\(AddressResolver.hostForDisplay(fresh.pageURL))")
        let outcome = await redetector.redetect(fresh)
        guard isCurrentResolve(generation) else { return }
        switch outcome {
        case .cancelled:
            return
        case .notFound:
            failUnavailable()
        case .stream(let url):
            guard PlaylistURLRule.accepts(url) else {
                failUnavailable()
                return
            }
            let cookies = await PlaylistCookieJar.cookies(for: url, profileID: fresh.browserProfileID)
            guard isCurrentResolve(generation) else { return }
            let cookie = cookies.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: cookies)["Cookie"]
            let playable: Bool
            if url.isFileURL {
                playable = true
            } else {
                playable = await probe.isPlayable(url, pageURL: fresh.pageURL, cookieHeader: cookie)
            }
            guard isCurrentResolve(generation) else { return }
            guard playable, let updated = playlist.replaceStreamURL(id: fresh.id, url: url) else {
                failUnavailable()
                return
            }
            sourceItem = updated
            assetCookies = cookies
            FilterLog.log("player", "replaced host=\(AddressResolver.hostForDisplay(updated.streamURL ?? url))")
            commitPlayback(updated, url: updated.streamURL ?? url, isLocal: url.isFileURL, generation: generation)
        }
    }

    /// Leaves the player and asks the browser to show the item's page.
    /// With no page URL, the unavailable panel stays up.
    private func openPage(_ item: PlaylistItem) {
        resolveTask?.cancel()
        resolveTask = nil
        guard let page = item.pageURL else {
            failUnavailable()
            return
        }
        isResolvingStream = false
        isBuffering = false
        tearDownItem()
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        playbackError = nil
        isPrimaryPaused = true
        currentTimeSeconds = 0
        durationSeconds = 0
        didPersistItemDuration = false
        updateNowPlaying(force: true)
        didOpenPage = true
        onOpenPage?(page)
        FilterLog.log("player", "open page host=\(AddressResolver.hostForDisplay(page))")
    }

    private func commitPlayback(_ item: PlaylistItem, url: URL, isLocal: Bool, generation: Int) {
        guard isCurrentResolve(generation) else { return }
        guard let currentItem = playlist.item(id: item.id) else { return }
        sourceItem = currentItem
        let resolved = isLocal ? url : (currentItem.streamURL ?? url)
        start(playbackItem(for: currentItem, url: resolved, isLocal: isLocal))
    }

    private func playbackItem(for item: PlaylistItem, url: URL, isLocal: Bool) -> PlaybackItem {
        PlaybackItem(
            url: url,
            title: item.title,
            artworkURL: item.artworkURL,
            isLocal: isLocal,
            playlistItemID: item.id,
            pageURL: item.pageURL,
            resumePosition: item.lastPosition
        )
    }

    private func isCurrentResolve(_ generation: Int) -> Bool {
        resolveGeneration == generation && !Task.isCancelled
    }

    private func beginStreamResolve() {
        isResolvingStream = true
        assetCookies = []
        tearDownItem()
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        isBuffering = true
        isPrimaryPaused = false
        currentTimeSeconds = 0
        durationSeconds = 0
        didPersistItemDuration = false
        appliedResumeSeconds = nil
        updateNowPlaying(force: true)
    }

    func togglePrimaryPlayPause() {
        guard current != nil || sourceItem != nil else { return }
        if playbackError != nil, let item = sourceItem {
            FilterLog.log("player", "play origin=toggle-error")
            play(item: item)
            return
        }
        if player.timeControlStatus == .paused {
            FilterLog.log("player", "play origin=toggle-play")
            playPrimary()
        } else {
            FilterLog.log("player", "pause origin=toggle")
            pausePrimary(origin: "toggle")
        }
    }

    func pausePrimary(origin: String) {
        guard current != nil else { return }
        FilterLog.log("player", "pause origin=\(origin)")
        pauseOrigin = origin
        restartPlayIntent = false
        isPrimaryPaused = true
        player.pause()
        persistProgress()
        updateNowPlaying(force: true)
    }

    /// Pause or, while Picture in Picture is up, keep playing and store the position.
    /// Closing outside Picture in Picture cancels a probe or redetect still in flight.
    func close(keepingPlayback: Bool) {
        if keepingPlayback {
            persistProgress()
            return
        }
        restartPlayIntent = false
        resolveGeneration += 1
        resolveTask?.cancel()
        resolveTask = nil
        redetector?.cancel()
        if isResolvingStream {
            isResolvingStream = false
            tearDownItem()
            isPrimaryPaused = true
            isBuffering = false
            playbackError = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            current = nil
            updateNowPlaying(force: true)
            return
        }
        pausePrimary(origin: "close")
    }

    func playPrimary() {
        guard current != nil else { return }
        FilterLog.log("player", "play origin=primary")
        onPlaybackStarted?()
        if positionWasReset {
            positionWasReset = false
            restartCurrentItem()
            return
        }
        FilterLog.log("player", "play origin=player")
        isPrimaryPaused = false
        player.play()
        applyPlaybackRate(Float(playbackRate))
        updateNowPlaying(force: true)
    }

    func seek(toSeconds seconds: Double) {
        guard seconds.isFinite, current != nil else { return }
        let upper = durationSeconds > 0 ? durationSeconds : seconds
        let clamped = max(0, min(seconds, upper))
        seekGeneration += 1
        let seekGeneration = seekGeneration
        let playGeneration = playGeneration
        let item = player.currentItem
        pendingSeekSeconds = clamped
        if clamped > 0 { positionWasReset = false }
        currentTimeSeconds = clamped
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.playbackOwns(item, generation: playGeneration), self.seekGeneration == seekGeneration else { return }
                self.pendingSeekSeconds = nil
                if finished {
                    let time = self.player.currentTime().seconds
                    if time.isFinite { self.currentTimeSeconds = max(0, time) }
                    self.persistProgress()
                }
            }
        }
        persistProgress()
        FilterLog.log("player", "seek seconds=\(Int(clamped))")
        updateNowPlaying(force: true)
    }

    func seek(by delta: Double) {
        seek(toSeconds: currentTimeSeconds + delta)
    }

    func playNext() {
        guard let id = current?.playlistItemID ?? sourceItem?.id else { return }
        if let nextID = queue.next(after: id), let item = playlist.item(id: nextID) {
            play(item: item)
        }
    }

    func playPrevious() {
        guard let id = current?.playlistItemID ?? sourceItem?.id else { return }
        if currentTimeSeconds >= 3 {
            seek(toSeconds: 0)
            return
        }
        guard let previousID = queue.previous(before: id),
              let item = playlist.item(id: previousID) else {
            seek(toSeconds: 0)
            return
        }
        play(item: item)
    }

    func stop() {
        restartPlayIntent = false
        resolveGeneration += 1
        resolveTask?.cancel()
        resolveTask = nil
        redetector?.cancel()
        let wasResolving = isResolvingStream
        isResolvingStream = false
        if !wasResolving { persistProgress() }
        tearDownItem()
        progressTask?.cancel()
        progressTask = nil
        cancelSleep()
        isPrimaryPaused = true
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        sourceItem = nil
        playbackError = nil
        isBuffering = false
        currentTimeSeconds = 0
        durationSeconds = 0
        didPersistItemDuration = false
        artwork = nil
        artworkGeneration += 1
        assetCookies = []
        updateNowPlaying(force: true)
    }

    func deleteQueueItems(_ ids: [UUID]) {
        let removing = Set(ids)
        if let playingID = current?.playlistItemID ?? sourceItem?.id, removing.contains(playingID) {
            if let nextID = nextRemaining(after: playingID, skipping: removing),
               let item = playlist.item(id: nextID) {
                play(item: item)
            } else {
                stop()
            }
        }
        for id in ids where playlist.item(id: id) != nil {
            playlist.remove(id: id)
        }
        reloadFromLibrary()
    }

    // MARK: - Queue and speed

    func attach(folderID: UUID) {
        var next = queue
        next.folderID = folderID
        queue = next
        reloadOrder()
        watchPlayingFolder()
    }

    func reloadOrder() {
        let ids = playlist.items(in: queue.folderID).map(\.id)
        var next = queue
        next.replaceOrder(ids)
        queue = next
    }

    /// Follows an item that moved to another folder, then refreshes the order.
    func reloadFromLibrary() {
        if let id = current?.playlistItemID ?? sourceItem?.id,
           let item = playlist.item(id: id),
           item.folderID != queue.folderID {
            attach(folderID: item.folderID)
            return
        }
        reloadOrder()
    }

    func setShuffle(_ on: Bool) {
        var next = queue
        next.setShuffle(on, currentID: current?.playlistItemID ?? sourceItem?.id)
        queue = next
    }

    func cycleRepeatMode() {
        var next = queue
        next.cycleRepeatMode()
        queue = next
    }

    var canSkipForward: Bool {
        guard let id = current?.playlistItemID ?? sourceItem?.id else { return false }
        return queue.next(after: id) != nil
    }

    func setSpeed(_ value: Double) {
        let snapped = Self.snapSpeed(value)
        speed = snapped
        playbackRate = snapped
        let key = isAudioKind ? Self.audioSpeedKey : Self.videoSpeedKey
        defaults.set(snapped, forKey: key)
        applyPlaybackRate(Float(snapped))
        updateNowPlaying(force: true)
    }

    // MARK: - Sleep and progress

    func setSleep(_ choice: PlaybackSleep) {
        if let sleepToken {
            scheduler.cancel(sleepToken)
            self.sleepToken = nil
        }
        sleep = choice
        guard case let .minutes(minutes) = choice, minutes > 0 else { return }
        sleepToken = scheduler.schedule(after: TimeInterval(minutes * 60)) { [weak self] in
            guard let self else { return }
            self.pausePrimary(origin: "sleep")
            self.sleep = .off
            self.sleepToken = nil
        }
    }

    func persistProgress() {
        guard !isResolvingStream, let id = current?.playlistItemID else { return }
        if pendingSeekSeconds == nil, pendingResumeSeconds == nil, !positionWasReset {
            let time = player.currentTime().seconds
            if time.isFinite {
                currentTimeSeconds = max(0, time)
            }
        }
        let seconds = positionWasReset ? 0 : (pendingSeekSeconds ?? pendingResumeSeconds ?? max(0, currentTimeSeconds))
        guard seconds.isFinite else { return }
        playlist.updatePosition(id: id, seconds: max(0, seconds))
    }

    /// Assigns `defaultRate` only when it differs from `r`, and `rate` only
    /// while `timeControlStatus == .playing` and the value differs. An
    /// unguarded write re-enters the time-control observer.
    func applyPlaybackRate(_ r: Float) {
        let decision = playbackRateAssignment(
            requested: r,
            defaultRate: player.defaultRate,
            rate: player.rate,
            timeControlStatus: player.timeControlStatus
        )
        if let defaultRate = decision.defaultRate {
            rateWriteCount += 1
            player.defaultRate = defaultRate
            FilterLog.log("player", "rate set r=\(defaultRate)")
        }
        if let rate = decision.rate {
            rateWriteCount += 1
            player.rate = rate
            FilterLog.log("player", "rate set r=\(rate)")
        }
    }

    // MARK: - Start and finish

    private func start(_ item: PlaybackItem) {
        isResolvingStream = false
        tearDownItem()
        isRestarting = false
        let generation = playGeneration
        current = item
        playbackError = nil
        isBuffering = true
        isPrimaryPaused = false
        currentTimeSeconds = 0
        durationSeconds = 0
        didPersistItemDuration = false
        appliedResumeSeconds = nil
        pendingResumeSeconds = item.resumePosition > 0 ? item.resumePosition : nil
        let asset = makeAsset(url: item.url, pageURL: item.pageURL, cookies: assetCookies)
        let playerItem = AVPlayerItem(asset: asset)
        observeItem(playerItem, generation: generation)
        observeItemEnd(playerItem, generation: generation)
        player.replaceCurrentItem(with: playerItem)
        FilterLog.log("player", "play origin=start")
        player.play()
        applyPlaybackRate(Float(playbackRate))
        armWatchdog(item: playerItem, generation: generation)
        armProgressUpdates()
        loadArtwork(from: item.artworkURL)
        updateNowPlaying(force: true)
        FilterLog.log("player", "start host=\(AddressResolver.hostForDisplay(item.url))")
    }

    private func failUnavailable() {
        isResolvingStream = false
        tearDownItem()
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        playbackError = Self.unavailableMessage
        isBuffering = false
        isPrimaryPaused = true
        updateNowPlaying(force: true)
        onPlaybackStarted?()
        FilterLog.log("player", "unavailable host=\(AddressResolver.hostForDisplay(sourceItem?.pageURL))")
    }

    private func failCurrent(error: NSError?, generation: Int) {
        guard playGeneration == generation, !recoveryInFlight else { return }
        isResolvingStream = false
        if let error {
            FilterLog.log("player", "item failed code=\(error.code) domain=\(error.domain)")
        } else {
            FilterLog.log("player", "item failed")
        }
        if !recoveryUsed, redetector != nil, let item = sourceItem {
            recoveryUsed = true
            recoveryInFlight = true
            resolveGeneration += 1
            let nextGeneration = resolveGeneration
            resolveTask?.cancel()
            resolveTask = Task { @MainActor [weak self] in
                await self?.recover(item, generation: nextGeneration, claim: false)
                guard let self, self.resolveGeneration == nextGeneration else { return }
                self.recoveryInFlight = false
            }
            return
        }
        playbackError = Self.unavailableMessage
        isBuffering = false
        isPrimaryPaused = true
        player.pause()
        persistProgress()
        updateNowPlaying(force: true)
        onPlaybackStarted?()
    }

    private func handleItemFinished() {
        guard current != nil, !isRestarting else { return }
        positionWasReset = true
        currentTimeSeconds = 0
        persistProgress()
        if sleep == .endOfItem {
            sleep = .off
            seek(toSeconds: 0)
            pausePrimary(origin: "sleep-end")
            return
        }
        if queue.repeatMode == .one {
            positionWasReset = false
            isRestarting = true
            restartCurrentItem()
            return
        }
        if let id = current?.playlistItemID,
           let nextID = queue.next(after: id),
           let item = playlist.item(id: nextID) {
            play(item: item)
            return
        }
        seek(toSeconds: 0)
        pausePrimary(origin: "ended")
    }

    private func restartCurrentItem() {
        FilterLog.log("player", "play origin=restart")
        let generation = playGeneration
        let item = player.currentItem
        restartPlayIntent = true
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackOwns(item, generation: generation) else { return }
                self.isRestarting = false
                self.currentTimeSeconds = 0
                // A pause or close that landed after the seek wins over the restart.
                guard self.restartPlayIntent else { return }
                FilterLog.log("player", "play origin=restart-play")
                self.isPrimaryPaused = false
                self.player.play()
                self.applyPlaybackRate(Float(self.playbackRate))
                self.updateNowPlaying(force: true)
            }
        }
    }

    private func nextRemaining(after id: UUID, skipping: Set<UUID>) -> UUID? {
        let list = queue.playbackOrder
        guard let index = list.firstIndex(of: id) else {
            return list.first { !skipping.contains($0) }
        }
        let after = list[(index + 1)...].first { !skipping.contains($0) }
        if let after { return after }
        if queue.repeatMode == .all {
            return list.first { !skipping.contains($0) && $0 != id }
        }
        return nil
    }

    // MARK: - Rate, observers

    private func prepareSpeed(for item: PlaylistItem) {
        let audio = Self.isAudio(item)
        guard audio != isAudioKind else { return }
        isAudioKind = audio
        let stored = storedSpeed(isAudio: audio)
        speed = stored
        playbackRate = stored
    }

    private func observeTimeControl() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                self?.applyTimeControlStatus()
            }
        }
    }

    /// Re-reads the player on the main actor so a queued pause from the
    /// resolve hand-off cannot clear buffering after `play()` has started.
    private func applyTimeControlStatus() {
        timeControlEntries += 1
        if isResolvingStream {
            isBuffering = true
            isPrimaryPaused = false
            updateNowPlaying(force: false)
            return
        }
        let waiting = player.reasonForWaitingToPlay
        switch player.timeControlStatus {
        case .paused:
            let becamePaused = !isPrimaryPaused && current != nil
            isBuffering = false
            isPrimaryPaused = true
            if becamePaused {
                persistProgress()
            }
        case .waitingToPlayAtSpecifiedRate:
            isBuffering = waiting == .toMinimizeStalls || waiting == nil
            isPrimaryPaused = false
        case .playing:
            isBuffering = false
            isPrimaryPaused = false
            applyPlaybackRate(Float(playbackRate))
        @unknown default:
            break
        }
        updateNowPlaying(force: false)
    }

    private func observePlaybackTime() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        periodicTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isResolvingStream, self.pendingSeekSeconds == nil else { return }
                let time = self.player.currentTime()
                let seconds = time.seconds.isFinite ? time.seconds : 0
                if self.currentTimeSeconds != seconds { self.currentTimeSeconds = seconds }
                self.noteItemDuration()
                self.updateNowPlaying(force: false)
            }
        }
    }

    private func observeItem(_ item: AVPlayerItem, generation: Int) {
        playerItemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let error = item.error as NSError?
            Task { @MainActor in
                guard let self else { return }
                if status == .failed, let hook = self.beforeFailedItemCallback {
                    await hook()
                }
                guard self.playbackOwns(item, generation: generation) else { return }
                switch status {
                case .readyToPlay:
                    self.watchdog?.cancel()
                    self.watchdog = nil
                    if self.playbackError == nil {
                        self.isBuffering = false
                    }
                    self.consumeResumeIfNeeded()
                    self.noteItemDuration()
                    self.applyPlaybackRate(Float(self.playbackRate))
                case .failed:
                    self.watchdog?.cancel()
                    self.watchdog = nil
                    self.failCurrent(error: error, generation: generation)
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }
    }

    private func observeItemEnd(_ item: AVPlayerItem, generation: Int) {
        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playbackOwns(item, generation: generation) else { return }
                self.handleItemFinished()
            }
        }
    }

    private func playbackOwns(_ item: AVPlayerItem?, generation: Int) -> Bool {
        playGeneration == generation && player.currentItem === item
    }

    private func noteItemDuration() {
        let seconds = player.currentItem?.duration.seconds ?? .nan
        guard seconds.isFinite, seconds > 0 else { return }
        if durationSeconds != seconds {
            durationSeconds = seconds
        }
        guard !didPersistItemDuration else { return }
        guard let id = current?.playlistItemID ?? sourceItem?.id else { return }
        if let stored = playlist.item(id: id)?.duration, stored > 0 {
            didPersistItemDuration = true
            return
        }
        if playlist.updateDurationIfMissing(id: id, seconds: seconds) {
            didPersistItemDuration = true
        }
    }

    private func consumeResumeIfNeeded() {
        guard let resume = pendingResumeSeconds else { return }
        pendingResumeSeconds = nil
        guard resume > 0 else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        if duration.isFinite, duration > 0, resume >= duration - 1 { return }
        appliedResumeSeconds = resume
        seek(toSeconds: resume)
    }

    private func armWatchdog(item: AVPlayerItem, generation: Int) {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.loadTimeout ?? .seconds(30))
            guard let self, !Task.isCancelled, self.playbackOwns(item, generation: generation) else { return }
            guard item.status != .readyToPlay else { return }
            FilterLog.log("player", "watchdog timeout")
            self.failCurrent(error: nil, generation: generation)
        }
    }

    private func armProgressUpdates() {
        progressTask?.cancel()
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.progressInterval)
                guard let self, !Task.isCancelled else { return }
                guard self.current != nil, !self.isPrimaryPaused else { continue }
                self.persistProgress()
            }
        }
    }

    private func tearDownItem() {
        playGeneration += 1
        seekGeneration += 1
        pendingSeekSeconds = nil
        watchdog?.cancel()
        watchdog = nil
        playerItemObservation?.invalidate()
        playerItemObservation = nil
        if let itemEndObserver {
            NotificationCenter.default.removeObserver(itemEndObserver)
            self.itemEndObserver = nil
        }
    }

    /// Reloads the playing folder when its rows change. Shuffle order for the
    /// ids that remain stays put; new ids are appended.
    private func watchPlayingFolder() {
        membershipWatch &+= 1
        let token = membershipWatch
        let folderID = queue.folderID
        let model = playlist
        withObservationTracking {
            _ = model.items(in: folderID)
        } onChange: { @Sendable [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.membershipWatch == token else { return }
                // The observation fires before the membership write lands; the
                // next main-actor turn re-reads the committed change. That also
                // refreshes a paused queue, which sees no later write to
                // recover from the stale read.
                Task { @MainActor [weak self] in
                    guard let self, self.membershipWatch == token else { return }
                    if self.queue.folderID == folderID {
                        let ids = self.playlist.items(in: folderID).map(\.id)
                        if ids != self.queue.order {
                            self.reloadOrder()
                        }
                    }
                    self.watchPlayingFolder()
                }
            }
        }
    }

    private func cancelSleep() {
        if let sleepToken {
            scheduler.cancel(sleepToken)
            self.sleepToken = nil
        }
        sleep = .off
    }

    // MARK: - Asset and now playing

    private func makeAsset(url: URL, pageURL: URL?, cookies: [HTTPCookie]) -> AVURLAsset {
        if url.isFileURL {
            return AVURLAsset(url: url)
        }
        var headers = ["User-Agent": PlaylistProbe.playbackUserAgent]
        if let pageURL {
            headers["Referer"] = pageURL.absoluteString
        }
        var options: [String: Any] = [
            "AVURLAssetHTTPHeaderFieldsKey": headers
        ]
        options[AVURLAssetHTTPCookiesKey] = PlaylistCookieJar.isolatedAssetCookies(cookies)
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || url.path.lowercased().hasSuffix(".m3u8") {
            options[AVURLAssetOverrideMIMETypeKey] = "application/x-mpegurl"
        }
        return AVURLAsset(url: url, options: options)
    }

    private func loadArtwork(from url: URL?) {
        artworkGeneration += 1
        let generation = artworkGeneration
        artwork = nil
        guard let url else { return }
        Task { @MainActor [weak self] in
            let data = await Self.artworkData(url)
            guard let self, self.artworkGeneration == generation else { return }
            self.artwork = data.flatMap { NSImage(data: $0) }
            self.updateNowPlaying(force: true)
        }
    }

    private nonisolated static let artworkSession: URLSession = {
        let configuration = RainNetwork.ephemeralConfiguration()
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    private nonisolated static func artworkData(_ url: URL) async -> Data? {
        if url.isFileURL {
            return try? Data(contentsOf: url)
        }
        guard let (data, response) = try? await artworkSession.data(from: url) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            return nil
        }
        return data
    }

    private func updateNowPlaying(force: Bool) {
        let center = MPNowPlayingInfoCenter.default()
        guard let current else {
            if force || center.nowPlayingInfo != nil {
                center.nowPlayingInfo = nil
                lastNowPlayingSecond = -1
            }
            return
        }
        let second = Int(currentTimeSeconds.rounded(.down))
        guard force || second != lastNowPlayingSecond else { return }
        lastNowPlayingSecond = second
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.title,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTimeSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: isPrimaryPaused ? 0.0 : playbackRate
        ]
        if durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
        }
        let host = AddressResolver.hostForDisplay(current.pageURL)
        if !host.isEmpty {
            info[MPMediaItemPropertyArtist] = host
        }
        if let artwork {
            let size = artwork.size
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: size) { _ in artwork }
        }
        center.nowPlayingInfo = info
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        let commands = [
            center.playCommand,
            center.pauseCommand,
            center.togglePlayPauseCommand,
            center.nextTrackCommand,
            center.previousTrackCommand,
            center.changePlaybackPositionCommand
        ]
        for command in commands {
            command.removeTarget(nil)
            command.isEnabled = true
        }
        center.playCommand.addTarget { [weak self] _ in
            Self.performOnMain { self?.playPrimary() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Self.performOnMain { self?.pausePrimary(origin: "remote") }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Self.performOnMain { self?.togglePrimaryPlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Self.performOnMain { self?.playNext() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Self.performOnMain { self?.playPrevious() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = position.positionTime
            Self.performOnMain { self?.seek(toSeconds: seconds) }
            return .success
        }
    }

    private nonisolated static func performOnMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(body)
            }
        }
    }

    // MARK: - Speed storage

    private static func isAudio(_ item: PlaylistItem) -> Bool {
        let ext = item.streamURL?.pathExtension.lowercased() ?? ""
        return audioExtensions.contains(ext)
    }

    private func storedSpeed(isAudio: Bool) -> Double {
        let key = isAudio ? Self.audioSpeedKey : Self.videoSpeedKey
        guard defaults.object(forKey: key) != nil else { return 1 }
        return Self.snapSpeed(defaults.double(forKey: key))
    }

    private static func snapSpeed(_ value: Double) -> Double {
        guard value.isFinite else { return 1 }
        return speeds.min(by: { abs($0 - value) < abs($1 - value) }) ?? 1
    }
}

/// Shared player. The Playlist window presents it.
///
/// Later surfaces, not built in this slice:
/// - The start page Playlist shelf reads `PlaylistCenter.model?.recentlyPlayed`
///   and starts a row with `service.play(item:)`.
/// - The sidebar media control reads `service` for the title, pause state,
///   and previous/next.
@MainActor
enum PlaylistPlaybackCenter {
    private(set) static var service: PlaybackService?

    static func install(model: PlaylistModel) {
        guard service == nil else { return }
        service = PlaybackService(playlist: model, redetector: PlaylistRedetector())
    }

    /// Stores the resume position before the browser termination drain, including
    /// Picture in Picture. Stops playback only when that termination commits.
    static func terminate(with bridge: AppSessionController, reply: @escaping (Bool) -> Void) {
        service?.persistProgress()
        bridge.requestTermination { shouldTerminate in
            if shouldTerminate {
                service?.stop()
            }
            reply(shouldTerminate)
        }
    }

    static func resetForTesting() {
        service?.stop()
        service = nil
    }
}
