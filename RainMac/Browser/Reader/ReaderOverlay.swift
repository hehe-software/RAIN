// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Sessions whose web view is on screen. The new shell can be found this way once
/// its page view is in the window; the current shell is also found by its window controller.
@MainActor
enum LiveBrowserSessions {
    private struct Box {
        weak var session: BrowserSession?
    }

    private static var boxes: [Box] = []

    static func remember(_ session: BrowserSession) {
        boxes.removeAll { $0.session == nil }
        guard !boxes.contains(where: { $0.session === session }) else { return }
        boxes.append(Box(session: session))
    }

    static func forget(_ session: BrowserSession) {
        boxes.removeAll { $0.session == nil || $0.session === session }
    }

    static func session(in window: NSWindow) -> BrowserSession? {
        boxes.lazy.compactMap(\.session).first { $0.webView?.window === window }
    }
}

/// One Reader, presented as a child window over the browser window's content view
/// so it does not depend on which shell owns the window.
@MainActor
final class ReaderPresenter {
    static let shared = ReaderPresenter()
    /// One overlay per session, so opening Reader in another window leaves this one in place.
    private var overlays: [UUID: ReaderOverlay] = [:]

    func present(session: BrowserSession, article: ReaderArticle) {
        guard let parent = parentWindow(for: session) else { return }
        if let existing = overlays[session.id], existing.parentWindow !== parent {
            existing.close()
            overlays[session.id] = nil
        }
        if overlays[session.id] == nil {
            overlays[session.id] = ReaderOverlay(
                session: session,
                parent: parent,
                contentRules: session.readerContentRules()
            )
        }
        if let owner = parent.windowController as? BrowserWindowController, owner.libraryState.isOpen {
            overlays[session.id]?.setLibraryCovered(true, restore: false)
        }
        overlays[session.id]?.update(article: article, settings: session.readerSettings)
    }

    /// Integration seam for BrowserSession.showReader: reuse only the same
    /// document's still-visible outgoing article, before scheduling extraction.
    func retainedArticle(for session: BrowserSession) -> ReaderArticle? {
        guard let overlay = overlays[session.id], overlay.parentWindow === parentWindow(for: session),
              overlay.documentGeneration == session.reader.documentGeneration else { return nil }
        return overlay.outgoingArticle
    }

    func applySettings(_ settings: BrowserReaderSettings, sessionID: UUID) {
        overlays[sessionID]?.apply(settings: settings)
    }

    func hide(sessionID: UUID) {
        guard let closing = overlays[sessionID] else { return }
        closing.close { [weak self, weak closing] in
            guard let self, self.overlays[sessionID] === closing else { return }
            self.overlays[sessionID] = nil
        }
    }

    func setLibraryCovered(_ covered: Bool, in window: NSWindow, restoring sessionIDs: Set<UUID> = []) {
        for (id, overlay) in overlays where overlay.parentWindow === window {
            overlay.setLibraryCovered(covered, restore: sessionIDs.contains(id))
        }
    }

    func isPresenting(_ sessionID: UUID) -> Bool {
        overlays[sessionID]?.isPresenting == true
    }

    func overlayWindow(for sessionID: UUID) -> NSWindow? {
        overlays[sessionID]?.overlayWindow
    }

    func readerWebView(for sessionID: UUID) -> WKWebView? {
        overlays[sessionID]?.readerWebView
    }

    func readerViewController(for sessionID: UUID) -> ReaderViewController? {
        overlays[sessionID]?.controller
    }

    private func parentWindow(for session: BrowserSession) -> NSWindow? {
        if let window = session.webView?.window { return window }
        var candidate = NSApp.keyWindow
        while let window = candidate {
            if let controller = window.windowController as? BrowserWindowController, controller.session === session {
                return window
            }
            candidate = window.parent
        }
        return nil
    }
}

@MainActor
private final class ReaderOverlay {
    let sessionID: UUID
    private(set) var documentGeneration: UUID
    var outgoingArticle: ReaderArticle? {
        closed && window.isVisible ? controller.displayedArticle : nil
    }
    private(set) weak var parentWindow: NSWindow?
    private weak var session: BrowserSession?
    private let window: ReaderOverlayWindow
    fileprivate let controller: ReaderViewController
    var overlayWindow: NSWindow { window }
    var readerWebView: WKWebView { controller.webView }
    var isPresenting: Bool { !closed }
    private var monitor: Any?
    private var observations: [NSObjectProtocol] = []
    private var closed = false
    private var libraryCovered = false
    private var motionGeneration = MotionGeneration()

    init(session: BrowserSession, parent: NSWindow, contentRules: ReaderContentRules) {
        sessionID = session.id
        documentGeneration = session.reader.documentGeneration
        self.session = session
        parentWindow = parent
        let controller = ReaderViewController(contentRules: contentRules)
        controller.bindContentRules { [weak session] in
            session?.readerContentRules() ?? .blockingUnavailable
        }
        self.controller = controller
        let window = ReaderOverlayWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.hasShadow = false
        window.isMovable = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.ignoresCycle]
        window.title = "Reader"
        window.titleVisibility = .hidden
        window.contentViewController = controller
        self.window = window
        controller.onOpenLink = { [weak self] url in
            self?.session?.openFromReader(url)
        }
        controller.onClose = { [weak self] in
            self?.session?.hideReader()
        }
        controller.onSettings = { [weak self] settings in
            self?.session?.updateReaderSettings(settings)
        }
        parent.addChildWindow(window, ordered: .above)
        observe(parent)
        // Follow ancestor movement as well as clip resizing during sidebar/split motion.
        var surface: NSView? = session.pageCardHost?.contentClipView ?? session.webView
        while let observed = surface {
            observed.postsFrameChangedNotifications = true
            observations.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: observed, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.align() }
            })
            surface = observed.superview
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return event }
                return self.handleKey(event)
            }
        }
    }

    func setLibraryCovered(_ covered: Bool, restore: Bool) {
        libraryCovered = covered
        if covered { window.orderOut(nil) }
        else if restore, !closed { align(); WindowOrdering.orderFront(window) }
    }

    func update(article: ReaderArticle, settings: BrowserReaderSettings) {
        let reopening = closed
        closed = false
        let token = motionGeneration.next()
        let wasVisible = window.isVisible
        // Reversing an outgoing presentation retains its document and scroll.
        // Extraction can supply a fresh article UUID; do not load it over live pixels.
        if !(reopening && wasVisible && controller.displayedArticle != nil
             && session?.reader.documentGeneration == documentGeneration) {
            controller.render(article: article, settings: settings)
            if let session { documentGeneration = session.reader.documentGeneration }
        }
        window.backgroundColor = .clear
        align()
        guard !wasVisible || reopening else { return }
        let view = controller.view
        if !wasVisible, let layer = view.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0
            CATransaction.commit()
        }
        if !libraryCovered { WindowOrdering.orderFront(window) }
        if let layer = view.layer {
            Motion.fade(layer, to: 1, duration: Motion.crossFades(parentWindow?.contentView) ? Motion.reduced : (Motion.animates(parentWindow?.contentView) ? Motion.overlayIn : 0)) { [weak self] in
                guard let self, self.motionGeneration.isCurrent(token) else { return }
            }
        }
    }

    func apply(settings: BrowserReaderSettings) {
        guard !closed, let article = controller.displayedArticle else { return }
        controller.render(article: article, settings: settings)
        window.backgroundColor = .clear
    }

    func close(completion: (() -> Void)? = nil) {
        guard !closed else { return }
        closed = true
        let token = motionGeneration.next()
        let finish = { [self] in
            guard motionGeneration.isCurrent(token), closed else { return }
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            observations.forEach { NotificationCenter.default.removeObserver($0) }
            observations = []
            controller.detach()
            parentWindow?.removeChildWindow(window)
            window.orderOut(nil)
            parentWindow = nil
            session = nil
            completion?()
        }
        if Motion.animates(parentWindow?.contentView) || Motion.crossFades(parentWindow?.contentView),
           let layer = controller.view.layer {
            Motion.fade(layer, to: 0, duration: Motion.crossFades(parentWindow?.contentView) ? Motion.reduced : Motion.overlayOut, completion: finish)
        } else { finish() }
    }

    private func observe(_ parent: NSWindow) {
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didMoveNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.willCloseNotification,
        ]
        for name in names {
            observations.append(NotificationCenter.default.addObserver(
                forName: name,
                object: parent,
                queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, !self.closed else { return }
                    if notification.name == NSWindow.willCloseNotification {
                        self.session?.hideReader()
                        return
                    }
                    self.align()
                }
            })
        }
    }

    private func align() {
        guard let parent = parentWindow, let clip = session?.pageCardHost?.contentClipView ?? session?.webView, clip.window === parent else { return }
        let inWindow = clip.convert(clip.bounds, to: nil)
        controller.view.layer?.cornerRadius = clip.layer?.cornerRadius ?? ChromeTokens.radiusCard
        controller.view.layer?.masksToBounds = true
        let screen = parent.convertToScreen(inWindow)
        guard screen.width > 1, screen.height > 1 else { return }
        window.setFrame(screen, display: true)
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard !closed, !libraryCovered, event.keyCode == 53 else { return event }
        // The browser overview owns Escape across all panes in its window.
        if (parentWindow?.windowController as? BrowserWindowController)?.tabOverview.isPresented == true { return event }
        if controller.isShowingSettings { return event }
        let source = event.window
        guard source === window || source === parentWindow else { return event }
        session?.hideReader()
        return nil
    }
}

private final class ReaderOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
