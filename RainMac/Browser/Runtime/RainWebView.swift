// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Commands the link context menu and option-click send to the page's session.
@MainActor
protocol RainWebViewLinkDelegate: AnyObject {
    func rainWebViewOpenInNewTab(_ url: URL)
    func rainWebViewOpenInNewWindow(_ url: URL)
    func rainWebViewOpenImageInNewTab(_ url: URL)
    func rainWebViewOpenInSplit(_ url: URL)
    func rainWebViewCanSplit() -> Bool
    func rainWebViewOpenPreview(_ url: URL)
    func rainWebViewDownload(_ url: URL)
    func rainWebViewSaveImage(_ url: URL)
    func rainWebViewAddToReadingList(_ url: URL, title: String)
    func rainWebViewDisablesReadingList() -> Bool
    /// The video the user just right-clicked, reported at or after `since`, when the tab may
    /// float it: WebKit's own Enter Picture in Picture item floats it instead.
    func rainWebViewMenuVideo(reportedSince since: TimeInterval) -> SidebarMediaState.MenuVideo?
    func rainWebViewFloat(_ video: SidebarMediaState.MenuVideo)
}

extension RainWebViewLinkDelegate {
    func rainWebViewMenuVideo(reportedSince since: TimeInterval) -> SidebarMediaState.MenuVideo? { nil }
    func rainWebViewFloat(_ video: SidebarMediaState.MenuVideo) {}
    func rainWebViewSaveImage(_ url: URL) { rainWebViewDownload(url) }
    func rainWebViewOpenImageInNewTab(_ url: URL) { rainWebViewOpenInNewTab(url) }
    func rainWebViewOpenInSplit(_ url: URL) {}
    func rainWebViewCanSplit() -> Bool { false }
}

/// One link under the pointer. `text` is already capped at 200 characters.
struct LinkRecord: Equatable {
    var url: URL
    var text: String
    var imageURL: URL? = nil
    var imageOnly = false
}

/// What WebKit says about the frame that posted a link, separate from the message body.
struct LinkFrameFacts: Equatable {
    var requestURL: URL?
    var origin: String
}

/// One frame, from the fields WebKit publishes. `WKFrameInfo` is a new object on every callback.
struct LinkFrameKey: Hashable, Equatable {
    var isMainFrame: Bool
    /// `securityOrigin` as scheme, host, and port.
    var origin: String
    /// `request.url`, as WebKit reports it.
    var requestURL: String?

    init(isMainFrame: Bool, origin: String, requestURL: String?) {
        self.isMainFrame = isMainFrame
        self.origin = origin
        self.requestURL = requestURL
    }

    init(_ frame: WKFrameInfo) {
        self.init(
            isMainFrame: frame.isMainFrame,
            origin: FrameIdentity.origin(of: frame.securityOrigin),
            requestURL: frame.request.url?.absoluteString
        )
    }
}

/// The navigation an armed option-click may cancel. One use, and only when it is that gesture.
struct LinkNavigationStamp: Equatable {
    var url: URL?
    var performsDownload: Bool
    var modifierFlags: NSEvent.ModifierFlags
    var navigationType: WKNavigationType
    /// Nil when WebKit reports no target frame. That counts as the main frame.
    var frame: LinkFrameKey?
    var isMainFrame: Bool

    init(
        url: URL?,
        performsDownload: Bool,
        modifierFlags: NSEvent.ModifierFlags,
        navigationType: WKNavigationType,
        frame: LinkFrameKey?,
        isMainFrame: Bool
    ) {
        self.url = url
        self.performsDownload = performsDownload
        self.modifierFlags = modifierFlags
        self.navigationType = navigationType
        self.frame = frame
        self.isMainFrame = isMainFrame
    }

    init(_ action: WKNavigationAction) {
        let target = action.targetFrame
        self.init(
            url: action.request.url,
            performsDownload: action.shouldPerformDownload,
            modifierFlags: action.modifierFlags,
            navigationType: action.navigationType,
            frame: target.map(LinkFrameKey.init),
            isMainFrame: target?.isMainFrame != false
        )
    }

    /// Option-only link activation, when WebKit kept the flag on the action.
    var matchesOptionGesture: Bool {
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        let optionOnly = flags.contains(.option) && flags.isDisjoint(with: [.shift, .command, .control])
        guard optionOnly else { return false }
        return performsDownload || navigationType == .linkActivated
    }

    /// Link activation or download while an option gesture is armed.
    /// WebKit's option-click download often omits the option flag. A typed load does not qualify,
    /// and a later plain click is a new gesture that has already cleared the armed one.
    var belongsToPointerClick: Bool {
        performsDownload || navigationType == .linkActivated || matchesOptionGesture
    }

    /// Same absolute URL as the link the epoch armed. The frame key is not an identity:
    /// two same-origin, same-URL iframes publish one key.
    func matches(url: URL) -> Bool {
        guard let actionURL = self.url else { return false }
        return actionURL.absoluteString == url.absoluteString
    }
}

/// What the option-click policy should do with one navigation.
enum PreviewNavigationClaim: Equatable {
    case allow
    case cancel
    /// The option gesture is in progress and this navigation might be it. Wait for the record.
    case hold
}

/// Accepts a link posted from the isolated world. The body never chooses the frame.
enum LinkCapture {
    static let maximumHrefUTF8Bytes = 8192
    static let maximumTextLength = 200
    /// A move of exactly 4 points does not open the preview. The spec's "less than 4" is strict.
    static let maximumClickDistance: CGFloat = 4
    /// How long a download hold waits for mouse-up. Record acceptance does not use this clock.
    static let correlationWindow: TimeInterval = 0.5
    static func facts(from frame: WKFrameInfo) -> LinkFrameFacts {
        LinkFrameFacts(
            requestURL: frame.request.url,
            origin: FrameIdentity.origin(of: frame.securityOrigin)
        )
    }

    struct GestureReport: Equatable {
        var clientPoint: CGPoint
        /// Native arm identity echoed by the isolated document. Empty means unarmed.
        var nonce: String
        var sequence: UInt64
        /// DOM event type: `contextmenu`, `mousedown`, or `click`.
        var type: String
        var altKey: Bool
        var shiftKey: Bool
        var metaKey: Bool
        var ctrlKey: Bool
        var clear: Bool
        var viewportOffset: CGPoint = .zero
        var viewportScale: Double = 1
    }

    /// Pointer coordinates and the arm identity come from the isolated document.
    static func gesture(from body: [String: Any]) -> GestureReport? {
        guard let x = finiteNumber(body["x"]),
              let y = finiteNumber(body["y"]),
              let type = body["type"] as? String,
              !type.isEmpty else {
            return nil
        }
        return GestureReport(
            clientPoint: CGPoint(x: x, y: y),
            nonce: body["nonce"] as? String ?? "",
            sequence: (body["sequence"] as? NSNumber)?.uint64Value ?? 0,
            type: type,
            altKey: bool(body["altKey"]),
            shiftKey: bool(body["shiftKey"]),
            metaKey: bool(body["metaKey"]),
            ctrlKey: bool(body["ctrlKey"]),
            clear: bool(body["clear"]),
            viewportOffset: CGPoint(x: finiteNumber(body["viewportOffsetLeft"]) ?? 0,
                                    y: finiteNumber(body["viewportOffsetTop"]) ?? 0),
            viewportScale: finiteNumber(body["viewportScale"]).flatMap { $0 > 0 ? $0 : nil } ?? 1
        )
    }

    /// `frame` in the body is `location.href`. It must be the same document WebKit reports.
    static func frameMatches(_ claimed: String, facts: LinkFrameFacts) -> Bool {
        guard let claimedURL = URL(string: claimed), let requestURL = facts.requestURL else { return false }
        let claimedOrigin = FrameIdentity.origin(of: claimedURL)
        let requestOrigin = FrameIdentity.origin(of: requestURL)
        guard !claimedOrigin.isEmpty, claimedOrigin == facts.origin, claimedOrigin == requestOrigin else { return false }
        return documentKey(claimedURL) == documentKey(requestURL)
    }

    /// `frame` in the body is `location.href`. It must be the same document WebKit reports.
    static func accept(body: Any, facts: LinkFrameFacts) -> LinkRecord? {
        guard let body = body as? [String: Any] else { return nil }
        guard let href = body["href"] as? String, href.utf8.count <= maximumHrefUTF8Bytes else { return nil }
        guard let url = URL(string: href), isOpenable(url) else { return nil }
        guard let claimed = body["frame"] as? String, frameMatches(claimed, facts: facts) else { return nil }
        let text = (body["text"] as? String).map { String($0.prefix(maximumTextLength)) } ?? ""
        return LinkRecord(url: url, text: text)
    }

    /// http(s), a host, and no credentials.
    static func imageURL(_ value: String) -> URL? {
        guard value.utf8.count < 2 * 1024 * 1024, let url = URL(string: value) else { return nil }
        if isOpenable(url) { return url }
        guard value.lowercased().hasPrefix("data:image/"), value.contains(",") else { return nil }
        return url
    }

    static func isOpenable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let host = url.host, !host.isEmpty else { return false }
        if let user = url.user, !user.isEmpty { return false }
        if url.password != nil { return false }
        return true
    }

    /// Origin, path, and query. An empty path is `/`. The fragment is not part of the document.
    static func documentKey(_ url: URL) -> String {
        let origin = FrameIdentity.origin(of: url)
        guard !origin.isEmpty else { return "" }
        let path = url.path(percentEncoded: true)
        let normalized = path.isEmpty ? "/" : path
        guard let query = url.query(percentEncoded: true) else { return origin + normalized }
        return origin + normalized + "?" + query
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        let number: Double?
        if let value = value as? Double {
            number = value
        } else if let value = value as? NSNumber {
            number = value.doubleValue
        } else {
            number = nil
        }
        guard let number, number.isFinite else { return nil }
        return number
    }

    private static func bool(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        return false
    }
}

/// The page web view. Link capture lives in an isolated world and outlives a Shields rebuild.
final class RainWebView: WKWebView {
    static let linkWorld = WKContentWorld.world(name: "rain.links")
    static let linkHandlerName = "rainLink"

    /// While its video floats the page takes no focus: the panel's catcher owns the keys, and a
    /// browser window asking for the page (`focusPage`, a tab switch) can't hand it the panel's.
    var isFloating = false
    override var acceptsFirstResponder: Bool { isFloating ? false : super.acceptsFirstResponder }

    #if DEBUG
    var contextMenuObserver: ((NSMenu) -> Void)?
    var contextMenuPreparationObserver: ((NSMenu) -> Void)?
    private var lastCaptureDiagnostics = "no capture"
    private var contextRecordTrace: [String] = []
    private var contextRecordTraceSequence = 0

    /// Bounded history: keep transitions before the latest menu preparation.
    private func traceContextRecord(_ reason: String, stored: StoredLink? = nil) {
        contextRecordTraceSequence += 1
        let candidate = stored.map {
            " [token=\($0.token), type=\($0.type), imageOnly=\($0.record.imageOnly), mainFrame=\($0.frame.isMainFrame), point=\($0.clientPoint), sequence=\($0.sequence)]"
        } ?? ""
        contextRecordTrace.append("\(contextRecordTraceSequence): \(reason)\(candidate)")
        if contextRecordTrace.count > 96 {
            contextRecordTrace.removeFirst(contextRecordTrace.count - 96)
        }
    }

    private func traceEpochCandidates(_ reason: String) {
        for stored in epoch?.records ?? [] { traceContextRecord(reason, stored: stored) }
        if let stored = epoch?.menuAuthorization?.stored {
            traceContextRecord(reason + " (menu authorization)", stored: stored)
        }
    }
    var contextRecordDiagnostics: String {
        let records = (epoch?.records ?? []).map {
            "type=\($0.type), image=\($0.record.imageURL != nil), imageOnly=\($0.record.imageOnly), sequence=\($0.sequence)"
        }.joined(separator: "; ")
        return "lastCapture=[\(lastCaptureDiagnostics)], accepted=\(acceptedLinkCount), refused=\(refusedLinkCount), cleared=\(clearedLinkCount), located=\(locatedLinkCount), parked=\(parked.count), epoch=\(epoch != nil), ambiguous=\(epoch?.ambiguous == true), dropped=\(epoch?.dropped == true), clearedEpoch=\(epoch?.cleared == true), records=[\(records)], trace=[\(contextRecordTrace.joined(separator: "; "))]"
    }
    private(set) var lastMenuRecordDiagnostics = "menu not opened"
    #endif
    var contextPasteboard: () -> NSPasteboard = { NSPasteboard.general }
    weak var linkDelegate: (any RainWebViewLinkDelegate)?
    /// Told each time the view moves to another window, or out of one (mac-agent-bridge).
    var onWindowChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?(window)
    }
    /// Tests move this instead of waiting on the wall clock. Suppression expires after one second.
    var linkNow: () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Same clock as `NSEvent.timestamp`. DOM `timeStamp` is not this clock.
    var linkUptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    private(set) var acceptedLinkCount = 0
    private(set) var refusedLinkCount = 0
    private(set) var clearedLinkCount = 0
    private(set) var locatedLinkCount = 0
    /// A frame's document navigated or went away, and its pending record was dropped.
    private(set) var droppedLinkCount = 0
    /// Times a navigation was cancelled because it was the armed option-click.
    private(set) var optionCancelCount = 0
    private(set) var lastLinkFacts: LinkFrameFacts?
    private(set) var lastLinkFrame: WKFrameInfo?
    private(set) var lastAcceptedURL: URL?
    /// More than one frame posted a link for the current gesture.
    var linkGestureAmbiguous: Bool { epoch?.ambiguous == true }

    private let linkHandler = LinkScriptHandler()
    /// The option-click or context-menu gesture. Records from before it do not count.
    private var epoch: GestureEpoch?
    private var gestureSequence: UInt64 = 0
    /// Public frame handles learned from document-start registration, keyed by document token.
    private var linkFrames: [String: WKFrameInfo] = [:]
    var testingLinkArm: (nonce: String, sequence: UInt64)? {
        guard let epoch, !epoch.nonce.isEmpty else { return nil }
        return (epoch.nonce, epoch.sequence)
    }
    /// A click that was not an option-click or a context menu. The menu and the preview
    /// never read this. The next native gesture drops it.
    private var parked: [String: StoredLink] = [:]
    private var phase: GesturePhase?
    private var holds: [Hold] = []

    private struct StoredLink {
        var record: LinkRecord
        var frame: LinkFrameKey
        var token: String
        var clientPoint: CGPoint
        var viewportOffset: CGPoint = .zero
        var viewportScale: Double = 1
        /// Point converted by the isolated document into the top-level viewport; nil fails closed.
        var pagePoint: CGPoint?
        var nonce: String
        var sequence: UInt64
        var type: String
        var altKey: Bool
        var shiftKey: Bool
        var metaKey: Bool
        var ctrlKey: Bool
    }

    /// Native event that opened the epoch. `eventNumber` is not part of it:
    /// a kit event passed to `willOpenMenu` throws when that field is read.
    private struct EventIdentity: Equatable {
        var timestamp: TimeInterval
        var type: UInt
        var windowNumber: Int

        init(_ event: NSEvent) {
            timestamp = event.timestamp
            type = event.type.rawValue
            windowNumber = event.windowNumber
        }
    }

    private enum EpochKind {
        case contextMenu
        case optionClick
    }

    private struct GestureEpoch {
        var identity: EventIdentity
        var kind: EpochKind
        /// Native gesture location converted before asynchronous menu preparation.
        var pagePoint: CGPoint?
        /// Fresh native identity, retired on consumption. Sequence never moves backwards.
        var nonce: String
        var sequence: UInt64
        var ambiguous: Bool
        var dropped: Bool
        var cleared: Bool
        var posterToken: String?
        /// Valid records collected for this gesture. The decision reads this once.
        var records: [StoredLink]
        /// WebKit can prepare the same menu more than once. Consumption authorizes
        /// that menu only, rather than making the record available to another menu.
        var menuAuthorization: MenuAuthorization? = nil
    }

    private final class MenuAuthorization {
        weak var menu: NSMenu?
        let stored: StoredLink

        init(menu: NSMenu, stored: StoredLink) {
            self.menu = menu
            self.stored = stored
        }
    }

    private struct PointerGesture {
        var windowNumber: Int
        var pagePoint: CGPoint
        var timestamp: TimeInterval
        var armedAt: ContinuousClock.Instant
    }

    private struct ClickGesture {
        var pointer: PointerGesture
        var url: URL?
        var opened: Bool
    }

    private enum GesturePhase {
        case down(PointerGesture)
        case click(ClickGesture)
    }

    private struct Hold {
        var id: UUID
        var stamp: LinkNavigationStamp
        var done: (Bool) -> Void
    }

    private static let webKitLinkIdentifiers: Set<NSUserInterfaceItemIdentifier> = [
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierOpenLink"),
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierOpenLinkInNewWindow"),
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierDownloadLinkedFile"),
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierCopyLink"),
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierCopyLinkWithHighlight"),
    ]

    private static let webKitPictureInPictureIdentifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierToggleEnhancedFullScreen")

    private static let webKitImageIdentifiers: Set<NSUserInterfaceItemIdentifier> = [
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierOpenImageInNewWindow"),
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierDownloadImage"),
        NSUserInterfaceItemIdentifier("WKMenuItemIdentifierCopyImageURL"),
    ]

    override init(frame frameRect: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frameRect, configuration: configuration)
        installLinkCapture()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RainWebView is created in code")
    }

    /// Injects a record through the same matcher. An omitted arm uses the current identity.
    func testingStoreLink(
        url: URL,
        text: String,
        frame: LinkFrameKey = LinkFrameKey(isMainFrame: true, origin: "", requestURL: nil),
        frameToken: String? = nil,
        pagePoint: CGPoint,
        arm: (nonce: String, sequence: UInt64)? = nil,
        type: String,
        altKey: Bool = false,
        shiftKey: Bool = false,
        metaKey: Bool = false,
        ctrlKey: Bool = false
    ) {
        let token = frameToken ?? defaultToken(frame)
        let record = LinkRecord(url: url, text: String(text.prefix(LinkCapture.maximumTextLength)))
        let stored = StoredLink(
            record: record,
            frame: frame,
            token: token,
            clientPoint: pagePoint,
            pagePoint: pagePoint,
            nonce: arm?.nonce ?? epoch?.nonce ?? "",
            sequence: arm?.sequence ?? epoch?.sequence ?? 0,
            type: type,
            altKey: altKey,
            shiftKey: shiftKey,
            metaKey: metaKey,
            ctrlKey: ctrlKey
        )
        noteRecord(stored)
    }

    /// The context-menu event. Clears every frame, then accepts only a `contextmenu` record.
    func beginContextMenuGesture(_ event: NSEvent) {
        phase = nil
        resolveHolds(cancel: false)
        beginEpoch(event, kind: .contextMenu)
    }

    /// Drops the isolated-world handler's view before the content controller releases the handler.
    func releaseLinkHandler() {
        noteUnrelatedInput()
        linkFrames.removeAll()
        linkHandler.webView = nil
    }

    func locatedLink(matching url: URL) -> Bool {
        if epoch?.records.contains(where: { $0.record.url == url }) == true { return true }
        return parked.values.contains { $0.record.url == url }
    }

    /// Top-left page point of a window event, or nil when the event is for another window.
    /// Remove page zoom and pinch magnification. The captured visual-viewport offset
    /// is applied during comparison, since public native API does not expose it.
    func pagePoint(for event: NSEvent) -> CGPoint? {
        guard let window = self.window, window.windowNumber != 0 else { return nil }
        guard event.window === window || event.windowNumber == window.windowNumber else { return nil }
        let viewPoint = convert(event.locationInWindow, from: nil)
        let scale = (pageZoom > 0 ? pageZoom : 1) * (magnification > 0 ? magnification : 1)
        let cssY = isFlipped ? viewPoint.y : bounds.height - viewPoint.y
        return CGPoint(x: viewPoint.x / scale, y: cssY / scale)
    }

    var optionSuppressionArmed: Bool {
        guard case .click(let click) = phase, click.url != nil else { return false }
        return isFresh(click.pointer.armedAt, now: linkNow())
    }

    func noteOptionMouseDown(_ event: NSEvent) {
        resolveHolds(cancel: false)
        guard let pagePoint = pagePoint(for: event) else {
            phase = nil
            #if DEBUG
            traceContextRecord("noteOptionMouseDown rejected: pointer window unavailable or mismatched")
            #endif
            clearGestureMemory()
            return
        }
        beginEpoch(event, kind: .optionClick)
        phase = .down(PointerGesture(
            windowNumber: event.windowNumber,
            pagePoint: pagePoint,
            timestamp: event.timestamp,
            armedAt: linkNow()
        ))
    }

    /// `distance` is the window-point move from mouse down. Opening requires a move under 4 points.
    /// A longer drag aborts the gesture, so a later download is not cancelled.
    /// The preview opens here, once, and only when this gesture collected exactly one valid record.
    func noteOptionMouseUp(distance: CGFloat) {
        guard case .down(let pointer) = phase else { return }
        guard distance < LinkCapture.maximumClickDistance else {
            phase = nil
            resolveHolds(cancel: false)
            return
        }
        if let epoch, epoch.ambiguous || epoch.dropped || epoch.cleared {
            phase = nil
            resolveHolds(cancel: false)
            return
        }
        let matches = (epoch?.records ?? []).filter { usable($0, pointer: pointer) }
        if matches.count >= 2 {
            markAmbiguous()
            phase = nil
            resolveHolds(cancel: false)
            return
        }
        if matches.count == 1, let stored = matches.first {
            commitClick(pointer, stored: stored)
            return
        }
        phase = nil
        resolveHolds(cancel: false)
    }

    /// A key, scroll, or click that is not this option gesture. The download token does not survive it.
    func noteUnrelatedInput() {
        #if DEBUG
        traceContextRecord("epoch retired by input")
        #endif
        phase = nil
        resolveHolds(cancel: false)
        clearGestureMemory()
    }

    func previewNavigationClaim(for action: WKNavigationAction) -> PreviewNavigationClaim {
        claim(for: LinkNavigationStamp(action))
    }

    /// Calls `done` once, on the main queue. `true` cancels that navigation.
    func holdPreviewNavigationClaim(for action: WKNavigationAction, done: @escaping (Bool) -> Void) {
        let stamp = LinkNavigationStamp(action)
        switch claim(for: stamp) {
        case .cancel:
            if consumePreviewSuppression(stamp: stamp) {
                done(true)
            } else {
                done(false)
            }
        case .allow:
            done(false)
        case .hold:
            let id = UUID()
            holds.append(Hold(id: id, stamp: stamp, done: done))
            DispatchQueue.main.asyncAfter(deadline: .now() + LinkCapture.correlationWindow) { [weak self] in
                self?.expireHold(id)
            }
        }
    }

    /// Cancels the option-click navigation once, when its URL is the link this epoch armed.
    /// Two iframes with one frame key are not compared: the epoch already has a single link.
    @discardableResult
    func consumePreviewSuppression(for action: WKNavigationAction) -> Bool {
        consumePreviewSuppression(stamp: LinkNavigationStamp(action))
    }

    @discardableResult
    func consumePreviewSuppression(stamp: LinkNavigationStamp) -> Bool {
        guard case .click(let click) = phase, let url = click.url else { return false }
        guard isFresh(click.pointer.armedAt, now: linkNow()) else {
            phase = nil
            return false
        }
        guard stamp.belongsToPointerClick, stamp.matches(url: url) else {
            return false
        }
        phase = nil
        clearGestureMemory()
        optionCancelCount += 1
        return true
    }

    /// An allowed navigation retires gesture authorization, but keeps live registrations.
    /// A fragment change stays. The option-click we already armed is not dropped here:
    /// that navigation is cancelled before this runs.
    func dropPendingLinkRecord(for action: WKNavigationAction) {
        let target = action.targetFrame
        let destination = action.request.url
        if target?.isMainFrame != false {
            let current = target?.request.url ?? url
            if sameDocument(destination, current) { return }
            dropAllPending()
            return
        }
        guard let target, !sameDocument(destination, target.request.url) else { return }
        drop(token: "", frame: LinkFrameKey(target))
    }

    /// A replacement main document committed. Document-start messages may already
    /// have arrived, so ask the current documents to repeat their registration.
    func linkDocumentDidCommit() {
        let frames = Array(linkFrames.values)
        linkFrames.removeAll()
        noteUnrelatedInput()
        for frame in frames {
            callAsyncJavaScript(
                "if (window.__rainRegisterLink) window.__rainRegisterLink(); return null;",
                arguments: [:], in: frame, in: Self.linkWorld, completionHandler: nil
            )
        }
        // Also covers a main document whose initial ready message is still in flight.
        callAsyncJavaScript(
            "if (window.__rainRegisterLink) window.__rainRegisterLink(); return null;",
            arguments: [:], in: nil, in: Self.linkWorld, completionHandler: nil
        )
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        #if DEBUG
        traceContextRecord("willOpenMenu entered: menu=\(ObjectIdentifier(menu))")
        #endif
        super.willOpenMenu(menu, with: event)
        #if DEBUG
        defer { contextMenuObserver?(menu) }
        #endif
        if shouldBeginMenuGesture(event) {
            beginContextMenuGesture(event)
        }
        #if DEBUG
        contextMenuPreparationObserver?(menu)
        #endif
        let record = takeMenuRecord(event, menu: menu)
        #if DEBUG
        lastMenuRecordDiagnostics = contextRecordDiagnostics
        #endif
        adoptPictureInPictureItem(in: menu, event: event)
        guard let record else { return }
        let items = (record.imageOnly ? [] : linkItems(for: record)) + (record.imageURL.map(imageItems(for:)) ?? [])
        guard !items.isEmpty else { return }
        let replacingLinks = !record.imageOnly
        let replacingImages = record.imageURL != nil
        let replaces: (NSMenuItem) -> Bool = { item in
            guard let identifier = item.identifier else { return false }
            return (replacingLinks && (Self.webKitLinkIdentifiers.contains(identifier) || identifier.rawValue.hasPrefix("rain.link.")))
                || (replacingImages && (Self.webKitImageIdentifiers.contains(identifier) || identifier.rawValue.hasPrefix("rain.image.")))
        }
        let insertion = menu.items.firstIndex(where: replaces)
        menu.items.removeAll(where: replaces)
        let index = insertion.map { min($0, menu.items.count) } ?? 0
        for (offset, item) in items.enumerated() {
            menu.insertItem(item, at: index + offset)
        }
    }

    func receiveLinkMessage(_ message: WKScriptMessage) {
        let facts = LinkCapture.facts(from: message.frameInfo)
        lastLinkFacts = facts
        lastLinkFrame = message.frameInfo
        let frame = LinkFrameKey(message.frameInfo)
        guard let body = message.body as? [String: Any] else {
            refusedLinkCount += 1
            return
        }
        if body["ready"] as? Bool == true, let token = body["token"] as? String, !token.isEmpty {
            // Registration never inherits an already armed gesture.
            linkFrames[token] = message.frameInfo
            return
        }
        // Dispatch completion can only revoke. Its original URL may predate replaceState;
        // match the pending event and WebKit's stable frame facts instead.
        if body["dispatchComplete"] as? Bool == true {
            guard let token = body["token"] as? String, !token.isEmpty,
                  let gesture = LinkCapture.gesture(from: body) else {
                refusedLinkCount += 1
                return
            }
            finishContextMenuDispatch(token: token, frame: frame, gesture: gesture,
                                      cancelled: body["cancelled"] as? Bool != false)
            return
        }
        guard let claimed = body["frame"] as? String,
              LinkCapture.frameMatches(claimed, facts: facts) else {
            refusedLinkCount += 1
            return
        }
        let token = postedToken(body["token"], frame: frame)
        if isDrop(body) {
            linkFrames.removeValue(forKey: token)
            drop(token: token, frame: frame)
            return
        }
        guard let gesture = LinkCapture.gesture(from: body) else {
            refusedLinkCount += 1
            return
        }
        let imageURL = (body["image"] as? String).flatMap(LinkCapture.imageURL)
        if gesture.clear && imageURL == nil {
            clearedLinkCount += 1
            if epoch == nil {
                #if DEBUG
                for stored in parked.values { traceContextRecord("parked rejected: non-image clear without epoch", stored: stored) }
                #endif
                parked.removeAll()
            }
            applyClear(token: token, gesture: gesture)
            return
        }
        let link = LinkCapture.accept(body: body, facts: facts)
        guard var record = link ?? imageURL.map({ LinkRecord(url: $0, text: "", imageOnly: true) }) else {
            refusedLinkCount += 1
            return
        }
        record.imageURL = imageURL
        acceptedLinkCount += 1
        // Geometry is produced in the isolated world of the WKFrameInfo sender.
        // Cross-origin or transformed frame ancestry has unknown geometry and fails closed.
        let stored = StoredLink(
            record: record,
            frame: frame,
            token: token,
            clientPoint: gesture.clientPoint,
            viewportOffset: gesture.viewportOffset,
            viewportScale: gesture.viewportScale,
            pagePoint: frame.isMainFrame ? gesture.clientPoint : Self.convertedFramePoint(body),
            nonce: gesture.nonce,
            sequence: gesture.sequence,
            type: gesture.type,
            altKey: gesture.altKey,
            shiftKey: gesture.shiftKey,
            metaKey: gesture.metaKey,
            ctrlKey: gesture.ctrlKey
        )
        #if DEBUG
        lastCaptureDiagnostics = "type=\(stored.type), image=\(record.imageURL != nil), mainFrame=\(frame.isMainFrame), point=\(stored.clientPoint), viewportOffset=\(stored.viewportOffset), viewportScale=\(stored.viewportScale), sequence=\(stored.sequence)"
        #endif
        noteRecord(stored)
    }

    private static func convertedFramePoint(_ body: [String: Any]) -> CGPoint? {
        guard let x = body["pageX"] as? Double, let y = body["pageY"] as? Double,
              x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }

    private func installLinkCapture() {
        let controller = configuration.userContentController
        let source = BrowserScripts.rawSource(named: "link-context", replacements: ["link_handler": Self.linkHandlerName])
        guard !source.isEmpty else { return }
        guard !controller.userScripts.contains(where: { $0.source.contains("/* rain-link-context */") }) else { return }
        linkHandler.webView = self
        controller.add(linkHandler, contentWorld: Self.linkWorld, name: Self.linkHandlerName)
        controller.addUserScript(
            WKUserScript(
                source: source,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: Self.linkWorld
            )
        )
    }

    private func claim(for stamp: LinkNavigationStamp) -> PreviewNavigationClaim {
        switch phase {
        case nil:
            return .allow
        case .down:
            return stamp.belongsToPointerClick ? .hold : .allow
        case .click(let click):
            guard stamp.belongsToPointerClick else { return .allow }
            guard isFresh(click.pointer.armedAt, now: linkNow()) else {
                phase = nil
                return .allow
            }
            guard let url = click.url else { return .hold }
            return stamp.matches(url: url) ? .cancel : .allow
        }
    }

    private func commitClick(_ pointer: PointerGesture, stored: StoredLink) {
        if var current = epoch {
            #if DEBUG
            traceEpochCandidates("epoch consumed: option-click preview")
            #endif
            current.records = []
            current.nonce = ""
            epoch = current
        }
        phase = .click(ClickGesture(pointer: pointer, url: stored.record.url, opened: true))
        resolveHoldsForCommittedClick()
        linkDelegate?.rainWebViewOpenPreview(stored.record.url)
    }

    /// WebKit's asynchronous menu callback can carry an older, non-input kit event.
    /// Only a strictly newer mouse/key event may replace an existing native gesture.
    private func shouldBeginMenuGesture(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp, .mouseMoved,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .mouseEntered, .mouseExited, .scrollWheel, .keyDown, .keyUp, .flagsChanged:
            break
        default:
            #if DEBUG
            traceContextRecord("willOpenMenu keeps epoch: non-input event type=\(event.type.rawValue), uptime=\(event.timestamp), epochUptime=\(epoch?.identity.timestamp.description ?? "nil")")
            #endif
            return false
        }
        if let epoch, event.timestamp <= epoch.identity.timestamp {
            #if DEBUG
            traceContextRecord("willOpenMenu keeps epoch: older or equal input event type=\(event.type.rawValue), native time deltaMS=\((event.timestamp - epoch.identity.timestamp) * 1000)")
            #endif
            return false
        }
        return !continuesMenuGesture(event)
    }

    /// The monitor already began this gesture on a native mouse/keyboard menu trigger.
    /// WebKit may open with that event, a copy, or a kit event in the same window. A new
    /// `beginContextMenuGesture` replaces the epoch before this runs.
    private func continuesMenuGesture(_ event: NSEvent) -> Bool {
        #if DEBUG
        traceContextRecord("willOpenMenu: type=\(event.type.rawValue), uptime=\(event.timestamp), window=\(event.windowNumber), epochType=\(epoch?.identity.type.description ?? "nil"), epochUptime=\(epoch?.identity.timestamp.description ?? "nil")")
        #endif
        guard let epoch else {
            #if DEBUG
            traceContextRecord("willOpenMenu starts epoch: missing epoch")
            #endif
            return false
        }
        guard epoch.identity.windowNumber == event.windowNumber else {
            #if DEBUG
            traceContextRecord("willOpenMenu starts epoch: window mismatch (epoch=\(epoch.identity.windowNumber), menu=\(event.windowNumber))")
            #endif
            return false
        }
        if epoch.identity.type == event.type.rawValue && epoch.identity.timestamp == event.timestamp {
            #if DEBUG
            traceContextRecord("willOpenMenu continues: same native event")
            #endif
            return true
        }
        guard [NSEvent.EventType.rightMouseDown, .leftMouseDown, .keyDown]
            .contains(where: { $0.rawValue == epoch.identity.type }) else {
            #if DEBUG
            traceContextRecord("willOpenMenu starts epoch: previous event is not a menu trigger")
            #endif
            return false
        }
        let began = epoch.identity.timestamp
        let continues = event.timestamp >= began && event.timestamp - began <= LinkCapture.correlationWindow
        #if DEBUG
        traceContextRecord("willOpenMenu \(continues ? "continues" : "starts epoch"): native time deltaMS=\((event.timestamp - began) * 1000)")
        #endif
        return continues
    }

    /// One context-menu record, bound to one menu. Repeated preparation of that menu
    /// is idempotent; another menu cannot reuse the consumed gesture.
    private func takeMenuRecord(_ event: NSEvent, menu: NSMenu) -> LinkRecord? {
        guard var current = epoch else {
            #if DEBUG
            traceContextRecord("takeMenuRecord rejected: no epoch")
            #endif
            return nil
        }
        // Use native uptime, not the callback's possibly stale timestamp or wall time.
        let age = linkUptime() - current.identity.timestamp
        guard age >= 0, age <= 1 else {
            #if DEBUG
            traceContextRecord("epoch expired: native gesture ageMS=\(age * 1000)")
            traceEpochCandidates("epoch expired")
            #endif
            epoch = nil
            return nil
        }
        guard current.kind == .contextMenu,
              !current.ambiguous, !current.dropped, !current.cleared else {
            #if DEBUG
            let reason = "takeMenuRecord rejected: kind=\(current.kind), ambiguous=\(current.ambiguous), dropped=\(current.dropped), cleared=\(current.cleared)"
            traceContextRecord(reason)
            traceEpochCandidates(reason)
            #endif
            return nil
        }
        // A stale or kit callback can preserve the epoch without carrying its location.
        let isEpochEvent = current.identity == EventIdentity(event)
        guard let pagePoint = isEpochEvent ? pagePoint(for: event) : current.pagePoint else {
            #if DEBUG
            traceContextRecord("takeMenuRecord rejected: pointer window unavailable or mismatched")
            traceEpochCandidates("takeMenuRecord rejected: pointer window unavailable or mismatched")
            #endif
            return nil
        }
        let pointer = PointerGesture(
            windowNumber: current.identity.windowNumber,
            pagePoint: pagePoint,
            timestamp: current.identity.timestamp,
            armedAt: linkNow()
        )
        if let authorization = current.menuAuthorization {
            guard authorization.menu === menu else {
                #if DEBUG
                traceContextRecord("takeMenuRecord rejected: consumed by another menu (alive=\(authorization.menu != nil))", stored: authorization.stored)
                #endif
                return nil
            }
            #if DEBUG
            traceContextRecord("takeMenuRecord reused: same authorized menu", stored: authorization.stored)
            #endif
            return authorization.stored.record
        }
        let candidates = current.records.filter { belongsToGesture($0, current) }
        let matches = candidates.filter { usable($0, pointer: pointer) }
        #if DEBUG
        if candidates.count == 1, let single = candidates.first {
            traceContextRecord("single candidate distance \(distance(single, to: pointer))", stored: single)
        }
        #endif
        guard matches.count == 1, let stored = matches.first else {
            #if DEBUG
            traceContextRecord("takeMenuRecord rejected: \(matches.count) usable of \(current.records.count) epoch candidates")
            #endif
            if current.records.count >= 2 {
                markAmbiguous()
            }
            return nil
        }
        current.records = []
        current.nonce = ""
        current.menuAuthorization = MenuAuthorization(menu: menu, stored: stored)
        epoch = current
        #if DEBUG
        traceContextRecord("takeMenuRecord consumed: epoch → menu authorization \(ObjectIdentifier(menu))", stored: stored)
        #endif
        return stored.record
    }

    /// Every frame must provide a known top-level viewport point under the pointer.
    private func usable(_ stored: StoredLink, pointer: PointerGesture) -> Bool {
        let separation = distance(stored, to: pointer)
        let accepted = separation < LinkCapture.maximumClickDistance
        #if DEBUG
        traceContextRecord("usable \(accepted ? "accepted" : "rejected"): distance \(separation) (required < \(LinkCapture.maximumClickDistance)), pointer=\(pointer.pagePoint)", stored: stored)
        #endif
        return accepted
    }

    private func beginEpoch(_ event: NSEvent, kind: EpochKind) {
        #if DEBUG
        traceContextRecord("beginEpoch: kind=\(kind), type=\(event.type.rawValue), uptime=\(event.timestamp), window=\(event.windowNumber)")
        for stored in parked.values { traceContextRecord("parked rejected on begin: pre-epoch record", stored: stored) }
        traceEpochCandidates("epoch rejected on begin: replaced by new native gesture")
        #endif
        parked.removeAll()
        gestureSequence += 1
        let nonce = UUID().uuidString
        epoch = GestureEpoch(
            identity: EventIdentity(event),
            kind: kind,
            pagePoint: pagePoint(for: event),
            nonce: nonce,
            sequence: gestureSequence,
            ambiguous: false,
            dropped: false,
            cleared: false,
            posterToken: nil,
            records: []
        )
        // Calls and the native pointer event enter the web process in order. There is
        // no retroactive arm: the script never stamps an event it has already seen.
        for frame in linkFrames.values {
            callAsyncJavaScript(
                "if (window.__rainArmLink) window.__rainArmLink(nonce, sequence, type); return null;",
                arguments: ["nonce": nonce, "sequence": gestureSequence,
                            "type": kind == .contextMenu ? "contextmenu" : "mousedown"],
                in: frame, in: Self.linkWorld, completionHandler: nil
            )
        }
    }

    private func clearGestureMemory() {
        #if DEBUG
        traceContextRecord("clearGestureMemory: unrelated input or option pointer unavailable")
        for stored in parked.values { traceContextRecord("parked rejected: gesture memory cleared", stored: stored) }
        traceEpochCandidates("epoch rejected: gesture memory cleared")
        #endif
        parked.removeAll()
        epoch = nil
    }

    private func park(_ stored: StoredLink) {
        // Unarmed observations may be parked for diagnostics, never an old authorization.
        guard stored.nonce.isEmpty, stored.sequence == 0 else { return }
        #if DEBUG
        if let previous = parked[stored.token] { traceContextRecord("parked rejected: replaced by same token", stored: previous) }
        traceContextRecord("parked: no native epoch", stored: stored)
        #endif
        parked[stored.token] = stored
        lastAcceptedURL = stored.record.url
        locatedLinkCount += 1
    }

    /// A context-menu gesture takes a `contextmenu` record. An option-click takes a
    /// `mousedown` with Alt and no other modifier. A `click` never authorizes either.
    private func matchesKind(_ stored: StoredLink, _ kind: EpochKind) -> Bool {
        if stored.record.imageOnly, kind == .optionClick { return false }
        switch kind {
        case .contextMenu:
            return stored.type == "contextmenu"
        case .optionClick:
            return stored.type == "mousedown"
                && stored.altKey
                && !stored.shiftKey
                && !stored.metaKey
                && !stored.ctrlKey
        }
    }

    private func belongsToGesture(_ stored: StoredLink, _ current: GestureEpoch) -> Bool {
        guard matchesKind(stored, current.kind) else {
            #if DEBUG
            traceContextRecord("noteRecord rejected: kind (epoch=\(current.kind), alt=\(stored.altKey), shift=\(stored.shiftKey), meta=\(stored.metaKey), ctrl=\(stored.ctrlKey))", stored: stored)
            #endif
            return false
        }
        guard !current.nonce.isEmpty, stored.nonce == current.nonce,
              stored.sequence == current.sequence else { return false }
        return true
    }

    private func belongsToGesture(_ gesture: LinkCapture.GestureReport, _ current: GestureEpoch) -> Bool {
        let kindMatches: Bool
        switch current.kind {
        case .contextMenu:
            kindMatches = gesture.type == "contextmenu"
        case .optionClick:
            kindMatches = gesture.type == "mousedown"
                && gesture.altKey
                && !gesture.shiftKey
                && !gesture.metaKey
                && !gesture.ctrlKey
        }
        return kindMatches && !current.nonce.isEmpty && gesture.nonce == current.nonce
            && gesture.sequence == current.sequence
    }

    /// Collects menu candidates for pointer disambiguation. A second option-click record fails closed.
    /// The option-click decision waits for mouse-up. Nothing here commits a click.
    private func noteRecord(_ stored: StoredLink) {
        guard var current = epoch else {
            park(stored)
            return
        }
        guard !clickCommitted else {
            #if DEBUG
            traceContextRecord("noteRecord rejected: option click already committed", stored: stored)
            #endif
            return
        }
        guard belongsToGesture(stored, current) else { return }
        guard !current.ambiguous, !current.dropped else {
            #if DEBUG
            traceContextRecord("noteRecord rejected: ambiguous=\(current.ambiguous), dropped=\(current.dropped)", stored: stored)
            #endif
            return
        }
        if current.cleared {
            if current.posterToken != stored.token {
                #if DEBUG
                traceContextRecord("noteRecord rejected: different token after clear", stored: stored)
                #endif
                markAmbiguous()
                return
            }
            current.cleared = false
        }
        if (current.kind == .optionClick && !current.records.isEmpty) || current.menuAuthorization != nil {
            #if DEBUG
            traceContextRecord("noteRecord rejected: second authorizing record", stored: stored)
            #endif
            markAmbiguous()
            return
        }
        #if DEBUG
        traceContextRecord("noteRecord accepted into epoch: sequence=\(stored.sequence)", stored: stored)
        #endif
        current.posterToken = stored.token
        current.records.append(stored)
        epoch = current
        lastAcceptedURL = stored.record.url
        locatedLinkCount += 1
    }

    /// A document token alone spans many gestures. Match the exact event as well so a
    /// delayed cancellation cannot retire a newer gesture in the same frame.
    private func finishContextMenuDispatch(
        token: String, frame: LinkFrameKey, gesture: LinkCapture.GestureReport, cancelled: Bool
    ) {
        guard cancelled, gesture.type == "contextmenu" else { return }
        func matches(_ stored: StoredLink) -> Bool {
            stored.type == gesture.type && stored.token == token
                && stored.nonce == gesture.nonce && stored.sequence == gesture.sequence
                && stored.frame.isMainFrame == frame.isMainFrame
                && stored.frame.origin == frame.origin
        }
        if let stored = parked[token], matches(stored) {
            parked.removeValue(forKey: token)
        }
        guard let current = epoch, current.kind == .contextMenu,
              current.records.contains(where: matches)
                || current.menuAuthorization.map({ matches($0.stored) }) == true else { return }
        #if DEBUG
        traceContextRecord("retired: page cancelled")
        traceEpochCandidates("retired: page cancelled")
        #endif
        // An unobserved menu path between dispatch and cancellation arrival can still use
        // A's record, bounded by the 1 s epoch expiry.
        epoch = nil
    }

    private func applyClear(token: String, gesture: LinkCapture.GestureReport) {
        guard var current = epoch else { return }
        guard !clickCommitted else { return }
        guard belongsToGesture(gesture, current) else { return }
        guard !current.ambiguous else { return }
        if let poster = current.posterToken, poster != token, !current.records.isEmpty {
            markAmbiguous()
            return
        }
        #if DEBUG
        traceContextRecord("applyClear: matching gesture, sequence=\(gesture.sequence)")
        traceEpochCandidates("epoch rejected: matching clear")
        #endif
        current.records = []
        current.posterToken = token
        current.cleared = true
        epoch = current
    }

    /// Two authorizing records. The preview is not opened here, and an open preview is left
    /// as the mouse-up or menu decision already made it.
    private func markAmbiguous() {
        guard var current = epoch else { return }
        #if DEBUG
        traceContextRecord("markAmbiguous: multiple authorizing posters/records")
        traceEpochCandidates("epoch rejected: ambiguous")
        #endif
        current.ambiguous = true
        current.records = []
        current.cleared = false
        epoch = current
    }

    private func drop(token: String, frame: LinkFrameKey) {
        var removed = false
        if let stored = parked.removeValue(forKey: token) {
            #if DEBUG
            traceContextRecord("parked rejected: document drop by token", stored: stored)
            #endif
            removed = true
        }
        let matching = parked.compactMap { entry -> String? in
            entry.value.frame == frame ? entry.key : nil
        }
        for key in matching {
            #if DEBUG
            if let stored = parked[key] { traceContextRecord("parked rejected: document drop by frame", stored: stored) }
            #endif
            parked.removeValue(forKey: key)
            removed = true
        }
        if var current = epoch, !clickCommitted {
            let poster = current.posterToken
            let before = current.records.count
            current.records.removeAll { stored in
                let matches = poster == token || stored.token == token || stored.frame == frame
                #if DEBUG
                if matches { traceContextRecord("epoch rejected: document drop", stored: stored) }
                #endif
                return matches
            }
            let authorized = current.menuAuthorization?.stored
            let dropsMenu = authorized.map { poster == token || $0.token == token || $0.frame == frame } ?? false
            if current.records.count != before || dropsMenu {
                #if DEBUG
                if dropsMenu, let authorized { traceContextRecord("menu authorization rejected: document drop", stored: authorized) }
                #endif
                current.dropped = true
                current.menuAuthorization = nil
                epoch = current
                removed = true
            }
        }
        if removed { droppedLinkCount += 1 }
    }

    private func dropAllPending() {
        phase = nil
        resolveHolds(cancel: false)
        defer { epoch = nil }
        #if DEBUG
        for stored in parked.values { traceContextRecord("parked rejected: main document navigation", stored: stored) }
        if !clickCommitted { traceEpochCandidates("epoch rejected: main document navigation") }
        #endif
        let hadParked = !parked.isEmpty
        parked.removeAll()
        var hadEpoch = false
        if !clickCommitted, var current = epoch, !current.records.isEmpty || current.menuAuthorization != nil {
            current.records = []
            current.menuAuthorization = nil
            current.dropped = true
            epoch = current
            hadEpoch = true
        }
        if hadParked || hadEpoch { droppedLinkCount += 1 }
    }

    private var clickCommitted: Bool {
        if case .click(let click) = phase, click.url != nil { return true }
        return false
    }

    private func sameDocument(_ destination: URL?, _ current: URL?) -> Bool {
        guard let destination, let current else { return false }
        let left = LinkCapture.documentKey(destination)
        let right = LinkCapture.documentKey(current)
        return !left.isEmpty && left == right
    }

    private func postedToken(_ value: Any?, frame: LinkFrameKey) -> String {
        if let token = value as? String, !token.isEmpty { return token }
        return defaultToken(frame)
    }

    private func defaultToken(_ frame: LinkFrameKey) -> String {
        if frame.isMainFrame { return "main" }
        return "frame:\(frame.origin)|\(frame.requestURL ?? "")"
    }

    private func isDrop(_ body: [String: Any]) -> Bool {
        if let value = body["drop"] as? Bool { return value }
        if let value = body["drop"] as? NSNumber { return value.boolValue }
        return false
    }

    private func distance(_ stored: StoredLink, to pointer: PointerGesture) -> CGFloat {
        guard let pagePoint = stored.pagePoint else { return .greatestFiniteMagnitude }
        // Under WKWebView magnification (pinch), WebKit's clientX/clientY already match the
        // native pointer divided by the scale; adding the visual viewport offset double-counts it.
        // Ordinary document scrolling is already in clientX/clientY too.
        return hypot(pagePoint.x - pointer.pagePoint.x, pagePoint.y - pointer.pagePoint.y)
    }

    private func isFresh(_ start: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Bool {
        now - start < .seconds(1)
    }

    private func resolveHoldsForCommittedClick() {
        let pending = holds
        holds = []
        var consumed = false
        for hold in pending {
            if !consumed, consumePreviewSuppression(stamp: hold.stamp) {
                consumed = true
                hold.done(true)
            } else {
                hold.done(false)
            }
        }
    }

    private func resolveHolds(cancel: Bool) {
        let pending = holds
        holds = []
        for hold in pending {
            hold.done(cancel)
        }
    }

    private func expireHold(_ id: UUID) {
        guard let index = holds.firstIndex(where: { $0.id == id }) else { return }
        let hold = holds.remove(at: index)
        hold.done(false)
        if case .click(let click) = phase, click.url == nil, holds.isEmpty {
            if linkUptime() - click.pointer.timestamp > LinkCapture.correlationWindow {
                phase = nil
            }
        }
    }

    private func imageItems(for url: URL) -> [NSMenuItem] {
        let record = LinkRecord(url: url, text: "")
        var items: [NSMenuItem] = []
        if LinkCapture.isOpenable(url) {
            items.append(item("Open Image in New Tab", identifier: "rain.image.openInNewTab", action: #selector(openImageInNewTab(_:)), record: record))
        }
        items.append(item("Save Image As…", identifier: "rain.image.saveAs", action: #selector(saveImage(_:)), record: record))
        if url.scheme?.lowercased() != "data" || url.absoluteString.utf8.count < 2 * 1024 {
            items.append(item("Copy Image Address", identifier: "rain.image.copyAddress", action: #selector(copyLink(_:)), record: record))
        }
        return items
    }

    @objc private func saveImage(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url else { return }
        linkDelegate?.rainWebViewSaveImage(url)
    }

    @objc private func openImageInNewTab(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url, LinkCapture.isOpenable(url) else { return }
        linkDelegate?.rainWebViewOpenImageInNewTab(url)
    }

    private func linkItems(for record: LinkRecord) -> [NSMenuItem] {
        let readingList = item(
            "Add Link to Reading List",
            identifier: "rain.link.addToReadingList",
            action: #selector(addLinkToReadingList(_:)),
            record: record
        )
        readingList.isEnabled = linkDelegate?.rainWebViewDisablesReadingList() != true
        let split = item("Open in Split", identifier: "rain.link.openInSplit", action: #selector(openLinkInSplit(_:)), record: record)
        split.isEnabled = linkDelegate?.rainWebViewCanSplit() == true
        return [
            split,
            item("Open Link in New Tab", identifier: "rain.link.openInNewTab", action: #selector(openLinkInNewTab(_:)), record: record),
            item("Open Link in New Window", identifier: "rain.link.openInNewWindow", action: #selector(openLinkInNewWindow(_:)), record: record),
            item("Open in Preview", identifier: "rain.link.openInPreview", action: #selector(openLinkInPreview(_:)), record: record),
            item("Download Linked File", identifier: "rain.link.downloadLinkedFile", action: #selector(downloadLinkedFile(_:)), record: record),
            readingList,
            item("Copy Link", identifier: "rain.link.copyLink", action: #selector(copyLink(_:)), record: record),
        ]
    }

    /// WebKit's Picture in Picture is off in a macOS web view, so its own Enter Picture in
    /// Picture item on a video's menu is always disabled. Float Video takes its place and
    /// symbol and floats the video right-clicked, in any frame (mac-floating-videos 1.C). The
    /// page reported that video while WebKit dispatched `contextmenu`, before this menu: a
    /// report older than the click is another right-click's. With none, or a tab that can't
    /// float, WebKit's disabled item stays.
    private func adoptPictureInPictureItem(in menu: NSMenu, event: NSEvent) {
        guard let index = menu.items.firstIndex(where: { $0.identifier == Self.webKitPictureInPictureIdentifier }) else { return }
        let clicked: TimeInterval = [.rightMouseDown, .leftMouseDown, .otherMouseDown].contains(event.type)
            ? event.timestamp : ProcessInfo.processInfo.systemUptime - 1
        guard let video = linkDelegate?.rainWebViewMenuVideo(reportedSince: clicked) else { return }
        let item = NSMenuItem(title: "Float Video", action: #selector(floatVideo(_:)), keyEquivalent: "")
        item.target = self
        item.image = menu.items[index].image
        item.identifier = NSUserInterfaceItemIdentifier("rain.media.floatVideo")
        item.representedObject = MenuVideoBox(video)
        menu.removeItem(at: index)
        menu.insertItem(item, at: index)
    }

    private final class MenuVideoBox {
        let video: SidebarMediaState.MenuVideo
        init(_ video: SidebarMediaState.MenuVideo) { self.video = video }
    }

    @objc private func floatVideo(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? MenuVideoBox else { return }
        linkDelegate?.rainWebViewFloat(box.video)
    }

    private func item(_ title: String, identifier: String, action: Selector, record: LinkRecord) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        item.representedObject = LinkMenuPayload(url: record.url, text: record.text)
        item.setAccessibilityLabel(title)
        item.setAccessibilityIdentifier(identifier)
        return item
    }

    private func payload(_ sender: NSMenuItem) -> LinkMenuPayload? {
        sender.representedObject as? LinkMenuPayload
    }

    @objc private func openLinkInNewTab(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url else { return }
        linkDelegate?.rainWebViewOpenInNewTab(url)
    }

    @objc private func openLinkInNewWindow(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url else { return }
        linkDelegate?.rainWebViewOpenInNewWindow(url)
    }

    @objc private func openLinkInSplit(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url, linkDelegate?.rainWebViewCanSplit() == true else { return }
        linkDelegate?.rainWebViewOpenInSplit(url)
    }

    @objc private func openLinkInPreview(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url else { return }
        linkDelegate?.rainWebViewOpenPreview(url)
    }

    @objc private func downloadLinkedFile(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url else { return }
        linkDelegate?.rainWebViewDownload(url)
    }

    @objc private func addLinkToReadingList(_ sender: NSMenuItem) {
        guard let payload = payload(sender), linkDelegate?.rainWebViewDisablesReadingList() != true else { return }
        linkDelegate?.rainWebViewAddToReadingList(payload.url, title: payload.text)
    }

    @objc private func copyLink(_ sender: NSMenuItem) {
        guard let url = payload(sender)?.url else { return }
        let board = contextPasteboard()
        board.clearContents()
        board.setString(url.absoluteString, forType: .string)
    }
}

private final class LinkMenuPayload: NSObject {
    let url: URL
    let text: String

    init(url: URL, text: String) {
        self.url = url
        self.text = text
    }
}

private final class LinkScriptHandler: NSObject, WKScriptMessageHandler {
    weak var webView: RainWebView?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        webView?.receiveLinkMessage(message)
    }
}

extension BrowserSession: RainWebViewLinkDelegate {
    func rainWebViewOpenInSplit(_ url: URL) { onOpenLinkInSplit?(url) }
    func rainWebViewCanSplit() -> Bool { !isPrivate && canOpenLinkInSplit?() == true }

    func rainWebViewOpenInNewTab(_ url: URL) {
        onOpenLinkInNewTab?(url)
    }

    func rainWebViewOpenImageInNewTab(_ url: URL) { onOpenImageInNewTab?(url) }

    func rainWebViewOpenInNewWindow(_ url: URL) {
        onOpenLinkInNewWindow?(url)
    }

    func rainWebViewOpenPreview(_ url: URL) {
        onOpenLinkPreview?(url)
    }

    func rainWebViewDownload(_ url: URL) {
        downloadLinkedFile(at: url)
    }

    func rainWebViewSaveImage(_ url: URL) { downloadLinkedFile(at: url, asksForDestination: true) }

    func rainWebViewAddToReadingList(_ url: URL, title: String) {
        guard !isPrivate else { return }
        onAddLinkToReadingList?(url, title)
    }

    func rainWebViewDisablesReadingList() -> Bool {
        isPrivate
    }

    func rainWebViewMenuVideo(reportedSince since: TimeInterval) -> SidebarMediaState.MenuVideo? {
        FloatingVideos.shared.menuVideo(for: self, reportedSince: since)
    }
    func rainWebViewFloat(_ video: SidebarMediaState.MenuVideo) { FloatingVideos.shared.menuRequest(self, video: video) }
}
