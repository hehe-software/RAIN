// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import SwiftUI
import WebKit

/// The page card (`mac-card-chrome` D1): rounded, clipped, with a hairline and a soft
/// shadow on the window frame; in full screen it fills the screen with neither. While it
/// holds a split, each pane is its own card and this one steps back: the gaps between the
/// panes show the window frame.
final class PageSurfaceView: NSView {
    /// Full screen: no frame, so no rounding, hairline or shadow.
    var fillsScreen = false {
        didSet { if fillsScreen != oldValue { applyChrome() } }
    }
    /// A split: no ground, hairline or shadow of its own; the panes draw theirs.
    var holdsPanes = false {
        didSet { if holdsPanes != oldValue { applyChrome() } }
    }

    override func layout() {
        super.layout()
        applyChrome()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyChrome()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyChrome()
    }

    /// The shadow lives on the parent, so it follows a move that keeps the size too.
    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        applyChrome()
    }

    private func applyChrome() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = SidebarAppearance.isDark
            let radius = fillsScreen ? 0 : ChromeTokens.Arc.cardRadius
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            layer?.cornerRadius = radius
            layer?.cornerCurve = .continuous
            // The border is drawn over the page, so a sliding page never covers it.
            layer?.borderWidth = fillsScreen || holdsPanes ? 0 : 1
            layer?.borderColor = ChromeTokens.Arc.ink.color(dark: dark)
                .withAlphaComponent(ChromeTokens.Arc.cardHairlineAlpha).cgColor
            layer?.backgroundColor = !holdsPanes
                ? ChromeTokens.Arc.pageGround(dark: dark).cgColor : NSColor.clear.cgColor
            guard let parent = superview else { return }
            parent.wantsLayer = true
            parent.clipsToBounds = false
            parent.layer?.shadowColor = NSColor.black.cgColor
            parent.layer?.shadowOpacity = fillsScreen || holdsPanes ? 0 : ChromeTokens.Arc.cardShadowOpacity
            parent.layer?.shadowRadius = ChromeTokens.Arc.cardShadowRadius
            parent.layer?.shadowOffset = ChromeTokens.Arc.cardShadowOffset
            parent.layer?.shadowPath = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
    }
}

/// The page fills the window surface; split panes retain their own rounded clips.
@MainActor
final class PageCardViewController: NSViewController {
    var keyMonitoringSuspended = false {
        didSet { findBar.keyMonitoringSuspended = keyMonitoringSuspended }
    }
    var embeddedInSplitHost = false
    var roundsPane = false {
        didSet { if oldValue != roundsPane, isViewLoaded { applyCardChrome(animateRadius: true) } }
    }
    /// A pane card's hairline; it outlasts `roundsPane` on Unsplit until the window card's returns.
    var drawsHairline = false {
        didSet { if oldValue != drawsHairline, isViewLoaded { applyCardChrome() } }
    }
    private let gutter = ChromeSurfaceView(role: .gutter)
    private let shadowHost = NSView()
    private let clip = NSView()
    var contentClipView: NSView { clip }
    private let progressLine = ProgressLineView()
    private let findBar = FindInPageBar()
    /// AppKit stand-in for the start page's identifier. SwiftUI's modifier does not
    /// land on a view this card's walker can see, and the hosting view must not keep
    /// the identifier once a page, crash, or unloaded space replaces the start page.
    private let startPageMarker = NSView()
    private var host: NSHostingView<HostedPage>?
    /// The session instance on screen. A cross-profile move keeps the tab id and
    /// replaces the session, so identity — not the id — decides a remount.
    private weak var hostedSession: BrowserSession?
    private var hostGeneration = MotionGeneration()
    var hostedPageGeneration: Int { hostGeneration.value }
    var ownsHostedPage: Bool { hostedSession?.pageCardHost === self }
    private var frameObserver: NSObjectProtocol?
    var onCardFrameChange: (() -> Void)?
    /// The preview card, hosted beside the page. Escape closes this before find.
    private weak var previewController: NSViewController?

    override func loadView() {
        let root = PageCardRoot()
        root.wantsLayer = true
        root.clipsToBounds = false
        root.onAppearanceChange = { [weak self] in
            MainActor.assumeIsolated { self?.applyCardChrome() }
        }
        view = root

        gutter.translatesAutoresizingMaskIntoConstraints = false
        shadowHost.wantsLayer = true
        shadowHost.clipsToBounds = false
        shadowHost.translatesAutoresizingMaskIntoConstraints = false
        clip.wantsLayer = true
        clip.clipsToBounds = true
        clip.postsFrameChangedNotifications = true
        clip.translatesAutoresizingMaskIntoConstraints = false
        progressLine.translatesAutoresizingMaskIntoConstraints = false
        progressLine.isHidden = true
        // The window surface supplies the backdrop; embedded pages are flush.
        gutter.isHidden = embeddedInSplitHost
        root.addSubview(gutter)
        root.addSubview(shadowHost)
        shadowHost.addSubview(clip)
        frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clip,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onCardFrameChange?() }
        }
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.previewConsumesEscape = { [weak self] in
            self?.previewController != nil
        }
        clip.addSubview(findBar)
        startPageMarker.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(startPageMarker)
        clip.addSubview(progressLine)
        NSLayoutConstraint.activate([
            gutter.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            gutter.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            gutter.topAnchor.constraint(equalTo: root.topAnchor),
            gutter.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            shadowHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            shadowHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            shadowHost.topAnchor.constraint(equalTo: root.topAnchor),
            shadowHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            clip.leadingAnchor.constraint(equalTo: shadowHost.leadingAnchor),
            clip.trailingAnchor.constraint(equalTo: shadowHost.trailingAnchor),
            clip.topAnchor.constraint(equalTo: shadowHost.topAnchor),
            clip.bottomAnchor.constraint(equalTo: shadowHost.bottomAnchor),
            findBar.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            findBar.topAnchor.constraint(equalTo: clip.topAnchor),
            startPageMarker.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            startPageMarker.topAnchor.constraint(equalTo: clip.topAnchor),
            startPageMarker.widthAnchor.constraint(equalToConstant: 0),
            startPageMarker.heightAnchor.constraint(equalToConstant: 0),
            progressLine.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            progressLine.topAnchor.constraint(equalTo: clip.topAnchor),
            progressLine.heightAnchor.constraint(equalToConstant: ChromeTokens.progressHeight),
            progressLine.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
        ])
        applyCardChrome()
    }

    func setSurfaceTint(_ color: NSColor, tracking: Bool = false) {
        gutter.setColor(color, tracking: tracking)
    }

    func setProgress(_ value: Double) {
        loadViewIfNeeded()
        progressLine.setProgress(value)
    }

    private func applyCardChrome(animateRadius: Bool = false) {
        let radius: CGFloat = roundsPane ? ChromeTokens.Arc.cardRadius : 0
        let previous = clip.layer.map { Motion.current($0, "cornerRadius") } ?? radius
        if animateRadius && Motion.crossFades(clip) { Motion.crossFadeContents(of: clip, duration: Motion.reduced) }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            shadowHost.wantsLayer = true
            // The window's page card draws the hairline and shadow. In a split each pane is a
            // card on the window frame with its own hairline (drawn over the page, like the
            // window card's), so two blank panes never read as one.
            shadowHost.layer?.shadowOpacity = 0
            shadowHost.layer?.masksToBounds = false
            clip.wantsLayer = true
            clip.layer?.cornerRadius = radius
            clip.layer?.maskedCorners = embeddedInSplitHost && !roundsPane
                ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
                : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            clip.layer?.cornerCurve = .continuous
            clip.layer?.masksToBounds = true
            clip.layer?.borderWidth = drawsHairline ? 1 : 0
            clip.layer?.borderColor = ChromeTokens.Arc.ink.color(dark: dark)
                .withAlphaComponent(ChromeTokens.Arc.cardHairlineAlpha).cgColor
            clip.layer?.backgroundColor = ChromeTokens.Arc.pageGround(dark: dark).cgColor
            progressLine.needsDisplay = true
        }
        if animateRadius, Motion.animates(clip), let layer = clip.layer, previous != radius {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.cornerRadius = previous
            CATransaction.commit()
            Motion.move(layer, "cornerRadius", to: radius)
        }
    }

    deinit {
        if let frameObserver {
            NotificationCenter.default.removeObserver(frameObserver)
        }
    }

    /// The card's frame in window coordinates. The command bar centers on it.
    func cardFrameInWindow() -> NSRect {
        loadViewIfNeeded()
        view.layoutSubtreeIfNeeded()
        return clip.convert(clip.bounds, to: nil)
    }

    /// Hosts `session`. A new instance remounts even when it reuses the tab id, so the
    /// previous web view leaves with the old host.
    func display(_ session: BrowserSession, startPage: StartPageModel) {
        loadViewIfNeeded()
        findBar.bind(session)
        updateStartPageMarker(for: session)
        guard hostedSession !== session || session.pageCardHost !== self else { return }
        Motion.crossFadeContents(of: clip, duration: Motion.crossFades(clip) ? Motion.reduced : Motion.crossFade)
        // Relinquish synchronously before SwiftUI in this card can adopt the page.
        session.pageCardHost?.unmountHostedPage()
        if hostedSession?.pageCardHost === self { hostedSession?.pageCardHost = nil }
        session.pageCardHost = self
        _ = hostGeneration.next()
        if let previous = host {
            // Drop SwiftUI's retain. The session runtime still owns the web view.
            previous.rootView = HostedPage(session: nil, startPage: nil)
            previous.removeFromSuperview()
        }
        let hosting = NSHostingView(rootView: HostedPage(session: session, startPage: startPage))
        // The card reaches up under the transparent titlebar (`mac-card-chrome` D1): the page
        // starts at the card's top, not below the titlebar's safe area.
        hosting.safeAreaRegions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            hosting.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
        ])
        clip.addSubview(progressLine)
        host = hosting
        hostedSession = session
    }

    /// The preview is a sibling of the clipping card, about 80% of the card, so its shadow is visible.
    /// Find stays bound to the page under the card.
    func presentPreview(_ controller: NSViewController) {
        loadViewIfNeeded()
        if controller.parent !== self {
            addChild(controller)
        }
        let preview = controller.view
        preview.translatesAutoresizingMaskIntoConstraints = false
        if preview.superview !== view {
            view.addSubview(preview)
        }
        let existing = view.constraints.filter { constraint in
            constraint.firstItem as AnyObject? === preview || constraint.secondItem as AnyObject? === preview
        }
        NSLayoutConstraint.deactivate(existing)
        NSLayoutConstraint.activate([
            preview.centerXAnchor.constraint(equalTo: clip.centerXAnchor),
            preview.centerYAnchor.constraint(equalTo: clip.centerYAnchor),
            preview.widthAnchor.constraint(equalTo: clip.widthAnchor, multiplier: 0.8),
            preview.heightAnchor.constraint(equalTo: clip.heightAnchor, multiplier: 0.8),
        ])
        previewController = controller
    }

    func dismissPreview(_ controller: NSViewController) {
        controller.view.removeFromSuperview()
        if controller.parent === self {
            controller.removeFromParent()
        }
        if previewController === controller {
            previewController = nil
        }
    }

    /// A picture of the native start page on this card for the tab overview, `width` points
    /// wide. Only the start page qualifies: the hidden web view under it is blank, and error
    /// or protection pages must not be kept as a tab's picture.
    func startPageSnapshot(width: CGFloat) -> NSImage? {
        guard let host, let session = hostedSession, session.pageCardHost === self, host.window != nil,
              StartPagePicture.showsStartPage(session) else { return nil }
        return StartPagePicture.draw(host, width: width, scale: host.window?.backingScaleFactor ?? 2)
    }

    /// Reparenting or hiding a pane releases only its presentation. The runtime and
    /// its public WebKit delegates stay intact, so another card can mount it unchanged.
    func unmountHostedPage() {
        _ = hostGeneration.next()
        loadViewIfNeeded()
        findBar.unbind()
        let ownsPage = hostedSession?.pageCardHost === self
        if ownsPage { hostedSession?.pageCardHost = nil }
        host?.rootView = HostedPage(session: nil, startPage: nil)
        host?.removeFromSuperview()
        host = nil
        hostedSession = nil
        updateStartPageMarker(for: nil)
    }

    /// Presentation ownership is not permission to dispose of a transferred tab.
    /// The window must confirm current model ownership immediately before closing.
    func releaseHostedPage(ifOwnedByWindow ownsSession: (BrowserSession) -> Bool) {
        if let session = hostedSession, ownsHostedPage, ownsSession(session) {
            session.close()
        }
        unmountHostedPage()
    }

    func syncFindBar() {
        loadViewIfNeeded()
        findBar.pull()
        updateStartPageMarker(for: hostedSession)
    }

    /// Empty tab: `startPage` or `privateStartPage`, or in the Address Field style
    /// `addressFieldPage` or `privateAddressFieldPage`. A loaded page and an unloaded
    /// space leave the marker blank so those states are not reported as the start page.
    private func updateStartPageMarker(for session: BrowserSession?) {
        let name: String?
        if let session, session.protectionError == nil, !session.pageCrashed,
           !session.showingPage, !session.presentsUnloadedSpace {
            let field = BrowserAppearanceSettings.shared.newTabStyle == .addressField
            name = (session.isPrivate ? "private" : "") + (field ? (session.isPrivate ? "AddressFieldPage" : "addressFieldPage")
                                                                 : (session.isPrivate ? "StartPage" : "startPage"))
        } else {
            name = nil
        }
        if startPageMarker.accessibilityIdentifier() != name {
            startPageMarker.setAccessibilityIdentifier(name)
        }
    }

    func presentFind() {
        loadViewIfNeeded()
        findBar.present()
    }

    func dismissFind() {
        loadViewIfNeeded()
        findBar.dismiss()
    }

    func findNext() { findBar.findNext() }
    func findPrevious() { findBar.findPrevious() }
    func useSelectionForFind() { findBar.useSelectionForFind() }
}

/// The page card root is the window's launch first responder: plain chrome that draws
/// no ring and passes keys on, so the site row is never auto-focused at launch.
private final class PageCardRoot: NSView {
    var onAppearanceChange: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    /// A placeholder target only: holding launch focus is not a Tab stop.
    override var canBecomeKeyView: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onAppearanceChange?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

final class ProgressLineView: NSView {
    let fill = CALayer()
    private var progress: CGFloat = 0
    private var progressGeneration = MotionGeneration()
    /// One full-width view; only its fill layer changes, never page constraints.
    func setProgress(_ value: Double) {
        let next = CGFloat(min(max(value, 0), 1))
        guard next != progress else { return }
        let was = progress
        progress = next
        let token = progressGeneration.next()
        let line = fill
        guard next > 0, next < 1 || (was > 0 && was < 1) else {
            Motion.fade(line, to: 0,
                duration: Motion.crossFades(self) ? Motion.reduced : (Motion.animates(self) ? Motion.overlayOut : 0)) { [weak self] in
                guard let self, self.progressGeneration.isCurrent(token) else { return }
                self.resetCompletedProgress()
            }
            return
        }
        // A new navigation may interrupt the completion fade. Never retract a
        // visible line: restart at zero unless this update can advance its pixels.
        let visibleScale = (line.presentation()?.value(forKeyPath: "transform.scale.x") as? CGFloat)
            ?? (line.value(forKeyPath: "transform.scale.x") as? CGFloat) ?? 0
        if next < 1, (isHidden || next < was) {
            let keepVisible = !isHidden && next >= visibleScale
            let start = keepVisible ? visibleScale : 0
            line.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.setValue(start, forKeyPath: "transform.scale.x")
            if !keepVisible { line.opacity = 0 }
            CATransaction.commit()
        } else if next < was { return }
        isHidden = false
        let animated = Motion.animates(self)
        if next < 1 {
            Motion.fade(line, to: 1, duration: Motion.crossFades(self) ? Motion.reduced : (animated ? Motion.crossFade : 0))
        }
        let finish: () -> Void = { [weak self] in
            guard let self, self.progressGeneration.isCurrent(token), next == 1 else { return }
            self.fadeProgressLine(token: token)
        }
        if animated {
            Motion.move(line, "transform.scale.x", to: next, completion: finish)
        } else {
            if Motion.crossFades(self) { Motion.crossFadeContents(of: self, duration: Motion.reduced) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.setValue(next, forKeyPath: "transform.scale.x")
            CATransaction.commit()
            finish()
        }
    }

    private func fadeProgressLine(token: Int) {
        guard Motion.animates(self) || Motion.crossFades(self) else {
            Motion.fade(fill, to: 0, duration: 0)
            resetCompletedProgress()
            return
        }
        Motion.fade(fill, to: 0,
                    duration: Motion.crossFades(self) ? Motion.reduced : (Motion.animates(self) ? Motion.overlayOut : 0)) { [weak self] in
            guard let self, self.progressGeneration.isCurrent(token) else { return }
            self.resetCompletedProgress()
        }
    }

    private func resetCompletedProgress() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.removeAllAnimations()
        fill.opacity = 0
        fill.setValue(0, forKeyPath: "transform.scale.x")
        isHidden = true
        CATransaction.commit()
    }


    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("page.progress")
        wantsLayer = true
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        fill.opacity = 0
        fill.setValue(0, forKeyPath: "transform.scale.x")
        layer?.addSublayer(fill)
    }

    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.bounds = CGRect(origin: .zero, size: bounds.size)
        fill.position = CGPoint(x: 0, y: bounds.midY)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance { fill.backgroundColor = NSColor.controlAccentColor.cgColor }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        viewDidChangeEffectiveAppearance()
    }
}

/// Page card content. `session` nil is the empty tree used when the card is released,
/// so the previous web view is not retained by the hosting view.
private struct HostedPage: View {
    let session: BrowserSession?
    var startPage: StartPageModel?

    var body: some View {
        if let session, let startPage {
            TabPageView(session: session, startPage: startPage)
        }
    }
}
