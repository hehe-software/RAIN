// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore

/// The window's root and the sidebar's one presentation owner (`mac-sidebar-fold` D1–D3).
///
/// The sidebar stays mounted in `overlay`, above the split, in every mode. The
/// split's first item is only a reservation (the page's "room"): open while the
/// sidebar is docked and shown, collapsed otherwise. A fold never resizes the
/// sidebar and never animates the split. While it travels the room stays collapsed
/// and the card's near edge carries the room instead: every display frame the
/// sidebar, the card's near edge and the window buttons take their place on one
/// spring, on the main thread, so the page's width follows the sidebar and centred
/// content glides with it. The settle handoff swaps the card's
/// edge back for the room where both draw the same frame.
@MainActor
final class SidebarFoldHost: NSViewController {
    /// What the sidebar should look like at rest.
    struct Target: Equatable {
        /// The panel is on screen.
        var visible: Bool
        /// The split reserves the sidebar's width beside the page.
        var reserved: Bool
        /// The panel floats over the page with a shadow (compact reveal).
        var elevated: Bool

        static let docked = Target(visible: true, reserved: true, elevated: false)
        static let hidden = Target(visible: false, reserved: false, elevated: false)
        static let revealed = Target(visible: true, reserved: false, elevated: true)
    }

    enum Side { case leading, trailing }

    let sidebar: SidebarViewController
    let split: BrowserSplitViewController
    let overlay = SidebarFoldOverlayView()
    /// The web area's container inside the page card: it paints the page ground and takes
    /// no presses while a fold moves the page.
    let pageFold = PageFoldPresentationView()
    weak var pageSurface: PageSurfaceView?

    var side: Side = .leading {
        didSet { if side != oldValue { layoutOverlay() } }
    }
    /// The sidebar's width while the split does not reserve it (clamped to the window by the caller).
    var preferredWidthProvider: (() -> CGFloat)?
    var preferredWidth: CGFloat { preferredWidthProvider?() ?? SidebarWidthPolicy.defaultExpanded }

    private(set) var target = Target.docked
    /// The split's actual reservation, which lags `target` while a Show travels.
    private(set) var reserved = true
    private(set) var inFlight = false
    /// True while the host itself lays out a handoff; geometry readers must not re-enter it.
    private(set) var handingOff = false
    private var presentationRunning = false
    private var closed = false
    private var generation = MotionGeneration()
    /// A request that arrived while a presentation or handoff ran; reconciled one turn later
    /// unless a later request superseded it.
    private var deferredRequest: (target: Target, animated: Bool, count: Int)?
    private var requestCount = 0

    /// Commits the split's reservation synchronously, including its layout.
    var reserve: ((Bool) -> Void)?
    /// Lays the window's chrome out at `target`, against the reservation committed now.
    var layoutChrome: ((Target) -> Void)?
    /// The card's frame on the sidebar's side once the room closes (0 while it is open):
    /// a Show's page travels the column's width less this, to where the docked card starts.
    var cardFrameOnSidebarSide: (() -> CGFloat)?
    /// Views outside the sidebar and page whose window position changes with a fold.
    var followers: (() -> [NSView])?
    var onWillHide: (() -> Void)?
    var onWillMove: (() -> Void)?
    /// Reduce Motion: the chrome outside the sidebar is about to change at once; cross-fade it.
    var onWillCrossFade: (() -> Void)?
    var onSettled: ((Target) -> Void)?

    /// A fold is travelling (from its start until the settle handoff).
    var isFolding: Bool { inFlight && !closed }
    /// Presses on the page start nothing while a fold moves it: activating a split pane or
    /// a page geometry reader would settle the fold under the pointer mid-press.
    var pageGatesPointer: Bool { isFolding && (live?.card.duration ?? 0) > 0 }
    /// How far the sidebar is drawn from its resting frame (only while a fold travels).
    /// Anything placed against the column (the window buttons) subtracts it.
    var sidebarTravel: CGFloat {
        guard isViewLoaded else { return 0 }
        return overlay.frame.minX - restingOverlayFrame().minX
    }

    /// Holds the card's near edge this far from the window's sidebar-side edge while a
    /// fold travels (nil: the room and the resting insets decide).
    var setCardNearEdge: ((CGFloat?) -> Void)?

    /// The fold in flight: one spring clock for every moving part.
    private var live: LiveFold?
    private var liveLink: CADisplayLink?
    /// The sidebar's offset from its resting frame while a fold travels.
    private var liveOverlayOffset: CGFloat = 0
    #if DEBUG
    /// Tests step a fold themselves through `stepFold(toElapsed:)`.
    var stepsFoldManually = false
    #endif

    init(sidebar: SidebarViewController, split: BrowserSplitViewController) {
        self.sidebar = sidebar
        self.split = split
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SidebarFoldHost is created in code") }

    override func loadView() {
        let root = SidebarFoldRootView()
        root.host = self
        view = root
        addChild(split)
        split.view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(split.view)
        NSLayoutConstraint.activate([
            split.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.view.topAnchor.constraint(equalTo: root.topAnchor),
            split.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        addChild(sidebar)
        overlay.host = self
        overlay.wantsLayer = true
        overlay.identifier = NSUserInterfaceItemIdentifier("sidebar.fold")
        // Never zero-sized before the first layout: the sidebar's rows have fixed minimums.
        overlay.frame = NSRect(x: 0, y: 0, width: preferredWidth, height: ChromeTokens.Arc.windowMinSize.height)
        // View order, not zPosition: the overlay sits above the split inside the content root.
        root.addSubview(overlay, positioned: .above, relativeTo: split.view)
        // Autoresized, so a divider drag resizes the sidebar in the same call, as a split item did.
        let content = sidebar.view
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]
        content.frame = overlay.bounds
        overlay.addSubview(content)
        overlay.panel = sidebar.columnSurface
        pageFold.host = self
    }

    // MARK: Geometry

    /// The overlay keeps the sidebar column's resting frame in every state. Only
    /// its presentation translates; hidden, it is `isHidden`.
    func layoutOverlay() {
        guard isViewLoaded else { return }
        let frame = restingOverlayFrame().offsetBy(dx: liveOverlayOffset, dy: 0)
        guard Motion.finiteRect(frame), overlay.frame != frame else { return }
        overlay.frame = frame
        overlay.refreshElevation()
    }

    private func restingOverlayFrame() -> NSRect {
        let bounds = view.bounds
        var width = preferredWidth
        if reserved, let room = split.reservationView, !room.isHidden, room.frame.width > 1 {
            width = room.frame.width
        }
        width = max(0, min(width, bounds.width))
        let x = side == .leading ? bounds.minX : bounds.maxX - width
        return NSRect(x: x, y: bounds.minY, width: width, height: bounds.height)
    }

    // MARK: Presentation

    /// Moves to `next`. Without motion (off screen, Reduce Motion, hosted tests)
    /// the geometry changes at once; Reduce Motion keeps a short cross-fade.
    func present(_ next: Target, animated: Bool) {
        guard !closed, isViewLoaded else { return }
        // Unhiding the sidebar can call back (view appearance) while a presentation or
        // handoff runs. Never nest one; reconcile the latest request once this one ends.
        guard !handingOff, !presentationRunning else {
            deferredRequest = (next, animated, requestCount)
            DispatchQueue.main.async { [weak self] in self?.reconcileDeferredRequest() }
            return
        }
        requestCount += 1
        presentationRunning = true
        defer { presentationRunning = false }
        if animated, Motion.animates(view) {
            if next == target {
                if !inFlight { apply(next, fade: false) }
                return
            }
            transition(to: next)
        } else {
            let fades = animated && Motion.crossFades(view) && (next.visible != target.visible || inFlight)
            apply(next, fade: fades)
        }
    }

    /// Only a request nothing has superseded since, and only when it changes the target.
    private func reconcileDeferredRequest() {
        guard let request = deferredRequest, !handingOff, !presentationRunning else { return }
        deferredRequest = nil
        guard !closed, request.count == requestCount, request.target != target else { return }
        present(request.target, animated: request.animated)
    }

    /// Finishes a fold in flight at its end state, synchronously. Anything that reads
    /// or changes page geometry calls this first. Idempotent.
    func settleNow() {
        guard inFlight, !handingOff else { return }
        settle(generation.value)
    }

    func shutdown() {
        guard !closed else { return }
        closed = true
        _ = generation.next()
        inFlight = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        endLive()
        CATransaction.commit()
        setCardNearEdge?(nil)
        reserve = nil
        setCardNearEdge = nil
        preferredWidthProvider = nil
        layoutChrome = nil
        cardFrameOnSidebarSide = nil
        followers = nil
        onWillHide = nil
        onWillMove = nil
        onWillCrossFade = nil
        onSettled = nil
    }

    private func apply(_ next: Target, fade: Bool) {
        // Callbacks run before any state changes: one that settles a fold sees a coherent host.
        if target.visible && !next.visible { onWillHide?() }
        if fade { onWillCrossFade?() }
        let wasHidden = overlay.isHidden
        let token = generation.next()
        inFlight = false
        target = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        endLive()
        handoff {
            setCardNearEdge?(nil)
            commitReservation(next.reserved)
            layoutChrome?(next)
            layoutNow()
        }
        overlay.setElevated(next.elevated)
        if fade, let layer = overlay.layer, !(wasHidden && !next.visible) {
            overlay.isHidden = false
            if wasHidden { layer.opacity = 0 }
            Motion.fade(layer, to: next.visible ? 1 : 0, duration: Motion.reduced) { [weak self] in
                guard let self, self.generation.isCurrent(token) else { return }
                self.overlay.isHidden = !self.target.visible
                self.overlay.layer?.opacity = 1
            }
        } else {
            overlay.layer?.removeAnimation(forKey: "opacity")
            overlay.layer?.opacity = 1
            overlay.isHidden = !next.visible
        }
        CATransaction.commit()
        onSettled?(next)
    }

    private func transition(to next: Target) {
        let previous = target
        // Callbacks run before anything is measured or changed: one that settles the fold
        // in flight (focus moving to a pane, say) leaves start values that are still true.
        onWillMove?()
        if previous.visible && !next.visible { onWillHide?() }
        let width = overlay.frame.width > 1 ? overlay.frame.width : preferredWidth
        let away: CGFloat = side == .leading ? -width : width
        // Start values are where everything is drawn: with a fold in flight, its last laid
        // out frame, and each spring's velocity at that frame, so a reversal (even after a
        // stalled main thread) continues every part from the same moment.
        let running = live
        let drawnAt = running?.drawn ?? 0
        let hostFrom = running != nil ? liveOverlayOffset : (overlay.isHidden ? away : 0)
        let hostVelocity = running?.overlay.velocity(at: drawnAt) ?? 0
        let cardFrom = cardNearEdge()
        let cardVelocity = running?.card.velocity(at: drawnAt) ?? 0
        let token = generation.next()
        target = next
        inFlight = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        endLive()
        overlay.layer?.removeAnimation(forKey: "opacity")
        overlay.layer?.opacity = 1
        // Docked, the card starts where the column ends; otherwise at the window frame.
        let cardTo: CGFloat = next.reserved ? width : (cardFrameOnSidebarSide?() ?? 0)
        handoff {
            // The room is collapsed while the fold travels: a Hide gives it up at once, a
            // Show takes it back at settle. The card's edge is held where it is drawn first,
            // so giving up the room never lays the page out at its hidden width.
            setCardNearEdge?(cardFrom)
            if reserved { commitReservation(false) }
            liveOverlayOffset = hostFrom
            layoutChrome?(next)
            layoutNow()
        }
        overlay.isHidden = false
        overlay.setElevated(next.elevated || (previous.elevated && !next.reserved))
        // A fold that moves the page glides without overshoot: the page's width follows
        // the sidebar, so a bounce would shake every centred line on the page.
        let pageMoves = abs(cardTo - cardFrom) > 0.5 || abs(cardVelocity) > 1
        let spring = pageMoves ? Motion.Spring.foldGlide : Motion.Spring.fold(arriving: next.visible)
        let hostTo: CGFloat = next.visible ? 0 : away
        // The followers ride the column: their frames hold their resting spots for `next`
        // (placed against the column's resting frame), and each is drawn offset by as much as
        // the column is from its own. Measured this way, not from where a follower was, since
        // revealing a hidden window button lets AppKit place it before the fold starts.
        let movers = (followers?() ?? []).filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
        let followerTracks: [(NSView, Track)] = abs(hostFrom - hostTo) > 0.5 || abs(hostVelocity) > 1
            ? movers.map { ($0, Track(from: hostFrom - hostTo, to: 0, velocity: hostVelocity, spring)) } : []
        let fold = LiveFold(token: token,
                            overlay: Track(from: hostFrom, to: hostTo, velocity: hostVelocity, spring),
                            card: Track(from: cardFrom, to: cardTo, velocity: cardVelocity, spring),
                            followers: followerTracks)
        live = fold
        draw(fold, at: 0)
        CATransaction.commit()
        startDriving(fold)
    }

    /// Lays every moving part out at `elapsed` into the fold, in one transaction, on whole
    /// pixels. A frame that moves the sidebar and the card by less than a pixel lays nothing
    /// out, so the spring's slow tail doesn't resize the page for nothing.
    private func draw(_ fold: LiveFold, at elapsed: CFTimeInterval) {
        let scale = view.window?.backingScaleFactor ?? 2
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let sidebar = pixel(fold.overlay.value(at: elapsed))
        let card = pixel(fold.card.value(at: elapsed))
        fold.drawn = elapsed
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if fold.shown?.sidebar != sidebar || fold.shown?.card != card {
            fold.shown = (sidebar, card)
            handoff {
                liveOverlayOffset = sidebar
                setCardNearEdge?(card)
                layoutNow()
            }
        }
        for (view, track) in fold.followers {
            view.layer?.transform = CATransform3DMakeTranslation(pixel(track.value(at: elapsed)), 0, 0)
        }
        CATransaction.commit()
    }

    private func startDriving(_ fold: LiveFold) {
        #if DEBUG
        if stepsFoldManually { return }
        #endif
        let link = view.displayLink(target: self, selector: #selector(displayFrame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        liveLink = link
        scheduleLanding(fold.token, after: fold.duration + 0.1)
    }

    /// A window the display isn't drawing (occluded, off every display) gets no frames:
    /// the fold still lands about when its spring would have. While frames arrive, the
    /// spring's own last frame lands it.
    private func scheduleLanding(_ token: Int, after delay: CFTimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let fold = self.live, fold.token == token else { return }
            let now = CACurrentMediaTime()
            if let start = fold.start, let last = fold.lastFrame, now - last < 0.25 {
                let remaining = fold.duration - (now - start)
                if remaining > 0 { self.scheduleLanding(token, after: remaining + 0.05); return }
            }
            self.settle(token)
        }
    }

    @objc private func displayFrame(_ link: CADisplayLink) {
        guard let fold = live else { return }
        // The spring starts at the first frame the display shows, however long the
        // opening layout took; each frame is placed at the time it will be on screen.
        let start = fold.start ?? link.timestamp
        fold.start = start
        fold.lastFrame = CACurrentMediaTime()
        advance(elapsed: link.targetTimestamp - start)
    }

    private func advance(elapsed: CFTimeInterval) {
        guard let fold = live, !closed, inFlight, generation.isCurrent(fold.token), !handingOff else { return }
        if elapsed >= fold.duration { settle(fold.token); return }
        draw(fold, at: elapsed)
    }

    #if DEBUG
    /// Draws the fold in flight at `elapsed` seconds into it (settling past its end).
    func stepFold(toElapsed elapsed: CFTimeInterval) {
        advance(elapsed: elapsed)
    }

    var foldDuration: CFTimeInterval? { live?.duration }
    #endif

    /// Stops driving the fold and puts every part's own geometry back: the sidebar at its
    /// resting frame, the card on the room's insets, the window buttons untransformed.
    /// The caller's handoff lays them out.
    private func endLive() {
        liveLink?.invalidate()
        liveLink = nil
        if let fold = live {
            for (view, _) in fold.followers { view.layer?.transform = CATransform3DIdentity }
        }
        live = nil
        liveOverlayOffset = 0
    }

    /// The handoff at the end of a fold: room, layout and the parts' own geometry in one
    /// transaction. The room and the card's edge it replaces draw the same frame.
    private func settle(_ token: Int) {
        guard !closed, inFlight, generation.isCurrent(token) else { return }
        inFlight = false
        let next = target
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        endLive()
        handoff {
            setCardNearEdge?(nil)
            if next.reserved && !reserved {
                commitReservation(true)
            }
            layoutChrome?(next)
            layoutNow()
        }
        overlay.setElevated(next.elevated)
        overlay.isHidden = !next.visible
        CATransaction.commit()
        onSettled?(next)
    }

    private func commitReservation(_ open: Bool) {
        // Set first: anything that lays the chrome out during the commit reads the new room.
        reserved = open
        reserve?(open)
    }

    private func handoff(_ body: () -> Void) {
        handingOff = true
        defer { handingOff = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            body()
        }
    }

    private func layoutNow() {
        view.layoutSubtreeIfNeeded()
        layoutOverlay()
        overlay.layoutSubtreeIfNeeded()
    }

    // MARK: Geometry readers

    /// How far the card's near edge is drawn from the window's sidebar-side edge.
    private func cardNearEdge() -> CGFloat {
        guard let card = pageSurface, card.window != nil else { return cardFrameOnSidebarSide?() ?? 0 }
        let frame = card.convert(card.bounds, to: view)
        return side == .leading ? frame.minX - view.bounds.minX : view.bounds.maxX - frame.maxX
    }

    /// One fold's parts, each on the same spring and clock.
    private final class LiveFold {
        let token: Int
        let overlay: Track
        let card: Track
        let followers: [(NSView, Track)]
        /// The first display frame's timestamp: elapsed time counts from it.
        var start: CFTimeInterval?
        var lastFrame: CFTimeInterval?
        /// The elapsed time of the last frame laid out, and the sidebar's and card's
        /// values there.
        var drawn: CFTimeInterval = 0
        var shown: (sidebar: CGFloat, card: CGFloat)?

        init(token: Int, overlay: Track, card: Track, followers: [(NSView, Track)]) {
            self.token = token
            self.overlay = overlay
            self.card = card
            self.followers = followers
        }

        var duration: CFTimeInterval {
            ([overlay.duration, card.duration] + followers.map(\.1.duration)).max() ?? 0
        }
    }

    /// A damped spring's closed form, matching the `CASpringAnimation` it is built from.
    /// It places every part at each frame, supplies velocity for a reversal and the moment
    /// the motion is within half a point of rest, when the handoff runs.
    private struct Track {
        let from: CGFloat
        let to: CGFloat
        let duration: CFTimeInterval
        private let omega: Double
        private let zeta: Double
        private let initialVelocity: Double

        /// `velocity` is in points a second, positive toward `to`'s side of `from`.
        @MainActor
        init(from: CGFloat, to: CGFloat, velocity: CGFloat, _ spring: Motion.Spring) {
            let animation = Motion.spring("fold", from: from, to: to, velocity: velocity, spring)
            self.from = from
            self.to = to
            let mass = max(animation.mass, 0.0001)
            omega = (Double(animation.stiffness) / Double(mass)).squareRoot()
            zeta = Double(animation.damping) / (2 * (Double(animation.stiffness) * Double(mass)).squareRoot())
            initialVelocity = Double(animation.initialVelocity)
            let settling = max(0, animation.settlingDuration)
            var rest = settling
            if abs(to - from) > 0.5, omega.isFinite, omega > 0 {
                let step = 1.0 / 240
                var time = settling
                rest = 0
                while time > 0 {
                    if abs(Self.normalized(time, omega: omega, zeta: zeta, v0: initialVelocity) * Double(from - to)) >= 0.5 {
                        rest = time + step
                        break
                    }
                    time -= step
                }
            }
            // A part that neither moves nor carries velocity doesn't hold the handoff.
            let still = abs(to - from) <= 0.5 && abs(velocity) <= 1
            duration = still ? 0 : min(settling, max(rest, 1.0 / 120))
        }

        func value(at elapsed: CFTimeInterval) -> CGFloat {
            guard elapsed < duration else { return to }
            let u = Self.normalized(max(0, elapsed), omega: omega, zeta: zeta, v0: initialVelocity)
            let value = to + (from - to) * CGFloat(u)
            return value.isFinite ? value : to
        }

        func velocity(at elapsed: CFTimeInterval) -> CGFloat {
            guard elapsed < duration else { return 0 }
            let h = 0.001
            let a = max(0, elapsed - h), b = elapsed + h
            let v = (value(at: b) - value(at: a)) / CGFloat(b - a)
            return v.isFinite ? v : 0
        }

        /// Remaining share of the distance, 1 at the start and 0 at rest.
        private static func normalized(_ t: Double, omega: Double, zeta: Double, v0: Double) -> Double {
            if abs(zeta - 1) < 1e-4 {
                return (1 + (omega - v0) * t) * exp(-omega * t)
            }
            if zeta < 1 {
                let damped = omega * (1 - zeta * zeta).squareRoot()
                return exp(-zeta * omega * t) * (cos(damped * t) + (zeta * omega - v0) / damped * sin(damped * t))
            }
            let root = (zeta * zeta - 1).squareRoot()
            let r1 = -omega * (zeta - root), r2 = -omega * (zeta + root)
            let c2 = (-v0 - r1) / (r2 - r1)
            return (1 - c2) * exp(r1 * t) + c2 * exp(r2 * t)
        }
    }
}

/// The window's content root. The sidebar is read before the page by accessibility.
@MainActor
final class SidebarFoldRootView: NSView {
    weak var host: SidebarFoldHost?

    override func layout() {
        super.layout()
        host?.layoutOverlay()
    }

    override func accessibilityChildren() -> [Any]? {
        guard let children = super.accessibilityChildren(), let overlay = host?.overlay else {
            return super.accessibilityChildren()
        }
        func inSidebar(_ element: Any) -> Bool {
            guard let view = element as? NSView else { return false }
            return view === overlay || view.isDescendant(of: overlay)
        }
        return children.filter(inSidebar) + children.filter { !inSidebar($0) }
    }
}

/// The sidebar column's frame; only the panel inside it takes the pointer, so page
/// clicks and the divider's resize reach beside it still work.
@MainActor
final class SidebarFoldOverlayView: NSView {
    weak var host: SidebarFoldHost?
    weak var panel: NSView?
    private var elevated = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let panel else { return nil }
        let local = convert(point, from: superview)
        guard panel.convert(panel.bounds, to: self).contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}

    func setElevated(_ on: Bool) {
        guard elevated != on else { return }
        elevated = on
        refreshElevation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshElevation()
    }

    override func layout() {
        super.layout()
        refreshElevation()
    }

    /// Elevation follows the window appearance, including offscreen review renders.
    func refreshElevation() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard elevated else {
            layer.shadowOpacity = 0
            layer.shadowPath = nil
            return
        }
        // A peeking column is flush with the window's edges, so of its shadow only the
        // soft inner edge over the page shows (`mac-card-chrome` D9).
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = ChromeTokens.Arc.peekShadowOpacity
        layer.shadowRadius = ChromeTokens.Arc.peekShadowRadius
        layer.shadowOffset = .zero
        layer.shadowPath = CGPath(rect: bounds, transform: nil)
    }
}

/// A Rain-owned, layer-backed container between the page card and the page host.
/// Its model transform stays at identity; a fold animates it explicitly. It paints the
/// page ground itself, so pane corners keep it while the page travels, and rounds like
/// the card, so a page sliding inside the card keeps its corners. While the card holds a
/// split it paints nothing: the gaps between the pane cards show the window frame.
@MainActor
final class PageFoldPresentationView: NSView {
    weak var host: SidebarFoldHost?
    var cornerRadius: CGFloat = 0 {
        didSet { if cornerRadius != oldValue { needsDisplay = true } }
    }
    var holdsPanes = false {
        didSet { if holdsPanes != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = holdsPanes
                ? NSColor.clear.cgColor : ChromeTokens.Arc.pageGround(dark: SidebarAppearance.isDark).cgColor
            layer?.cornerRadius = cornerRadius
            CATransaction.commit()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    static func isPointerActivation(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if host?.pageGatesPointer == true, Self.isPointerActivation(NSApp.currentEvent),
           frame.contains(point) { return self }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
}
