// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

enum PlaylistRedetectOutcome: Equatable, Sendable {
    case stream(URL)
    case notFound
    case cancelled
}

@MainActor
protocol PlaylistRedetecting: AnyObject {
    func redetect(_ item: PlaylistItem) async -> PlaylistRedetectOutcome
    func cancel()
}

/// Picks a detected candidate for one Playlist row.
///
/// Eligible media is on the item's page and is not live. A direct `src`
/// beats a page-only candidate. When the item already has a stream, the
/// same host and path shape outrank a title or duration match.
/// `chosenURL` reports a page-only winner's page so tests can see the
/// fallback. The live resolver never persists that page URL.
nonisolated enum PlaylistRedetectMatching {
    static func chosenURL(for item: PlaylistItem, among media: [DetectedMedia]) -> URL? {
        guard let choice = choice(for: item, among: media) else { return nil }
        return choice.src ?? choice.pageSrc
    }

    /// Direct http(s) `src` worth keeping. Nil when the winner is page-only.
    static func streamURL(for item: PlaylistItem, among media: [DetectedMedia]) -> URL? {
        guard let choice = choice(for: item, among: media), isDirect(choice) else { return nil }
        return choice.src
    }

    /// Best direct that is safe to commit before the match timeout.
    static func immediateStreamURL(for item: PlaylistItem, among media: [DetectedMedia]) -> URL? {
        guard let choice = choice(for: item, among: media),
              isDirect(choice),
              commitsImmediately(choice, item: item) else { return nil }
        return choice.src
    }

    private static func choice(for item: PlaylistItem, among media: [DetectedMedia]) -> DetectedMedia? {
        let onPage = media.filter { !$0.isLive && pagesMatch($0.pageSrc, item.pageURL) }
        let directs = onPage.filter { isDirect($0) }
        if !directs.isEmpty {
            return best(directs, item: item)
        }
        return onPage.last { $0.src == nil }
    }

    private static func best(_ media: [DetectedMedia], item: PlaylistItem) -> DetectedMedia {
        var winner = media[0]
        var winnerRank = rank(winner, item: item)
        for candidate in media.dropFirst() {
            let next = rank(candidate, item: item)
            if next >= winnerRank {
                winner = candidate
                winnerRank = next
            }
        }
        return winner
    }

    private static func rank(_ media: DetectedMedia, item: PlaylistItem) -> Int {
        let shape = media.src.map { shapeScore(candidate: $0, stored: item.streamURL) } ?? 0
        return shape * 10 + (sourceMatches(media, item: item) ? 1 : 0)
    }

    /// Host +1, exact path +8, same directory +4, same extension +2.
    /// Host plus directory is 5, which is enough to commit early: an expired
    /// path keeps the directory and drops the old file name.
    static func shapeScore(candidate: URL, stored: URL?) -> Int {
        guard let stored, hostsMatch(candidate, stored) else { return 0 }
        var score = 1
        let candidatePath = candidate.path
        let storedPath = stored.path
        if candidatePath == storedPath { score += 8 }
        if directory(candidatePath) == directory(storedPath) { score += 4 }
        let candidateExt = (candidatePath as NSString).pathExtension.lowercased()
        let storedExt = (storedPath as NSString).pathExtension.lowercased()
        if !candidateExt.isEmpty, candidateExt == storedExt { score += 2 }
        return score
    }

    /// No stored stream: the first direct on the page is enough.
    /// A stored stream commits early only when the candidate shares its host
    /// and directory (score >= 5).
    private static func commitsImmediately(_ media: DetectedMedia, item: PlaylistItem) -> Bool {
        if item.streamURL == nil { return true }
        guard let src = media.src else { return false }
        return shapeScore(candidate: src, stored: item.streamURL) >= 5
    }

    private static func sourceMatches(_ media: DetectedMedia, item: PlaylistItem) -> Bool {
        let name = media.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, !title.isEmpty, name.caseInsensitiveCompare(title) == .orderedSame {
            return true
        }
        if let detected = media.duration, detected > 0,
           let stored = item.duration, stored > 0,
           abs(detected - stored) <= 2 {
            return true
        }
        return false
    }

    private static func isDirect(_ media: DetectedMedia) -> Bool {
        guard let src = media.src else { return false }
        let scheme = src.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { return false }
        return !PlaylistPageKey.matches(src, media.pageSrc)
    }

    private static func pagesMatch(_ mediaPage: URL, _ itemPage: URL?) -> Bool {
        guard let itemPage else { return false }
        return PlaylistPageKey.matches(mediaPage, itemPage)
    }

    private static func hostsMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = (lhs.host() ?? lhs.host ?? "").lowercased()
        let right = (rhs.host() ?? rhs.host ?? "").lowercased()
        return !left.isEmpty && left == right
    }

    private static func directory(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }
}

/// Revisiting the item's page in the origin profile's data store. The hidden host also
/// resolves Shields against that profile, so recovering a Work item follows Work's
/// exceptions; an item whose profile is gone recovers with Personal's.
/// The caller persists a `.stream` result with `PlaylistModel.replaceStreamURL`.
@MainActor
final class PlaylistRedetector: PlaylistRedetecting {
    static let matchTimeout: TimeInterval = 8
    static let giveUpTimeout: TimeInterval = 15

    private let matchTimeout: TimeInterval
    private let giveUpTimeout: TimeInterval
    private let storeForItem: @MainActor (PlaylistItem) -> WKWebsiteDataStore
    private let rulesLoader: BrowserRuntime.RulesLoader
    private let host = PlaylistHiddenHost()
    private var session: RedetectSession?
    private var token = UUID()

    var isHosting: Bool { host.isHosting }
    var lastCustomUserAgent: String? { host.lastCustomUserAgent }
    var lastStoreIsPersistent: Bool { host.lastStoreIsPersistent }

    init(
        matchTimeout: TimeInterval = PlaylistRedetector.matchTimeout,
        giveUpTimeout: TimeInterval = PlaylistRedetector.giveUpTimeout,
        storeForItem: @escaping @MainActor (PlaylistItem) -> WKWebsiteDataStore = {
            PlaylistOriginStore.dataStore(for: $0)
        },
        rulesLoader: @escaping BrowserRuntime.RulesLoader = BrowserRuntime.defaultRulesLoader
    ) {
        self.matchTimeout = matchTimeout
        self.giveUpTimeout = giveUpTimeout
        self.storeForItem = storeForItem
        self.rulesLoader = rulesLoader
    }

    func redetect(_ item: PlaylistItem) async -> PlaylistRedetectOutcome {
        let token = UUID()
        self.token = token
        session?.cancel(returning: .cancelled)
        session = nil

        guard let pageURL = item.pageURL, Self.isHTTP(pageURL) else { return .notFound }
        guard self.token == token, !Task.isCancelled else { return .cancelled }

        let store = storeForItem(item)
        // Shields follow the same pick the store just made: the origin profile, or
        // Personal when that profile no longer exists (the store fallback keeps the
        // hidden host in step with a nil-context resolution).
        let originProfileID = item.browserProfileID.flatMap { id in
            PlaylistOriginStore.profileExists(id) ? id : nil
        } ?? BrowserProfile.personalID
        let session = RedetectSession(
            item: item,
            host: host,
            matchTimeout: matchTimeout,
            giveUpTimeout: giveUpTimeout
        )
        guard self.token == token else {
            session.cancel(returning: .cancelled)
            return .cancelled
        }
        let webView = host.begin(
            dataStore: store,
            profileID: originProfileID,
            onDetectedMedia: { [weak session] media in
                session?.ingest(media)
            },
            rulesLoader: rulesLoader
        )
        session.webView = webView
        session.startWatching()
        self.session = session
        guard self.token == token else {
            session.cancel(returning: .cancelled)
            return .cancelled
        }
        let loaded = await host.load(pageURL)
        guard self.token == token else { return .cancelled }
        if !loaded, !session.isFinished {
            if self.session === session {
                self.session = nil
            }
            session.cancel(returning: .notFound)
            return .notFound
        }
        FilterLog.log("playlist-redetect", "attached host=\(AddressResolver.hostForDisplay(pageURL))")

        let outcome = await session.wait()
        if self.session === session {
            self.session = nil
        }
        guard self.token == token else { return .cancelled }
        return outcome
    }

    func cancel() {
        token = UUID()
        session?.cancel(returning: .cancelled)
        session = nil
    }

    private static func isHTTP(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }
}

@MainActor
private final class RedetectSession {
    private let item: PlaylistItem
    private let host: PlaylistHiddenHost
    private let matchTimeout: TimeInterval
    private let giveUpTimeout: TimeInterval
    weak var webView: WKWebView?
    private var candidates: [DetectedMedia] = []
    private var watchTask: Task<Void, Never>?
    /// Failed element checks for one stream. Two misses drop it from the fast path.
    private var confirmAttempts: [String: Int] = [:]
    private var finished = false
    var isFinished: Bool { finished }
    private var continuation: CheckedContinuation<PlaylistRedetectOutcome, Never>?
    private var pendingOutcome: PlaylistRedetectOutcome?
    private var matchTask: Task<Void, Never>?
    private var giveUpTask: Task<Void, Never>?

    init(
        item: PlaylistItem,
        host: PlaylistHiddenHost,
        matchTimeout: TimeInterval,
        giveUpTimeout: TimeInterval
    ) {
        self.item = item
        self.host = host
        self.matchTimeout = matchTimeout
        self.giveUpTimeout = giveUpTimeout
    }

    func wait() async -> PlaylistRedetectOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let pendingOutcome {
                    continuation.resume(returning: pendingOutcome)
                    return
                }
                self.continuation = continuation
                self.armTimers()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(returning: .cancelled)
            }
        }
    }

    func startWatching() {
        guard watchTask == nil else { return }
        watchTask = Task { @MainActor [weak self] in
            while let self, !self.finished, !Task.isCancelled {
                await self.confirmImmediate()
                if self.finished || Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    func ingest(_ media: DetectedMedia) {
        guard !finished else { return }
        candidates.append(media)
        FilterLog.log(
            "playlist-redetect",
            "detected host=\(AddressResolver.hostForDisplay(media.src ?? media.pageSrc))"
        )
        // The handler only records the hint. `confirmImmediate` reads the element
        // in the isolated world before any stream is committed.
    }

    /// Same element check as Add: an SVG `video` is not an `HTMLMediaElement`.
    private func confirmImmediate() async {
        guard !finished else { return }
        let pending = candidates.filter { media in
            guard let src = media.src else { return false }
            return (confirmAttempts[src.absoluteString] ?? 0) < 2
        }
        guard let url = PlaylistRedetectMatching.immediateStreamURL(for: item, among: pending) else { return }
        if await elementConfirmed(url) {
            finish(.stream(url))
        } else if !finished {
            confirmAttempts[url.absoluteString, default: 0] += 1
        }
    }

    private func elementConfirmed(_ url: URL) async -> Bool {
        guard let webView else { return false }
        guard let media = candidates.last(where: { $0.src == url && !$0.isLive }) else { return false }
        let verdict = await PlaylistLiveness.inspect(webView: webView, media: media, frame: nil)
        return !finished && verdict.verified && !verdict.live
    }

    func cancel(returning outcome: PlaylistRedetectOutcome) {
        finish(outcome)
    }

    private func armTimers() {
        matchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.matchTimeout ?? PlaylistRedetector.matchTimeout))
            guard let self, !Task.isCancelled, !self.finished else { return }
            if let url = PlaylistRedetectMatching.streamURL(for: self.item, among: self.candidates),
               await self.elementConfirmed(url) {
                self.finish(.stream(url))
            }
        }
        giveUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.giveUpTimeout ?? PlaylistRedetector.giveUpTimeout))
            guard let self, !Task.isCancelled, !self.finished else { return }
            if let url = PlaylistRedetectMatching.streamURL(for: self.item, among: self.candidates),
               await self.elementConfirmed(url) {
                self.finish(.stream(url))
            } else {
                self.finish(.notFound)
            }
        }
    }

    private func finish(_ outcome: PlaylistRedetectOutcome) {
        guard !finished else { return }
        finished = true
        matchTask?.cancel()
        giveUpTask?.cancel()
        watchTask?.cancel()
        matchTask = nil
        giveUpTask = nil
        watchTask = nil
        host.detach(webView)
        if case .stream(let url) = outcome {
            FilterLog.log("playlist-redetect", "replaced host=\(AddressResolver.hostForDisplay(url))")
        }
        if let continuation {
            continuation.resume(returning: outcome)
            self.continuation = nil
        } else {
            pendingOutcome = outcome
        }
    }
}
