// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Foundation
import WebKit
import OSLog

/// One row in the downloads window. Private rows are never given to the library.
@MainActor
@Observable
final class DownloadItem: Identifiable {
    let id: UUID
    let isPrivate: Bool
    var name: String
    var sourceURL: URL
    var originURL: URL?
    var destination: URL?
    var bookmark: Data?
    var date: Date
    var phase: DownloadPhase
    var receivedBytes: Int64
    var expectedBytes: Int64?
    /// Policy captured from the page that started the transfer. Redirects and retries keep it.
    var protection: DownloadProtection
    /// Identifies this try. A finish or failure from an older try is ignored.
    var asksForDestination = false
    var attempt = UUID()
    /// Set synchronously when the user cancels. A later finish cannot complete the file.
    var cancelRequested = false
    /// Owned partial. Deleted on failure or cancel. Never a path the user already had.
    var stagingURL: URL?
    /// Name chosen for the finished file. Written only after quarantine succeeds.
    var finalURL: URL?
    /// True only when the user confirmed Replace in the save panel. Recorded at that moment.
    /// An occupied path at completion without this flag gets a new name instead of being overwritten.
    var replacesExisting = false
    var persisted = false
    /// Set when the user removes the row, so a late finish does not write it back.
    var keep = true
    /// Captured when the transfer starts. A testing reset moves the coordinator's lifetime
    /// so a late callback from this transfer cannot write a row.
    var token = 0
    var reservedName: String?
    /// Security-scoped access for the folder this transfer writes into. Released when it finishes.
    @ObservationIgnored var folderAccess: DownloadFolderAccess?
    weak var originWebView: WKWebView?
    var transfer: WKDownload?
    var progressObservation: NSKeyValueObservation?
    /// Runs once, when the transfer has its response or ends (mac-download-start).
    @ObservationIgnored var onResponse: (() -> Void)?
    /// False when fetching the address again wouldn't ask for the same file: a page's `blob:`
    /// file, or a response to a form's POST. Retry then sends the person back to the page.
    var refetchable = true

    func settleResponse() {
        let hook = onResponse
        onResponse = nil
        hook?()
    }

    var isTerminal: Bool {
        switch phase {
        case .completed, .failed, .cancelled:
            return true
        case .inProgress:
            return false
        }
    }

    init(
        id: UUID = UUID(),
        isPrivate: Bool,
        name: String,
        sourceURL: URL,
        originURL: URL?,
        date: Date = Date(),
        phase: DownloadPhase = .inProgress,
        protection: DownloadProtection = DownloadProtection()
    ) {
        self.id = id
        self.isPrivate = isPrivate
        self.name = name
        self.sourceURL = sourceURL
        self.originURL = originURL
        self.date = date
        self.phase = phase
        self.protection = protection
        self.receivedBytes = 0
        self.expectedBytes = nil
    }

    func releaseFolderAccess() {
        folderAccess?.stopAccessing()
        folderAccess = nil
    }

    func makeRecord() -> BrowserLibraryStore.DownloadRecord {
        let state: String
        let error: String?
        let path: String?
        let bookmark: Data?
        switch phase {
        case .completed:
            state = BrowserLibraryStore.DownloadRecord.completed
            error = nil
            path = destination?.path
            bookmark = self.bookmark
        case .failed(let text):
            state = BrowserLibraryStore.DownloadRecord.failed
            error = text
            path = nil
            bookmark = nil
        case .cancelled, .inProgress:
            state = BrowserLibraryStore.DownloadRecord.cancelled
            error = nil
            path = nil
            bookmark = nil
        }
        return BrowserLibraryStore.DownloadRecord(
            id: id,
            name: name,
            sourceURL: sourceURL,
            destinationPath: path,
            destinationBookmark: bookmark,
            date: date,
            state: state,
            error: error,
            initiatingHost: Self.policyHost(protection),
            shieldsEnabled: protection.settings.shieldsEnabled,
            adsLevel: protection.settings.adsLevel.rawValue
        )
    }

    /// The address the quarantine record names. A `data:` address is the file itself, so the
    /// record names the page that made it (mac-download-start).
    var quarantineSourceURL: URL {
        sourceURL.scheme?.lowercased() == "data" ? (originURL ?? URL(string: "data:")!) : sourceURL
    }

    /// Registrable domain of the page whose Shields were in force when the transfer started.
    private static func policyHost(_ protection: DownloadProtection) -> String {
        let domain = PublicSuffix.registrableDomain(host: protection.settings.host)
        return domain.isEmpty ? protection.settings.host : domain
    }

    /// File to reveal. A security-scoped bookmark covers a folder chosen in the save panel.
    func resolvedFile() -> URL? {
        if let destination, FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        guard let bookmark else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}

/// Browsing context and Shields snapshot for one download. Retries and redirects use this,
/// not a fresh lookup that would drop a private-window overlay.
struct DownloadProtection {
    var context: BrowsingContext?
    var settings: SiteShieldSettings
    var blockingEnabled: Bool

    init(
        context: BrowsingContext? = nil,
        settings: SiteShieldSettings = .defaults(for: ""),
        blockingEnabled: Bool = false
    ) {
        self.context = context
        self.settings = settings
        self.blockingEnabled = blockingEnabled
    }
}

enum DownloadPhase: Equatable {
    case inProgress
    case completed
    case failed(String)
    case cancelled

    var label: String {
        switch self {
        case .inProgress:
            return "Downloading"
        case .completed:
            return "Completed"
        case .failed(let text):
            return text.isEmpty ? "Failed" : "Failed: \(text)"
        case .cancelled:
            return "Cancelled"
        }
    }
}

/// Live list the downloads window reads. `revision` moves on every change so a sidebar
/// badge can observe `activeCount` without polling.
@MainActor
@Observable
final class DownloadList {
    private(set) var items: [DownloadItem] = []
    private(set) var revision = 0
    /// Set when the saved downloads folder cannot be used. The Downloads window shows this one line.
    var folderNotice: String?

    var activeCount: Int {
        _ = revision
        return items.reduce(into: 0) { count, item in
            if item.phase == .inProgress {
                count += 1
            }
        }
    }

    fileprivate func replace(_ items: [DownloadItem]) {
        self.items = items
        revision += 1
    }

    fileprivate func noteChange() {
        revision += 1
    }

    // MARK: Start feedback (mac-download-feedback)

    /// What the footer's Library glyph carries.
    enum Badge: Equatable {
        case none
        /// Downloads run; `fraction` has their combined progress.
        case running
        /// The last run ended with a file saved; held for `DownloadCoordinator.doneHold`.
        case done
    }

    /// Moves once for each new row (a page's, the link menu's, Rain's fallback's, or one refused
    /// at once), never for a retry, which continues the row it was asked from: the glyph pulses on
    /// each move. A small file lands in milliseconds; with nothing to see, the owner clicked again
    /// (2026-12-10).
    private(set) var started = 0
    fileprivate(set) var holdsDone = false
    /// A file was saved since the badge last went away: the run ends with the done dot.
    @ObservationIgnored fileprivate var runSaved = false

    var badge: Badge {
        if activeCount > 0 { return .running }
        return holdsDone ? .done : .none
    }

    /// The running downloads' combined progress, or nil while any of them hasn't said its size.
    var fraction: Double? {
        _ = revision
        var received: Int64 = 0
        var expected: Int64 = 0
        for item in items where item.phase == .inProgress {
            guard let total = item.expectedBytes, total > 0 else { return nil }
            received += item.receivedBytes
            expected += total
        }
        guard expected > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(expected)))
    }

    /// A refused row pulses but shows no ring, so it leaves a done dot in place.
    fileprivate func noteStarted(running: Bool) {
        started += 1
        if running { holdsDone = false }
    }
}

struct DownloadPersistence {
    var record: @MainActor (BrowserLibraryStore.DownloadRecord) async throws -> Void
    var list: @MainActor () async throws -> [BrowserLibraryStore.DownloadRecord]
    var remove: @MainActor (UUID) async throws -> Void
}

/// Allow answers for one window, kept only in memory. Private windows are not recorded.
@MainActor
private final class DownloadConsent {
    private var allowed: [ObjectIdentifier: Set<String>] = [:]

    func allows(_ host: String, webView: WKWebView, isPrivate: Bool) -> Bool {
        if isPrivate { return false }
        return allowed[Self.key(for: webView)]?.contains(host) == true
    }

    func remember(_ host: String, webView: WKWebView, isPrivate: Bool) {
        if isPrivate { return }
        let key = Self.key(for: webView)
        var sites = allowed[key] ?? []
        sites.insert(host)
        allowed[key] = sites
    }

    func reset() {
        allowed.removeAll()
    }

    private static func key(for webView: WKWebView) -> ObjectIdentifier {
        if let window = webView.window {
            return ObjectIdentifier(window)
        }
        return ObjectIdentifier(webView)
    }
}

/// `WKDownload` owner. Normal rows are written when they reach a final state.
/// Private rows stay in `list` for this process and are never handed to the library.
@MainActor
final class DownloadCoordinator: NSObject, WKDownloadDelegate {
    static let shared = DownloadCoordinator()

    let list = DownloadList()
    var persistence: DownloadPersistence?
    /// Tests set this so a late `attach` cannot retarget persistence at the user's library.
    var testing = false
    /// Tests set this so nothing is written to the real Downloads folder.
    var destinationDirectoryOverride: URL?
    /// When set, used instead of `NSSavePanel`. The returned URL is the final name.
    /// A file that already exists when this returns was confirmed as Replace.
    /// A file that appears afterwards is kept, and the download uses another name.
    var chooseDestination: (@MainActor (String, URL) async -> URL?)?
    /// When set, used instead of the Allow / Don't Allow alert. The string is the prompt.
    var confirmDownload: (@MainActor (String) async -> Bool)?

    /// How long a response Rain turned into a download may wait for WebKit's transfer before
    /// Rain treats WebKit's decision as parked and fetches the file itself (mac-download-start).
    static var parkedConversionTimeout: TimeInterval = 2
    static let notStartedMessage = "The download didn't start."
    static let pageRetryMessage = "Download this file again from the page that made it."
    /// How long a page-built file's navigation decision may stay open if its transfer never
    /// reports a response (mac-download-start).
    static let pageBuiltDecisionBackstop: TimeInterval = 2

    /// A file the page built itself: a `blob:` or `data:` address handed over as a download.
    nonisolated static func isPageBuilt(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "blob" || scheme == "data"
    }

    private struct LiveTransfer {
        var itemID: UUID
        var attempt: UUID
    }

    private var downloads: [ObjectIdentifier: LiveTransfer] = [:]
    /// Final names currently claimed, compared case-insensitively (APFS default).
    private var reserved: Set<String> = []
    private var consent = DownloadConsent()
    private var library: BrowserLibraryController?
    private var reloadTask: Task<Void, Never>?
    private var lifetime = 0
    private var normalRetryView: WKWebView?
    private var privateRetryView: WKWebView?

    override init() {
        super.init()
        DownloadUserGesture.install()
    }

    /// Sidebar hook. Counts transfers that have not finished.
    var activeCount: Int { list.activeCount }

    func attach(library: BrowserLibraryController) {
        guard !testing else { return }
        self.library = library
        persistence = DownloadPersistence(
            record: { try await library.saveDownload($0) },
            list: { try await library.savedDownloads() },
            remove: { try await library.deleteDownload(id: $0) }
        )
        reload(library: library)
    }

    /// Drops in-memory rows and ignores callbacks from transfers that were already running.
    func resetForTesting() {
        lifetime += 1
        reloadTask?.cancel()
        reloadTask = nil
        for item in list.items {
            item.keep = false
            item.cancelRequested = true
            let transfer = item.transfer
            item.transfer = nil
            // Cancel and delete the partial while the folder's security scope is still held.
            // Releasing it first drops permission for this cleanup, and a later callback
            // cannot finish the job once this reset has moved `lifetime`.
            transfer?.cancel(nil)
            item.progressObservation?.invalidate()
            item.progressObservation = nil
            discardStaging(item)
            item.releaseFolderAccess()
            item.token = -1
        }
        downloads.removeAll()
        reserved.removeAll()
        consent.reset()
        list.folderNotice = nil
        list.replace([])
        destinationDirectoryOverride = nil
        chooseDestination = nil
        confirmDownload = nil
        linkedFileObserver = nil
        normalRetryView = nil
        privateRetryView = nil
        DownloadShieldGate.readinessTimeout = 5
        Self.parkedConversionTimeout = 2
        endDoneHold()
        list.runSaved = false
        Self.doneHold = 5
    }

    // MARK: Start feedback (mac-download-feedback)

    /// How long the Library glyph's done dot stays once the last download is in (Search's 5 s).
    static var doneHold: TimeInterval = 5
    private var doneRelease: Task<Void, Never>?

    private func noteStarted(running: Bool = true) {
        if running { endDoneHold() }
        list.noteStarted(running: running)
    }

    private func endDoneHold() {
        doneRelease?.cancel()
        doneRelease = nil
        list.holdsDone = false
    }

    /// After a row ends: once nothing runs, a run that saved a file holds the done dot.
    private func noteEnded(_ phase: DownloadPhase) {
        if phase == .completed { list.runSaved = true }
        guard list.activeCount == 0 else { return }
        let saved = list.runSaved
        list.runSaved = false
        guard saved else { return }
        list.holdsDone = true
        doneRelease?.cancel()
        let hold = Self.doneHold
        // Cancellation alone ends it: a start, a retry or a reset cancels it.
        doneRelease = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.list.holdsDone = false
            self.doneRelease = nil
        }
    }

    func receive(
        _ download: WKDownload,
        isPrivate: Bool,
        originURL: URL?,
        fallbackURL: URL?,
        protection: DownloadProtection,
        asksForDestination: Bool = false,
        onResponse: (() -> Void)? = nil
    ) {
        // A page-built address is never the origin: the quarantine record must not carry it.
        let originURL = originURL.flatMap { Self.isPageBuilt($0) ? nil : $0 }
        let source = download.originalRequest?.url ?? fallbackURL ?? originURL
        guard let source, BrowserSession.isWebContent(source) || Self.isPageBuilt(source)
                || LinkCapture.imageURL(source.absoluteString) != nil else {
            download.cancel(nil)
            onResponse?()
            return
        }
        let item = DownloadItem(
            isPrivate: isPrivate,
            // WebKit names the file in `decideDestinationUsing`; a data address has no name of its own.
            name: DownloadFilename.sanitized(Self.isPageBuilt(source) ? "" : source.lastPathComponent),
            sourceURL: source,
            originURL: originURL,
            protection: protection
        )
        item.asksForDestination = asksForDestination
        item.token = lifetime
        item.refetchable = source.scheme?.lowercased() != "blob"
        item.onResponse = onResponse
        item.originWebView = download.webView
        list.replace([item] + list.items)
        noteStarted()
        bind(download, to: item)
    }

    /// A transfer that never started, refused because protection was not ready.
    func refuse(
        url: URL,
        isPrivate: Bool,
        originURL: URL?,
        protection: DownloadProtection,
        reason: String,
        refetchable: Bool = true
    ) {
        guard (BrowserSession.isWebContent(url) || LinkCapture.imageURL(url.absoluteString) != nil) else { return }
        let item = DownloadItem(
            isPrivate: isPrivate,
            name: DownloadFilename.sanitized(url.lastPathComponent),
            sourceURL: url,
            originURL: originURL,
            protection: protection
        )
        item.token = lifetime
        item.refetchable = refetchable
        list.replace([item] + list.items)
        noteStarted(running: false)
        finish(item, .failed(reason))
    }

    /// Set by tests. Invoked synchronously when the link menu asks for a download.
    var linkedFileObserver: ((URL) -> Void)?

    /// Entry the link context menu will call. Shields are checked before WebKit starts the transfer.
    /// Browser commands do not ask for download permission.
    func downloadLinkedFile(
        _ url: URL,
        in webView: WKWebView,
        isPrivate: Bool,
        originURL: URL?,
        protection: DownloadProtection,
        asksForDestination: Bool = false
    ) {
        guard (BrowserSession.isWebContent(url) || LinkCapture.imageURL(url.absoluteString) != nil) else { return }
        linkedFileObserver?(url)
        // A test observer records the request. Starting WebKit as well would keep this
        // page's data store alive after the test has dropped the web view.
        if linkedFileObserver != nil { return }
        // Admission waits on shields. The task must not keep the page's web view alive
        // after the tab has closed.
        Task { @MainActor [weak webView] in
            switch await self.admission(of: url, protection: protection, sourceURL: originURL) {
            case .allow:
                guard let webView else { return }
                webView.startDownload(using: URLRequest(url: url)) { [weak self] download in
                    self?.receive(
                        download,
                        isPrivate: isPrivate,
                        originURL: originURL,
                        fallbackURL: url,
                        protection: protection,
                        asksForDestination: asksForDestination
                    )
                }
            case .block:
                return
            case .unavailable:
                self.refuse(
                    url: url,
                    isPrivate: isPrivate,
                    originURL: originURL,
                    protection: protection,
                    reason: DownloadShieldGate.notReadyMessage
                )
            }
        }
    }

    /// Once per site per window for a normal window. Private windows ask every time.
    func allowDownload(from host: String, webView: WKWebView, isPrivate: Bool) async -> Bool {
        let site = host.lowercased()
        if consent.allows(site, webView: webView, isPrivate: isPrivate) {
            return true
        }
        let prompt = "Allow downloads from \(site)?"
        let allowed: Bool
        if let confirmDownload {
            allowed = await confirmDownload(prompt)
        } else if testing {
            allowed = false
        } else {
            allowed = await presentPrompt(prompt, window: webView.window)
        }
        if allowed {
            consent.remember(site, webView: webView, isPrivate: isPrivate)
        }
        return allowed
    }

    static func siteLabel(for url: URL) -> String {
        let host = (url.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? "this site" : host
    }

    func cancel(id: UUID) {
        guard let item = item(id), !item.isTerminal else { return }
        item.cancelRequested = true
        guard let transfer = item.transfer else {
            finish(item, .cancelled)
            return
        }
        let token = item.token
        let attempt = item.attempt
        transfer.cancel { _ in
            Task { @MainActor in
                guard item.token == token, token == self.lifetime, item.attempt == attempt else { return }
                guard !item.isTerminal else { return }
                self.finish(item, .cancelled)
            }
        }
    }

    func retry(id: UUID) {
        guard let item = item(id) else { return }
        switch item.phase {
        case .failed, .cancelled:
            break
        case .inProgress, .completed:
            return
        }
        item.cancelRequested = false
        item.keep = true
        item.attempt = UUID()
        // The row runs again: its ring replaces any done dot, without a new pulse.
        endDoneHold()
        item.phase = .inProgress
        item.receivedBytes = 0
        item.expectedBytes = nil
        item.destination = nil
        item.stagingURL = nil
        item.finalURL = nil
        item.replacesExisting = false
        item.bookmark = nil
        if let name = item.reservedName {
            reserved.remove(name)
            item.reservedName = nil
        }
        list.noteChange()
        let protection = item.protection
        let source = item.sourceURL
        let attempt = item.attempt
        let token = item.token
        // A page's `blob:` file lived only while WebKit decided the click, and a form's answer
        // needs the form: only the page can make either again (mac-download-start).
        guard item.refetchable else {
            finish(item, .failed(Self.pageRetryMessage))
            return
        }
        Task { @MainActor in
            let decision = await self.admission(of: source, protection: protection, sourceURL: item.originURL)
            guard item.attempt == attempt, item.token == token, token == self.lifetime else { return }
            switch decision {
            case .allow:
                guard !item.cancelRequested, !item.isTerminal else { return }
                let webView = self.webViewForRetry(item)
                webView.startDownload(using: URLRequest(url: source)) { [weak self] download in
                    guard let self, item.attempt == attempt, item.token == token, token == self.lifetime, !item.cancelRequested else {
                        download.cancel(nil)
                        return
                    }
                    self.bind(download, to: item)
                }
            case .block:
                guard !item.isTerminal else { return }
                self.finish(item, .failed("Rain blocked this download."))
            case .unavailable:
                guard !item.isTerminal else { return }
                self.finish(item, .failed(DownloadShieldGate.notReadyMessage))
            }
        }
    }

    func reveal(id: UUID) {
        guard let item = item(id), let url = item.resolvedFile() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func remove(id: UUID) {
        guard let item = item(id) else { return }
        item.keep = false
        if !item.isTerminal {
            cancel(id: id)
            return
        }
        // A finished row leaves the file where it is. Only the list and the database row go away.
        forget(item)
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        guard let item = item(for: download), item.token == lifetime else {
            completionHandler(nil)
            return
        }
        item.settleResponse()
        if item.cancelRequested {
            finish(item, .cancelled)
            completionHandler(nil)
            return
        }
        let suggested = DownloadFilename.sanitized(suggestedFilename)
        item.name = suggested
        list.noteChange()
        // 3xx is a redirect the download delegate accepts or cancels. Only a real error stops here.
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            finish(item, .failed("The server returned HTTP \(http.statusCode)."))
            completionHandler(nil)
            return
        }
        let attempt = item.attempt
        let token = item.token
        if item.asksForDestination || needsChoice {
            Task { @MainActor in
                let chosen = await self.chooseConfirmedFile(suggested: suggested)
                guard item.token == token, token == self.lifetime, item.attempt == attempt, !item.isTerminal else {
                    chosen?.folderAccess?.stopAccessing()
                    completionHandler(nil)
                    return
                }
                if let access = chosen?.folderAccess {
                    item.releaseFolderAccess()
                    item.folderAccess = access
                }
                if item.cancelRequested {
                    self.finish(item, .cancelled)
                    completionHandler(nil)
                    return
                }
                guard let chosen else {
                    self.finish(item, .cancelled)
                    completionHandler(nil)
                    return
                }
                guard let placement = self.makePlacement(final: chosen.url, replacesExisting: chosen.replacesExisting) else {
                    self.finish(item, .failed("The download couldn't be saved."))
                    completionHandler(nil)
                    return
                }
                if placement.usedFallback {
                    item.releaseFolderAccess()
                    self.list.folderNotice = DownloadFolder.unavailableNotice
                }
                self.reserve(placement.reservedName, for: item)
                self.apply(placement, to: item)
                completionHandler(placement.staging)
            }
            return
        }
        if let override = destinationDirectoryOverride {
            let destination = DownloadFolderAccess(directory: override, notice: nil, scopedURL: nil)
            guard let placement = claimAutomatic(directory: override, suggested: suggested, allowFallback: false) else {
                finish(item, .failed("The download couldn't be saved."))
                completionHandler(nil)
                return
            }
            item.releaseFolderAccess()
            item.folderAccess = destination
            reserve(placement.reservedName, for: item)
            apply(placement, to: item)
            completionHandler(placement.staging)
            return
        }
        let bookmark = DownloadSettings.folderBookmark
        Task { @MainActor in
            let destination = await DownloadFolder.resolveOffMain(bookmark: bookmark)
            guard item.token == token, token == self.lifetime, item.attempt == attempt, !item.isTerminal else {
                destination.stopAccessing()
                completionHandler(nil)
                return
            }
            if item.cancelRequested {
                destination.stopAccessing()
                self.finish(item, .cancelled)
                completionHandler(nil)
                return
            }
            self.list.folderNotice = destination.notice
            guard let placement = self.claimAutomatic(
                directory: destination.directory,
                suggested: suggested,
                allowFallback: true
            ) else {
                destination.stopAccessing()
                self.finish(item, .failed("The download couldn't be saved."))
                completionHandler(nil)
                return
            }
            item.releaseFolderAccess()
            if placement.usedFallback {
                destination.stopAccessing()
                self.list.folderNotice = DownloadFolder.unavailableNotice
            } else {
                item.folderAccess = destination
            }
            self.reserve(placement.reservedName, for: item)
            self.apply(placement, to: item)
            completionHandler(placement.staging)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download), item.token == lifetime else { return }
        if item.cancelRequested {
            discardStaging(item)
            if !item.isTerminal {
                finish(item, .cancelled)
            }
            return
        }
        guard !item.isTerminal else { return }
        publish(item)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData _: Data?) {
        guard let item = item(for: download), item.token == lifetime else { return }
        if item.cancelRequested {
            discardStaging(item)
            if !item.isTerminal {
                finish(item, .cancelled)
            }
            return
        }
        if item.isTerminal {
            if item.phase != .completed {
                discardStaging(item)
            }
            return
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
            finish(item, .cancelled)
            return
        }
        finish(item, .failed(ns.localizedDescription))
    }

    func download(
        _ download: WKDownload,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void
    ) {
        guard let item = item(for: download), item.token == lifetime, let url = request.url else {
            decisionHandler(.cancel)
            return
        }
        if item.cancelRequested || item.isTerminal {
            decisionHandler(.cancel)
            return
        }
        let protection = item.protection
        let origin = item.originURL ?? item.sourceURL
        let attempt = item.attempt
        let token = item.token
        Task { @MainActor in
            guard item.attempt == attempt, item.token == token, token == self.lifetime, !item.cancelRequested, !item.isTerminal else {
                decisionHandler(.cancel)
                return
            }
            let decision = await self.admission(of: url, protection: protection, sourceURL: origin)
            guard item.attempt == attempt, item.token == token, token == self.lifetime else {
                decisionHandler(.cancel)
                return
            }
            switch decision {
            case .allow:
                decisionHandler(.allow)
            case .block:
                if !item.isTerminal {
                    self.finish(item, .failed("Rain blocked this download."))
                }
                decisionHandler(.cancel)
            case .unavailable:
                if !item.isTerminal {
                    self.finish(item, .failed(DownloadShieldGate.notReadyMessage))
                }
                decisionHandler(.cancel)
            }
        }
    }

    private func reload(library: BrowserLibraryController) {
        lifetime += 1
        let token = lifetime
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            await library.start()
            guard token == self.lifetime, !Task.isCancelled else { return }
            await self.reloadPersisted(token: token)
        }
    }

    private func reloadPersisted(token: Int) async {
        guard let persistence else { return }
        let records = (try? await persistence.list()) ?? []
        guard token == lifetime, !Task.isCancelled else { return }
        let live = list.items.filter { !$0.persisted }
        let liveIDs = Set(live.map(\.id))
        let stored = records.compactMap(Self.item(from:)).filter { !liveIDs.contains($0.id) }
        for item in stored {
            item.token = token
        }
        list.replace((live + stored).sorted { $0.date > $1.date })
    }

    /// Test seam. Drops the in-memory list and reads saved rows the way a relaunch does.
    /// Restored rows receive the current lifetime before `list` shows them.
    func restoreSavedDownloadsForTesting() async {
        guard testing else { return }
        lifetime += 1
        let token = lifetime
        list.replace([])
        downloads.removeAll()
        await reloadPersisted(token: token)
    }

    private func bind(_ download: WKDownload, to item: DownloadItem) {
        if let previous = item.transfer {
            downloads.removeValue(forKey: ObjectIdentifier(previous))
            item.progressObservation?.invalidate()
        }
        item.transfer = download
        item.token = lifetime
        let attempt = item.attempt
        downloads[ObjectIdentifier(download)] = LiveTransfer(itemID: item.id, attempt: attempt)
        download.delegate = self
        let progress = download.progress
        item.progressObservation = progress.observe(\.completedUnitCount, options: [.initial, .new]) { [weak item] progress, _ in
            let received = progress.completedUnitCount
            let total = progress.totalUnitCount
            Task { @MainActor in
                guard let item, item.attempt == attempt, !item.isTerminal, !item.cancelRequested else { return }
                item.receivedBytes = received
                if total > 0 {
                    item.expectedBytes = total
                }
                DownloadCoordinator.shared.list.noteChange()
            }
        }
    }

    private struct Placement {
        var staging: URL
        var final: URL
        var replacesExisting: Bool
        var reservedName: String
        /// The preferred directory could not be written. `final` is in ~/Downloads.
        var usedFallback: Bool
    }

    /// A save panel or a test chooser picks the final name. The override directory does not skip that choice.
    private var needsChoice: Bool {
        if chooseDestination != nil { return true }
        return destinationDirectoryOverride == nil && DownloadSettings.askWhereToSave
    }

    private struct ConfirmedDestination {
        var url: URL
        /// The user confirmed Replace. Captured when the panel or the test seam returns, not later.
        var replacesExisting: Bool
        /// Access for the folder the panel opened in. The write may still land in that folder.
        var folderAccess: DownloadFolderAccess?
    }

    private func chooseConfirmedFile(suggested: String) async -> ConfirmedDestination? {
        let destination = await acquireDestination()
        if let chooseDestination {
            guard let chosen = await chooseDestination(suggested, destination.directory) else {
                destination.stopAccessing()
                return nil
            }
            return ConfirmedDestination(
                url: chosen,
                replacesExisting: FileManager.default.fileExists(atPath: chosen.path),
                folderAccess: destination
            )
        }
        guard let saved = await savePanel(suggested: suggested, directory: destination.directory) else {
            destination.stopAccessing()
            return nil
        }
        return ConfirmedDestination(
            url: saved.url,
            replacesExisting: saved.replacesExisting,
            folderAccess: destination
        )
    }

    private func savePanel(suggested: String, directory: URL) async -> ConfirmedDestination? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.directoryURL = directory
        panel.nameFieldStringValue = suggested
        panel.prompt = "Save"
        let choice = await withCheckedContinuation { (continuation: CheckedContinuation<ConfirmedDestination?, Never>) in
            panel.begin { response in
                guard response == .OK, let url = panel.url else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: ConfirmedDestination(
                    url: url,
                    replacesExisting: FileManager.default.fileExists(atPath: url.path),
                    folderAccess: nil
                ))
            }
        }
        return choice
    }

    /// Reserves a final name that does not collide, including `Report.bin` against `report.bin`.
    /// A directory that cannot be created or written falls back to ~/Downloads when `allowFallback` is set.
    private func claimAutomatic(directory: URL, suggested: String, allowFallback: Bool) -> Placement? {
        let folder: URL
        let usedFallback: Bool
        switch DownloadFolder.prepareForWriting(directory, allowFallback: allowFallback) {
        case .directory(let url):
            folder = url
            usedFallback = false
        case .fallback(let url):
            folder = url
            usedFallback = true
        case .unavailable:
            return nil
        }
        let name = DownloadFilename.unique(preferred: suggested) { candidate in
            if reserved.contains(candidate.lowercased()) { return true }
            let url = folder.appendingPathComponent(candidate)
            return FileManager.default.fileExists(atPath: url.path)
        }
        guard let final = DownloadFilename.fileURL(name: name, in: folder) else { return nil }
        return placement(final: final, replacesExisting: false, usedFallback: usedFallback)
    }

    /// WebKit writes the bytes to a new hidden file. The final name is untouched until publish.
    /// When the chosen directory cannot be written, the file is placed in ~/Downloads instead.
    private func makePlacement(final: URL, replacesExisting: Bool) -> Placement? {
        let directory = final.deletingLastPathComponent()
        switch DownloadFolder.prepareForWriting(directory, allowFallback: true) {
        case .directory:
            return placement(final: final, replacesExisting: replacesExisting, usedFallback: false)
        case .fallback(let fallback):
            guard let moved = DownloadFilename.fileURL(name: final.lastPathComponent, in: fallback) else { return nil }
            return placement(final: moved, replacesExisting: false, usedFallback: true)
        case .unavailable:
            return nil
        }
    }

    private func placement(final: URL, replacesExisting: Bool, usedFallback: Bool) -> Placement? {
        let directory = final.deletingLastPathComponent()
        let staging = directory.appendingPathComponent(".rain-\(UUID().uuidString).download")
        guard !FileManager.default.fileExists(atPath: staging.path) else { return nil }
        return Placement(
            staging: staging,
            final: final,
            replacesExisting: replacesExisting,
            reservedName: final.lastPathComponent.lowercased(),
            usedFallback: usedFallback
        )
    }

    private func apply(_ placement: Placement, to item: DownloadItem) {
        item.finalURL = placement.final
        item.stagingURL = placement.staging
        item.replacesExisting = placement.replacesExisting
        item.name = placement.final.lastPathComponent
        item.destination = nil
        list.noteChange()
    }

    /// The chosen path is occupied and Replace was not confirmed. Keeps that file and claims `name 2.ext`.
    private func reserveCollisionName(for item: DownloadItem, occupied: URL) -> URL? {
        let directory = occupied.deletingLastPathComponent()
        let name = DownloadFilename.unique(preferred: occupied.lastPathComponent) { candidate in
            let key = candidate.lowercased()
            if key != item.reservedName, reserved.contains(key) { return true }
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path)
        }
        guard name.caseInsensitiveCompare(occupied.lastPathComponent) != .orderedSame else { return nil }
        guard let relocated = DownloadFilename.fileURL(name: name, in: directory) else { return nil }
        if let previous = item.reservedName {
            reserved.remove(previous)
        }
        let key = name.lowercased()
        reserved.insert(key)
        item.reservedName = key
        item.finalURL = relocated
        item.name = name
        return relocated
    }

    private func reserve(_ name: String, for item: DownloadItem) {
        if let previous = item.reservedName {
            reserved.remove(previous)
        }
        item.reservedName = name
        reserved.insert(name)
    }

    private func publish(_ item: DownloadItem) {
        guard let staging = item.stagingURL, ownsStaging(staging), FileManager.default.fileExists(atPath: staging.path) else {
            discardStaging(item)
            finish(item, .failed("The download finished without a file."))
            return
        }
        guard var final = item.finalURL else {
            discardStaging(item)
            finish(item, .failed("The download couldn't be saved."))
            return
        }
        do {
            try DownloadQuarantine.apply(to: staging, source: item.quarantineSourceURL, origin: item.originURL)
        } catch {
            discardStaging(item)
            finish(item, .failed("The download could not be quarantined."))
            return
        }
        let saved: URL
        do {
            if item.replacesExisting, FileManager.default.fileExists(atPath: final.path) {
                saved = try FileManager.default.replaceItemAt(final, withItemAt: staging) ?? final
            } else if FileManager.default.fileExists(atPath: final.path) {
                guard let relocated = reserveCollisionName(for: item, occupied: final) else {
                    discardStaging(item)
                    finish(item, .failed("The download couldn't be saved."))
                    return
                }
                final = relocated
                try FileManager.default.moveItem(at: staging, to: final)
                saved = final
            } else {
                try FileManager.default.moveItem(at: staging, to: final)
                saved = final
            }
        } catch {
            discardStaging(item)
            finish(item, .failed("The download couldn't be saved."))
            return
        }
        item.stagingURL = nil
        if !DownloadQuarantine.isMarked(saved) {
            try? DownloadQuarantine.apply(to: saved, source: item.quarantineSourceURL, origin: item.originURL)
        }
        item.destination = saved
        item.bookmark = DownloadQuarantine.bookmark(for: saved)
        if let size = Self.fileSize(saved) {
            item.receivedBytes = size
        }
        finish(item, .completed)
    }

    private func finish(_ item: DownloadItem, _ phase: DownloadPhase) {
        item.settleResponse()
        guard item.token == lifetime else { return }
        defer { item.releaseFolderAccess() }
        guard !item.isTerminal else { return }
        if phase != .completed {
            discardStaging(item)
            item.destination = nil
            item.bookmark = nil
        }
        item.phase = phase
        item.progressObservation?.invalidate()
        item.progressObservation = nil
        item.transfer = nil
        if let name = item.reservedName {
            reserved.remove(name)
            item.reservedName = nil
        }
        for key in downloads.filter({ $0.value.itemID == item.id }).map(\.key) {
            downloads.removeValue(forKey: key)
        }
        list.noteChange()
        noteEnded(phase)
        persist(item)
        if !item.keep {
            forget(item)
        }
    }

    private func persist(_ item: DownloadItem) {
        guard item.keep, !item.isPrivate, item.token == lifetime, let persistence else { return }
        // Data images and files the page built stay in the live downloads list only: their
        // address is the file itself or the page's own, and never comes back after a relaunch.
        guard !Self.isPageBuilt(item.sourceURL) else { return }
        let record = item.makeRecord()
        let token = item.token
        let id = item.id
        Task { @MainActor in
            guard item.keep, item.token == token, token == self.lifetime else { return }
            if let library {
                await library.start()
            }
            guard item.keep, item.token == token, token == self.lifetime else { return }
            do {
                try await persistence.record(record)
                guard item.keep, item.token == token, token == self.lifetime else {
                    try? await persistence.remove(id)
                    return
                }
                item.persisted = true
            } catch {
                item.persisted = false
                Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "Downloads").error("Download history persistence failed: \(String(describing: error), privacy: .private)")
            }
        }
    }

    /// Drops the row. A completed file stays on disk.
    private func forget(_ item: DownloadItem) {
        if let name = item.reservedName {
            reserved.remove(name)
            item.reservedName = nil
        }
        for key in downloads.filter({ $0.value.itemID == item.id }).map(\.key) {
            downloads.removeValue(forKey: key)
        }
        item.progressObservation?.invalidate()
        item.progressObservation = nil
        item.transfer = nil
        list.replace(list.items.filter { $0.id != item.id })
        guard !item.isPrivate else { return }
        let id = item.id
        let token = lifetime
        Task { @MainActor in
            guard token == self.lifetime else { return }
            try? await self.persistence?.remove(id)
        }
    }

    /// Deletes only a staging file this transfer created.
    private func discardStaging(_ item: DownloadItem) {
        if let url = item.stagingURL, ownsStaging(url) {
            try? FileManager.default.removeItem(at: url)
        }
        item.stagingURL = nil
    }

    private func ownsStaging(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard name.hasPrefix(".rain-"), name.hasSuffix(".download") else { return false }
        let middle = name.dropFirst(".rain-".count).dropLast(".download".count)
        return UUID(uuidString: String(middle)) != nil
    }

    private func presentPrompt(_ message: String, window: NSWindow?) async -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don't Allow")
        alert.alertStyle = .warning
        if let window {
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            }
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func admission(of url: URL, protection: DownloadProtection, sourceURL: URL?) async -> DownloadShieldDecision {
        await DownloadShieldGate.decide(
            url: url,
            sourceURL: sourceURL,
            settings: protection.settings,
            blockingEnabled: protection.blockingEnabled
        )
    }

    /// The page's web view is left alone. A replacement view gets the profile's content rules.
    private func webViewForRetry(_ item: DownloadItem) -> WKWebView {
        if let origin = item.originWebView {
            return origin
        }
        let context = item.protection.context
        let isPrivate = context?.mode == .privateBrowsing || item.isPrivate
        let view: WKWebView
        if isPrivate {
            if let privateRetryView {
                view = privateRetryView
            } else {
                let configuration = BrowserRuntime.makeWebViewConfiguration()
                configuration.websiteDataStore = context?.websiteDataStore ?? .nonPersistent()
                let created = WKWebView(frame: .zero, configuration: configuration)
                privateRetryView = created
                view = created
            }
        } else if let normalRetryView {
            view = normalRetryView
        } else {
            let configuration = BrowserRuntime.makeWebViewConfiguration()
            // A restored download has no context: use the Personal store. That is
            // `.default()` in production and the per-run store in the test host.
            configuration.websiteDataStore = context?.websiteDataStore
                ?? ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID)
            let created = WKWebView(frame: .zero, configuration: configuration)
            normalRetryView = created
            view = created
        }
        RuleListStore.shared.apply(to: view.configuration.userContentController, shields: item.protection.settings)
        return view
    }

    private func item(_ id: UUID) -> DownloadItem? {
        list.items.first { $0.id == id }
    }

    private func item(for download: WKDownload) -> DownloadItem? {
        guard let live = downloads[ObjectIdentifier(download)] else { return nil }
        guard let found = item(live.itemID), found.attempt == live.attempt, found.token == lifetime else { return nil }
        return found
    }

    /// Reads the Downloads window notice from the saved folder without holding access.
    /// Bookmark resolution runs off the main thread and does not mount a volume or show UI.
    func refreshFolderNotice() {
        let bookmark = DownloadSettings.folderBookmark
        Task { @MainActor in
            let resolved = await DownloadFolder.resolveOffMain(bookmark: bookmark)
            defer { resolved.stopAccessing() }
            guard DownloadSettings.folderBookmark == bookmark else { return }
            if self.list.folderNotice != resolved.notice {
                self.list.folderNotice = resolved.notice
            }
        }
    }

    /// The folder a new download writes into. Security-scoped access stays on the returned
    /// object until the transfer finishes. The test override skips the bookmark.
    /// A saved bookmark is resolved off the main thread.
    private func acquireDestination() async -> DownloadFolderAccess {
        if let override = destinationDirectoryOverride {
            return DownloadFolderAccess(directory: override, notice: nil, scopedURL: nil)
        }
        let bookmark = DownloadSettings.folderBookmark
        let resolved = await DownloadFolder.resolveOffMain(bookmark: bookmark)
        list.folderNotice = resolved.notice
        return resolved
    }

    private static func fileSize(_ url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize {
            return Int64(size)
        }
        return nil
    }

    private static func item(from record: BrowserLibraryStore.DownloadRecord) -> DownloadItem? {
        let phase: DownloadPhase
        switch record.state {
        case BrowserLibraryStore.DownloadRecord.completed:
            phase = .completed
        case BrowserLibraryStore.DownloadRecord.failed:
            phase = .failed(record.error ?? "")
        case BrowserLibraryStore.DownloadRecord.cancelled:
            phase = .cancelled
        default:
            return nil
        }
        let item = DownloadItem(
            id: record.id,
            isPrivate: false,
            name: record.name,
            sourceURL: record.sourceURL,
            originURL: nil,
            date: record.date,
            phase: phase,
            protection: Self.restoredProtection(from: record)
        )
        item.persisted = true
        if let path = record.destinationPath {
            item.destination = URL(fileURLWithPath: path)
        }
        item.bookmark = record.destinationBookmark
        if phase == .completed, let url = item.destination, let size = fileSize(url) {
            item.receivedBytes = size
        }
        return item
    }

    /// A stored snapshot wins. A row written before snapshots existed retries with Shields on
    /// at the standard level, not with a fresh lookup of the file URL.
    private static func restoredProtection(
        from record: BrowserLibraryStore.DownloadRecord
    ) -> DownloadProtection {
        if let host = record.initiatingHost,
           let enabled = record.shieldsEnabled,
           let level = SiteShieldSettings.AdsLevel(rawValue: record.adsLevel ?? "") {
            var settings = SiteShieldSettings.defaults(for: host)
            let domain = PublicSuffix.registrableDomain(host: host)
            settings.host = domain.isEmpty ? host : domain
            settings.shieldsEnabled = enabled
            settings.adsLevel = level
            return DownloadProtection(context: nil, settings: settings, blockingEnabled: enabled)
        }
        var settings = SiteShieldSettings.defaults(for: "")
        settings.shieldsEnabled = true
        settings.adsLevel = .standard
        return DownloadProtection(context: nil, settings: settings, blockingEnabled: true)
    }
}

enum DownloadQuarantine {
    private struct Failure: Error {}

    static func isMarked(_ file: URL) -> Bool {
        hasAttribute(file)
    }

    static func apply(to file: URL, source: URL, origin: URL?) throws {
        var properties: [String: Any] = [
            "LSQuarantineAgentName": "Rain",
            "LSQuarantineType": "LSQuarantineTypeWebDownload",
            "LSQuarantineDataURL": source.absoluteString,
        ]
        if let origin {
            properties["LSQuarantineOriginURL"] = origin.absoluteString
        }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        var copy = file
        try copy.setResourceValues(values)
        if !hasAttribute(file) {
            try writeAttribute(file)
        }
        guard hasAttribute(file) else { throw Failure() }
    }

    static func bookmark(for url: URL) -> Data? {
        if let data = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return data
        }
        return try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private static func hasAttribute(_ file: URL) -> Bool {
        file.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) > 0
        }
    }

    private static func writeAttribute(_ file: URL) throws {
        let stamp = String(Int(Date().timeIntervalSince1970), radix: 16)
        let value = "0083;\(stamp);Rain;\(UUID().uuidString)"
        let bytes = Array(value.utf8)
        let result: Int32 = file.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return bytes.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return -1 }
                return setxattr(path, "com.apple.quarantine", base, buffer.count, 0, 0)
            }
        }
        if result != 0 {
            throw Failure()
        }
    }
}
