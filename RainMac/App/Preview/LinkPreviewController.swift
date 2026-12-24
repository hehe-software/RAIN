// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import Observation
import SwiftUI
import WebKit

/// The rounded card over the page. The page card clips, so the shadow sits on the outer view.
/// Radius 12 with the level-3 shadow, a 36 pt `.headerView` strip, and a 2 pt progress
/// line under the strip while loading (3.8).
@MainActor
final class LinkPreviewController: NSViewController {
    private let chrome = NSView()
    private let strip = NSVisualEffectView()
    private let stripHairline = PreviewHairline()
    private let progressLine = ProgressLineView()
    private let icon = PageSiteIcon()
    private let privateMarker = NSImageView()
    private let hostLabel = NSTextField(labelWithString: "")
    private let webContainer = NSView()
    private var webConstraints: [NSLayoutConstraint] = []
    private var embeddedWebView: WKWebView?
    private var recoveryHost: RecoveryHost?
    private var recoveryController: NSHostingController<PageRecovery>?
    private var recoverySession: BrowserSession?
    private var urlObservation: NSKeyValueObservation?
    var onSplit: (() -> Void)?
    var splitEnabled = false {
        didSet {
            guard oldValue != splitEnabled, let splitButton else { return }
            Motion.crossFadeContents(of: splitButton, duration: Motion.crossFades(splitButton) ? Motion.reduced : Motion.crossFade)
            splitButton.isEnabled = splitEnabled
        }
    }
    private var splitButton: NSButton?
    private var appearanceObserver: NSObjectProtocol?
    var onExpand: (() -> Void)?
    var onClose: (() -> Void)?

    deinit {
        if let appearanceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appearanceObserver)
        }
    }

    override func loadView() {
        let shadow = PreviewShadowHost()
        shadow.wantsLayer = true
        shadow.layer?.masksToBounds = false
        shadow.onAppearanceChange = { [weak self] in self?.applyStripMaterial() }
        shadow.applyElevation()
        shadow.setAccessibilityIdentifier("linkPreview")
        shadow.setAccessibilityLabel("Link preview")
        appearanceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyStripMaterial()
                (self?.view as? PreviewShadowHost)?.applyElevation()
            }
        }
        view = shadow

        chrome.wantsLayer = true
        chrome.translatesAutoresizingMaskIntoConstraints = false
        if let layer = chrome.layer {
            layer.cornerRadius = ChromeTokens.radiusPanel
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
        }
        shadow.addSubview(chrome)

        strip.translatesAutoresizingMaskIntoConstraints = false
        strip.wantsLayer = true
        chrome.addSubview(strip)

        stripHairline.translatesAutoresizingMaskIntoConstraints = false
        chrome.addSubview(stripHairline)
        progressLine.wantsLayer = true
        progressLine.translatesAutoresizingMaskIntoConstraints = false
        progressLine.isHidden = true
        progressLine.identifier = NSUserInterfaceItemIdentifier("linkPreviewProgress")
        chrome.addSubview(progressLine)

        privateMarker.image = SidebarSymbol.image("hand.raised.fill", size: .inline, description: "Private")
        privateMarker.contentTintColor = .systemIndigo
        privateMarker.isHidden = true
        privateMarker.setAccessibilityLabel("Private")
        privateMarker.setContentHuggingPriority(.required, for: .horizontal)

        hostLabel.font = .systemFont(ofSize: 13, weight: .medium)
        hostLabel.textColor = .labelColor
        hostLabel.lineBreakMode = .byTruncatingTail
        hostLabel.setAccessibilityIdentifier("linkPreviewHost")
        hostLabel.setAccessibilityLabel("Preview site")

        let leadingGroup = NSStackView(views: [icon, privateMarker, hostLabel])
        leadingGroup.orientation = .horizontal
        leadingGroup.alignment = .centerY
        leadingGroup.spacing = 8
        leadingGroup.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 0)
        leadingGroup.translatesAutoresizingMaskIntoConstraints = false
        strip.addSubview(leadingGroup)

        // The preview handles ⌘Return (Expand) and Escape (Close) itself; tooltips say so.
        let expand = button("Expand", symbol: "arrow.up.left.and.arrow.down.right", size: .row, action: #selector(expand(_:)),
                            identifier: "linkPreviewExpand", key: "⌘↩")
        let split = button("Split", symbol: "rectangle.split.2x1", size: .row, action: #selector(splitPreview(_:)),
                           identifier: "linkPreviewSplit", key: nil)
        splitButton = split
        split.isEnabled = splitEnabled
        let splitWrap = NSView()
        splitWrap.translatesAutoresizingMaskIntoConstraints = false
        splitWrap.addSubview(split)
        let close = button("Close", symbol: "xmark", size: .row, action: #selector(close(_:)), identifier: "linkPreviewClose",
                           key: "esc")
        strip.addSubview(expand)
        strip.addSubview(splitWrap)
        strip.addSubview(close)

        webContainer.translatesAutoresizingMaskIntoConstraints = false
        chrome.addSubview(webContainer)

        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: shadow.leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: shadow.trailingAnchor),
            chrome.topAnchor.constraint(equalTo: shadow.topAnchor),
            chrome.bottomAnchor.constraint(equalTo: shadow.bottomAnchor),

            strip.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),
            strip.topAnchor.constraint(equalTo: chrome.topAnchor),
            strip.heightAnchor.constraint(equalToConstant: ChromeTokens.headerStrip),

            icon.widthAnchor.constraint(equalToConstant: ChromeTokens.faviconRow),
            icon.heightAnchor.constraint(equalToConstant: ChromeTokens.faviconRow),
            leadingGroup.leadingAnchor.constraint(equalTo: strip.leadingAnchor),
            leadingGroup.centerYAnchor.constraint(equalTo: strip.centerYAnchor),

            close.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -8),
            close.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            splitWrap.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -ChromeTokens.space4),
            splitWrap.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            split.leadingAnchor.constraint(equalTo: splitWrap.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: splitWrap.trailingAnchor),
            split.topAnchor.constraint(equalTo: splitWrap.topAnchor),
            split.bottomAnchor.constraint(equalTo: splitWrap.bottomAnchor),
            expand.trailingAnchor.constraint(equalTo: splitWrap.leadingAnchor, constant: -ChromeTokens.space4),
            expand.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            expand.leadingAnchor.constraint(greaterThanOrEqualTo: leadingGroup.trailingAnchor, constant: 8),

            stripHairline.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            stripHairline.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),
            stripHairline.topAnchor.constraint(equalTo: strip.bottomAnchor),
            stripHairline.heightAnchor.constraint(equalToConstant: 1),

            progressLine.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            progressLine.topAnchor.constraint(equalTo: stripHairline.bottomAnchor),
            progressLine.heightAnchor.constraint(equalToConstant: ChromeTokens.progressHeight),
            progressLine.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),

            webContainer.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),
            webContainer.topAnchor.constraint(equalTo: progressLine.bottomAnchor),
            webContainer.bottomAnchor.constraint(equalTo: chrome.bottomAnchor),
        ])
        applyStripMaterial()
    }

    /// `.headerView` within the window; Reduce Transparency falls back to window background.
    private func applyStripMaterial() {
        strip.wantsLayer = true
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            chrome.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            strip.layer?.backgroundColor = SidebarAppearance.reduceTransparency ? NSColor.windowBackgroundColor.cgColor : nil
        }

        if SidebarAppearance.reduceTransparency {
            strip.material = .windowBackground
            strip.blendingMode = .withinWindow
            strip.state = .active
        } else {
            strip.material = .headerView
            strip.blendingMode = .withinWindow
            strip.state = .followsWindowActiveState
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        (view as? PreviewShadowHost)?.layoutShadowPath()
    }

    func showHost(_ url: URL?) {
        loadViewIfNeeded()
        let host = AddressResolver.hostForDisplay(url)
        if hostLabel.stringValue != host {
            Motion.crossFadeContents(of: hostLabel, duration: Motion.crossFades(hostLabel) ? Motion.reduced : Motion.crossFade)
        }
        hostLabel.stringValue = host
        icon.host = url?.host ?? host
    }

    func track(_ webView: WKWebView) {
        urlObservation?.invalidate()
        showHost(webView.url)
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.showHost(webView.url)
            }
        }
    }

    /// A 2 pt accent line under the strip while the preview loads (3.8).
    private func trackProgress(_ session: BrowserSession) {
        withObservationTracking {
            _ = session.progress
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let session = self.recoverySession else { return }
                self.setProgress(session.progress)
                self.trackProgress(session)
            }
        }
    }

    private func setProgress(_ value: Double) {
        progressLine.setProgress(value)
    }

    /// The page web view, with the same confirmation and recovery UI a tab draws around it.
    func embed(_ session: BrowserSession) {
        loadViewIfNeeded()
        releaseWebView()
        guard let webView = session.webView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(webView)
        // The preview owns the page surface until dismissal or transfer to a tab.
        session.isSelectedPagePane = true
        if webView.isHidden != (session.failedLoad != nil) {
            Motion.crossFadeContents(of: webContainer,
                duration: Motion.crossFades(webContainer) ? Motion.reduced : Motion.crossFade)
            webView.isHidden = session.failedLoad != nil
        }
        let recovery = RecoveryHost()
        recovery.translatesAutoresizingMaskIntoConstraints = false
        recovery.capturesHits = recoveryCapturesHits(session)
        let hosting = NSHostingController(rootView: PageRecovery(session: session, showsStartPage: false))
        // The card's constraints set the size. Intrinsic size and safe-area updates
        // feed another constraint pass back into the window and AppKit aborts it.
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        recovery.addSubview(hosting.view)
        webContainer.addSubview(recovery)
        if privateMarker.isHidden == session.isPrivate {
            Motion.crossFadeContents(of: view, duration: Motion.crossFades(view) ? Motion.reduced : Motion.crossFade)
        }
        privateMarker.isHidden = !session.isPrivate
        progressLine.setProgress(0)
        webConstraints = [
            webView.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            webView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            webView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
            recovery.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            recovery.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            recovery.topAnchor.constraint(equalTo: webContainer.topAnchor),
            recovery.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: recovery.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: recovery.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: recovery.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: recovery.bottomAnchor),
        ]
        NSLayoutConstraint.activate(webConstraints)
        embeddedWebView = webView
        recoveryHost = recovery
        recoveryController = hosting
        recoverySession = session
        track(webView)
        trackRecovery(session)
        trackProgress(session)
    }

    /// Drops the web view without closing it. Expand hands the same instance to the tab.
    func releaseWebView() {
        urlObservation?.invalidate()
        urlObservation = nil
        // A floated tab's page may already be mounted by its own card (selected in the
        // sidebar, say). Leave that page where it is.
        let stillHere = embeddedWebView?.superview === webContainer
        if stillHere { recoverySession?.isSelectedPagePane = false }
        recoverySession = nil
        NSLayoutConstraint.deactivate(webConstraints)
        webConstraints = []
        // AppKit autoreleases a removed view. Drain that here, while the session still
        // owns the web view, so a later close deallocates it instead of leaving the
        // named data store in use until some outer pool pops.
        autoreleasepool {
            if stillHere {
                embeddedWebView?.translatesAutoresizingMaskIntoConstraints = true
                embeddedWebView?.removeFromSuperview()
            }
            embeddedWebView = nil
            recoveryHost?.removeFromSuperview()
            recoveryHost = nil
            recoveryController?.removeFromParent()
            recoveryController = nil
        }
    }

    private func recoveryCapturesHits(_ session: BrowserSession) -> Bool {
        session.failedLoad != nil || session.protectionError != nil || session.pageCrashed || (session.loadError != nil && session.showingPage)
    }

    private func trackRecovery(_ session: BrowserSession) {
        withObservationTracking {
            // Observe failure independently of overlay hit-testing's short circuits.
            _ = session.failedLoad
            _ = recoveryCapturesHits(session)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let session = self.recoverySession else { return }
                if let webView = self.embeddedWebView, webView.isHidden != (session.failedLoad != nil) {
                    Motion.crossFadeContents(of: self.webContainer,
                        duration: Motion.crossFades(self.webContainer) ? Motion.reduced : Motion.crossFade)
                    webView.isHidden = session.failedLoad != nil
                }
                self.recoveryHost?.capturesHits = self.recoveryCapturesHits(session)
                self.trackRecovery(session)
            }
        }
    }

    private func button(
        _ title: String,
        symbol: String,
        size: SidebarSymbol.Size,
        action: Selector?,
        identifier: String,
        key: String?
    ) -> ChromeButton {
        // Rain's icon button (`mac-controls` slice 4).
        let button = ChromeButton()
        button.image = SidebarSymbol.image(symbol, size: size, description: title)
        button.target = self
        button.action = action
        button.contentTintColor = .secondaryLabelColor
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
            button.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
        ])
        button.setAccessibilityLabel(title)
        button.setToolTip(title: key.map { "\(title) (\($0))" } ?? title, shortcutAction: nil)
        button.setAccessibilityIdentifier(identifier)
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        return button
    }

    @objc private func splitPreview(_ sender: Any?) { onSplit?() }

    @objc private func expand(_ sender: Any?) {
        onExpand?()
    }

    @objc private func close(_ sender: Any?) {
        onClose?()
    }

    /// The panel shadow host: a maskless layer with the level-3 elevation over the scrim.
    private final class PreviewShadowHost: NSView {
        var onAppearanceChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyElevation()
            onAppearanceChange?()
        }
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("PreviewShadowHost is created in code")
        }

        func applyElevation() {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = ChromeTokens.modalShadowOpacity(dark: dark)
            layer?.shadowRadius = ChromeTokens.modalShadowRadius
            layer?.shadowOffset = ChromeTokens.modalShadowOffset
            layoutShadowPath()
        }

        func layoutShadowPath() {
            guard let layer, bounds.width > 1 else { return }
            layer.shadowPath = CGPath(
                roundedRect: bounds,
                cornerWidth: ChromeTokens.radiusPanel,
                cornerHeight: ChromeTokens.radiusPanel,
                transform: nil
            )
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyElevation()
            onAppearanceChange?()
        }
    }

    /// A 1 pt `separatorColor` line under the header strip.
    private final class PreviewHairline: NSView {
        override var isOpaque: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.setFill()
            dirtyRect.fill()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
    }


}

/// Draws `PageRecovery` over the preview's web view. Empty space lets the page take the click.
/// The SwiftUI view is a child view controller so its confirmation alert can present.
private final class RecoveryHost: NSView {
    var capturesHits = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard capturesHits else { return nil }
        return super.hitTest(point)
    }
}

/// One preview for a window. Escape, a click outside, and Close release its runtime.
/// Expand keeps the runtime and gives the same web view to a new tab.
@MainActor
final class LinkPreviewPresenter {
    var page: PageCardViewController {
        willSet {
            if newValue !== page { dismissImmediately() }
        }
    }
    private weak var window: NSWindow?
    private let controller = LinkPreviewController()
    var inputMonitoringSuspended = false { didSet { clickMonitor.suspended = inputMonitoringSuspended } }
    /// See `LinkClickMonitor.isGated`.
    var inputGated: (() -> Bool)? {
        get { clickMonitor.isGated }
        set { clickMonitor.isGated = newValue }
    }
    private let clickMonitor: LinkClickMonitor
    private var keyMonitor: Any?
    private var outsideMonitor: Any?
    private let scrim = LinkPreviewScrim()
    private var chromeGeneration = MotionGeneration()
    private var dismissalGeneration = MotionGeneration()
    private var closingSession: BrowserSession?
    private var transferLayer: CALayer?
    private var revealDestination: (() -> Void)?
    /// Package A arms destination-card concealment before adoption/layout, then
    /// restores that card on false. Use layer opacity, never WKWebView.isHidden.
    var concealDestination: ((Bool) -> Void)?
    private var presented = false
    private var ownsSession = false
    /// The session is an existing tab floated out of its split (mac-pane-controls D4). It is
    /// never owned: no exit closes it or inserts it as a new tab.
    private var floated = false
    private var shutDown = false

    /// The preview session while the card is up. Nil after expand hands it off and after close.
    private(set) var session: BrowserSession?
    var onSplit: ((BrowserSession) -> Void)?
    var canSplit: (() -> Bool)?
    var onExpand: ((BrowserSession) -> Void)?
    /// Split and Expand for a floated tab: dock it back as a pane, or show it as the tab.
    var onDockFloated: ((BrowserSession) -> Void)?
    var onShowFloated: ((BrowserSession) -> Void)?
    var floatedSession: BrowserSession? { floated ? session : nil }
    /// The card went away (dismissed, expanded, docked).
    var onPresentationEnd: (() -> Void)?
    /// Called with the new preview session before it loads, so link actions are installed.
    var onRoute: ((BrowserSession) -> Void)?

    init(page: PageCardViewController, window: NSWindow) {
        self.page = page
        self.window = window
        self.clickMonitor = LinkClickMonitor(window: window)
        controller.onSplit = { [weak self] in self?.splitPreview() }
        controller.onExpand = { [weak self] in self?.expand() }
        controller.onClose = { [weak self] in self?.dismiss() }
    }

    deinit {
        let key = keyMonitor
        let outside = outsideMonitor
        let clicks = clickMonitor
        let closing = ownsSession ? session : closingSession
        let reveal = revealDestination
        let snapshot = transferLayer
        MainActor.assumeIsolated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            reveal?()
            snapshot?.removeFromSuperlayer()
            CATransaction.commit()
            if let key { NSEvent.removeMonitor(key) }
            if let outside { NSEvent.removeMonitor(outside) }
            clicks.stop()
            closing?.close()
        }
    }

    func install() {
        clickMonitor.start()
    }

    func shutdown() {
        guard !shutDown else { return }
        shutDown = true
        clickMonitor.stop()
        dismissImmediately()
    }

    /// Float Pane: an existing tab's own page floats over the page card, unchanged.
    func float(_ tab: BrowserSession) {
        guard !shutDown, !tab.closed, tab.webView != nil else { return }
        let continuing = controller.viewIfLoaded?.superview != nil
        _ = chromeGeneration.next()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        revealDestination?()
        revealDestination = nil
        transferLayer?.removeFromSuperlayer()
        transferLayer = nil
        CATransaction.commit()
        stopPreviewMonitors()
        controller.releaseWebView()
        if ownsSession { session?.close() }
        closingSession?.close()
        closingSession = nil
        session = tab
        ownsSession = false
        floated = true
        page.presentPreview(controller)
        controller.splitEnabled = !tab.isPrivate && canSplit?() == true
        installScrim()
        animateEntrance(continuing: continuing)
        controller.showHost(tab.committedURL)
        presented = true
        controller.embed(tab)
        // Typing goes on reaching the page the user floated.
        if let webView = tab.webView { window?.makeFirstResponder(webView) }
        startPreviewMonitors()
        endFloatWhenClosed(tab)
    }

    /// A floated tab closed elsewhere (the sidebar, ⌘W on its row) ends the float.
    private func endFloatWhenClosed(_ tab: BrowserSession) {
        withObservationTracking { _ = tab.closed } onChange: { [weak self, weak tab] in
            Task { @MainActor in
                guard let self, let tab, self.floated, self.session === tab else { return }
                if tab.closed { self.dismiss(animated: false) } else { self.endFloatWhenClosed(tab) }
            }
        }
    }

    func open(_ url: URL, from origin: BrowserSession) {
        guard !shutDown, SessionTab.isCommittedWebURL(url) else { return }
        floated = false
        let continuing = controller.viewIfLoaded?.superview != nil
        _ = chromeGeneration.next()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        revealDestination?()
        revealDestination = nil
        transferLayer?.removeFromSuperlayer()
        transferLayer = nil
        CATransaction.commit()
        stopPreviewMonitors()
        controller.releaseWebView()
        if ownsSession { session?.close() }
        closingSession?.close()
        closingSession = nil
        let preview = origin.makePreviewSession()
        onRoute?(preview)
        session = preview
        ownsSession = true
        page.presentPreview(controller)
        controller.splitEnabled = !origin.isPrivate && canSplit?() == true
        installScrim()
        animateEntrance(continuing: continuing)
        controller.showHost(url)
        presented = true
        preview.activate()
        controller.embed(preview)
        preview.enqueueLoad(url)
        startPreviewMonitors()
    }

    /// Escape and ⌘Return while the card is up. Returns whether the event was consumed.
    func handleKey(_ event: NSEvent) -> Bool {
        guard presented, event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let bare = flags.isDisjoint(with: [.command, .option, .shift, .control])
        if event.keyCode == 53 && bare {
            dismiss()
            return true
        }
        let commandOnly = flags.contains(.command) && flags.isDisjoint(with: [.option, .shift, .control])
        if commandOnly && (event.keyCode == 36 || event.keyCode == 76) {
            expand()
            return true
        }
        return false
    }

    func splitPreview() {
        guard presented, ownsSession || floated, canSplit?() == true, let preview = session, !preview.isPrivate else { return }
        transfer(preview, split: true)
    }

    func expand() {
        guard presented, ownsSession || floated, let preview = session else { return }
        transfer(preview, split: false)
    }

    /// Capture before handing ownership over. The live page mounts at its final
    /// destination once; only the image's layer changes geometry.
    private func transfer(_ preview: BrowserSession, split: Bool) {
        guard let webView = preview.webView, let root = window?.contentView,
              Motion.animates(controller.view) || Motion.crossFades(controller.view) else {
            finishTransfer(preview, split: split)
            return
        }
        root.wantsLayer = true
        let token = chromeGeneration.next()
        webView.takeSnapshot(with: nil) { [weak self, weak webView, weak root] image, _ in
            MainActor.assumeIsolated {
                guard let self, self.chromeGeneration.isCurrent(token), self.presented,
                      self.session === preview else { return }
                guard let image, let webView, let root, let host = root.layer else {
                    self.finishTransfer(preview, split: split)
                    return
                }
                // Measure immediately before adoption, after any pending layout.
                root.layoutSubtreeIfNeeded()
                let source = webView.convert(webView.bounds, to: root)
                let conceal = self.concealDestination
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                webView.isHidden = true
                conceal?(true)
                self.finishTransfer(preview, split: split)
                webView.isHidden = true
                root.layoutSubtreeIfNeeded()
                var destinationConcealed = true
                let revealChrome = {
                    guard destinationConcealed else { return }
                    destinationConcealed = false
                    conceal?(false)
                }
                let reveal = { [weak webView] in
                    guard destinationConcealed else { return }
                    if let webView, let container = webView.superview {
                        Motion.crossFadeContents(of: container,
                            duration: Motion.crossFades(container) ? Motion.reduced : Motion.crossFade)
                    }
                    webView?.isHidden = preview.failedLoad != nil
                    revealChrome()
                }
                guard !self.shutDown, let destinationWindow = root.window,
                      webView.window === destinationWindow, webView.superview != nil else {
                    reveal()
                    CATransaction.commit()
                    return
                }
                let destination = webView.convert(webView.bounds, to: root)
                let layer = CALayer()
                layer.frame = source
                layer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                layer.contentsGravity = .resizeAspectFill
                layer.masksToBounds = true
                layer.cornerRadius = ChromeTokens.radiusPanel
                layer.name = "linkPreviewTransferSnapshot"
                host.addSublayer(layer)
                CATransaction.commit()
                self.transferLayer = layer
                self.revealDestination = reveal
                let generation = self.chromeGeneration.next()
                let cleanup = { [weak self, weak layer] in
                    guard let self, self.chromeGeneration.isCurrent(generation), let layer else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.revealDestination?()
                    self.revealDestination = nil
                    layer.removeFromSuperlayer()
                    self.transferLayer = nil
                    CATransaction.commit()
                }
                if Motion.crossFades(root) {
                    // The optional card hook also uses Motion.reduced on reveal.
                    reveal()
                    Motion.fade(layer, to: 0, duration: Motion.reduced, completion: cleanup)
                } else {
                    let targets: [(String, CGFloat)] = [
                        ("position.x", destination.midX), ("position.y", destination.midY),
                        ("bounds.size.width", destination.width), ("bounds.size.height", destination.height),
                    ]
                    let animations = targets.compactMap { keyPath, target -> CASpringAnimation? in
                        let from = Motion.current(layer, keyPath)
                        return abs(from - target) > 0.001 ? Motion.spring(keyPath, from: from, to: target, Motion.zoom) : nil
                    }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    CATransaction.setCompletionBlock(Motion.completion(after: animations.map(\.duration).max() ?? 0,
                        token: generation, isCurrent: { [weak self] in self?.chromeGeneration.isCurrent($0) == true },
                        run: cleanup))
                    for (keyPath, target) in targets { layer.setValue(target, forKeyPath: keyPath) }
                    if !animations.isEmpty {
                        let group = CAAnimationGroup()
                        group.animations = animations
                        group.duration = animations.map(\.duration).max() ?? 0
                        group.preferredFrameRateRange = Motion.frameRate
                        layer.add(group, forKey: "preview.transfer")
                    }
                    CATransaction.commit()
                }
            }
        }
    }

    private func finishTransfer(_ preview: BrowserSession, split: Bool) {
        let wasFloated = floated
        floated = false
        // A floated tab has recorded history all along; only a preview starts now.
        if !wasFloated { preview.beginHistoryRecording() }
        ownsSession = false
        session = nil
        controller.releaseWebView()
        releaseChrome(animated: true)
        if wasFloated {
            if split { onDockFloated?(preview) } else { onShowFloated?(preview) }
        } else if split { onSplit?(preview) } else { onExpand?(preview) }
    }

    func dismiss(animated: Bool = true) {
        guard presented else { return }
        closingSession = ownsSession ? session : nil
        ownsSession = false
        floated = false
        session = nil
        releaseChrome(animated: animated)
    }

    private func dismissImmediately() {
        if ownsSession { closingSession = session }
        ownsSession = false
        floated = false
        session = nil
        releaseChrome(animated: false)
    }

    private func releaseChrome(animated: Bool) {
        _ = chromeGeneration.next()
        let generation = dismissalGeneration.next()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        revealDestination?()
        revealDestination = nil
        transferLayer?.removeFromSuperlayer()
        transferLayer = nil
        CATransaction.commit()
        let wasPresented = presented
        presented = false
        stopPreviewMonitors()
        // Only a card that was up, and never during window teardown.
        if wasPresented, !shutDown { onPresentationEnd?() }
        let finish = { [weak self] in
            guard let self, self.dismissalGeneration.isCurrent(generation) else { return }
            self.controller.releaseWebView()
            self.closingSession?.close()
            self.closingSession = nil
            self.scrim.removeFromSuperview()
            self.page.dismissPreview(self.controller)
        }
        let duration = animated ? (Motion.crossFades(controller.view) ? Motion.reduced :
            (Motion.animates(controller.view) ? Motion.overlayOut : 0)) : 0
        guard duration > 0, let layer = controller.view.layer else {
            controller.view.layer?.removeAllAnimations()
            finish()
            return
        }
        if let scrimLayer = scrim.layer { Motion.fade(scrimLayer, to: 0, duration: duration) }
        if Motion.animates(controller.view) { Motion.move(layer, "transform.scale", to: 0.98, Motion.chrome) }
        Motion.fade(layer, to: 0, duration: duration, completion: finish)
    }

    private func installScrim() {
        let root = page.view
        if scrim.superview === root {
            root.layoutSubtreeIfNeeded()
            return
        }
        scrim.removeFromSuperview()
        scrim.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrim, positioned: .below, relativeTo: controller.view)
        let clip = page.contentClipView
        NSLayoutConstraint.activate([
            scrim.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            scrim.topAnchor.constraint(equalTo: clip.topAnchor),
            scrim.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
        ])
        root.layoutSubtreeIfNeeded()
    }

    private func animateEntrance(continuing: Bool) {
        _ = dismissalGeneration.next()
        _ = chromeGeneration.next()
        guard let layer = controller.view.layer, let scrimLayer = scrim.layer else { return }
        ChromeTokens.centerScalePivot(controller.view)
        let moving = Motion.animates(controller.view)
        let duration = Motion.crossFades(controller.view) ? Motion.reduced : (moving ? Motion.overlayIn : 0)
        if !continuing {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = duration > 0 ? 0 : 1
            scrimLayer.opacity = duration > 0 ? 0 : 1
            layer.setValue(moving ? ChromeTokens.previewStartScale : 1, forKeyPath: "transform.scale")
            CATransaction.commit()
        }
        if moving {
            Motion.move(layer, "transform.scale", to: 1, Motion.zoom)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "transform.scale")
            layer.setValue(CGFloat(1), forKeyPath: "transform.scale")
            CATransaction.commit()
        }
        Motion.fade(layer, to: 1, duration: duration)
        Motion.fade(scrimLayer, to: 1, duration: duration)
    }

    private func startPreviewMonitors() {
        stopPreviewMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, !self.inputMonitoringSuspended, event.window === self.window else { return event }
                return self.handleKey(event) ? nil : event
            }
        }
        outsideMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, !self.inputMonitoringSuspended, self.presented, event.window === self.window else { return event }
                if !self.contains(event.locationInWindow) {
                    let onCard = self.scrim.bounds.contains(self.scrim.convert(event.locationInWindow, from: nil))
                    self.dismiss()
                    if onCard { return nil }
                }
                return event
            }
        }
    }

    private func stopPreviewMonitors() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        keyMonitor = nil
        outsideMonitor = nil
    }

    private func contains(_ windowPoint: NSPoint) -> Bool {
        guard let view = controller.viewIfLoaded, view.window != nil else { return false }
        return view.bounds.contains(view.convert(windowPoint, from: nil))
    }
}

/// Covers the page card only; the surrounding window chrome remains interactive.
@MainActor
private final class LinkPreviewScrim: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = ChromeTokens.radiusCard
        layer?.masksToBounds = true
        setAccessibilityIdentifier("linkPreviewScrim")
    }
    convenience init() { self.init(frame: .zero) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("LinkPreviewScrim is created in code") }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(ChromeTokens.scrimOpacity(dark: SidebarAppearance.isDark)).setFill()
        dirtyRect.fill()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
