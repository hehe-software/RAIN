// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import QuartzCore

/// Owns cards, never split geometry. Every layout and drag reads the catalog again.
@MainActor
final class SplitHostViewController: NSViewController {
    var activationSuspended = false {
        didSet { cards.values.forEach { $0.keyMonitoringSuspended = activationSuspended } }
    }
    var onOverviewPinch: ((NSEvent) -> Void)?
    var split: (() -> Session2Split?)?
    var ownsSession: ((BrowserSession) -> Bool)?
    var onRemoveCard: ((PageCardViewController) -> Void)?
    var onActivate: ((UUID) -> Void)?
    var onResize: ((SplitDivider, Double) -> Void)?
    /// Whether a split is shown: the window card steps back so each pane is its own card.
    /// Leaving a split reports once the panes have settled and the leaving ones faded, so
    /// the card's ground never pops in under a pane that is still moving.
    var onSplitShown: ((Bool) -> Void)?
    private var requestedSplit = false
    private var splitReport = MotionGeneration()
    /// Whether a dragged tab could join the page at all, room aside (`mac-sidebar-drag-split` D4).
    var canDropTab: ((UUID) -> Bool)?
    /// The split a drop of the tab on the zone would store, or nil (D3). Pure; no preflight.
    var dropCandidate: ((UUID, SplitDropZone) -> Session2Split?)?
    /// A tab drag reached the page: the window settles a fold so zones read settled frames.
    var onDragEntered: (() -> Void)?
    /// The drop: false when the window refused it.
    var onDrop: ((UUID, SplitDropZone) -> Bool)?
    private var cards: [UUID: PageCardViewController] = [:]
    private var sessions: [UUID: BrowserSession] = [:]
    private var visibleIDs: [UUID] = []
    private var handles: [SplitDragHandle] = []
    private var activeID: UUID?
    private var eventMonitor: Any?
    private var focusObserver: NSObjectProtocol?
    private var layoutGeneration = MotionGeneration()
    private var previewGeneration = MotionGeneration()
    private var noteGeneration = MotionGeneration()
    private var retiring: [UUID: PageCardViewController] = [:]
    private var retirementGeneration = MotionGeneration()
    private var retirementTokens: [UUID: Int] = [:]
    private var retirementFinishers: [UUID: () -> Void] = [:]
    private var targetFrames: [UUID: CGRect] = [:]
    private var layoutInFlight = false
    private var layoutSize = NSSize.zero
    private var newIDs = Set<UUID>()
    private var animatePaneChanges = false
    private var displayedLayout: Session2Split?
    private var displayedPageStates: [Bool] = []
    private var displayedStartPage: ObjectIdentifier?
    private var displayedSessions: [ObjectIdentifier] = []
    private var trackingGeneration = 0
    private enum DividerRegion { case free, even, limit }
    private var dividerFeedback = FeedbackRegion<DividerRegion>()
    private var dropFeedback = FeedbackRegion<SplitDropZone>()
    /// A tab drag over the page (`mac-sidebar-drag-split` D5): set on entry, cleared on exit and end.
    private struct PageDrag {
        let tab: UUID
        /// The window would take this tab, room aside; read once per entry.
        let eligible: Bool
        /// The split and pane frames when the drag entered, after the fold settled.
        let split: Session2Split?
        let frames: [UUID: CGRect]
        /// The zone under the pointer, kept for hysteresis even when it is refused.
        var zone: SplitDropZone?
        /// What that zone would store; nil when refused. Its frames place the preview.
        var candidate: Session2Split?
        /// The pane under the pointer (or nearest), where a note sits.
        var pane: UUID?
        var resolved = false
    }
    private var pageDrag: PageDrag?
    /// Zoom Pane (mac-pane-controls D1): this pane fills the canvas, the others are hidden.
    /// Presentation only; never saved.
    private(set) var zoomedID: UUID?
    /// Hover controls over a pane's top-trailing corner (mac-pane-controls D3).
    let paneControls = PaneControlsView()
    var onPaneControl: ((PaneControl, UUID) -> Void)?
    /// True when the window covers that pane's top (a raised address field, an overlay).
    var paneControlsBlocked: ((UUID) -> Bool)?
    /// Whether a control can act on that pane now (New Pane needs room in the split).
    var paneControlEnabled: ((PaneControl, UUID) -> Bool)?
    private var controlsGeneration = MotionGeneration()
    private var hoverBands: [UUID: CGRect] = [:]
    /// The pane whose top band has held the pointer through the dwell; only the timer sets it.
    private var hoveredID: UUID?
    /// The band the pointer is in now, waiting out the dwell or grace.
    private var pendingHoverID: UUID?
    private var resignKeyObserver: NSObjectProtocol?
    /// The zoom the cards were last laid out for, to animate the change between them.
    private var appliedZoom: UUID?
    static let controlsDwell: TimeInterval = 0.2
    static let controlsGrace: TimeInterval = 0.15
    /// A divider dragged this close to its even position rests on it.
    static let snapDistance: CGFloat = 6
    private let content = SplitCanvas()
    private let dropPreview = SplitDropPreview(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
    private let dropNote = SplitDropNote()
    var activeCard: PageCardViewController {
        if let activeID, let card = cards[activeID] { return card }
        return placeholder
    }
    private let placeholder = PageCardViewController()

    private var destinationConcealmentArmed = false
    private var concealedDestination: CALayer?

    /// The retained layer identity is independent of later active-pane changes.
    func concealAdoptedDestination(_ concealed: Bool) {
        if concealed {
            guard !destinationConcealmentArmed else { return }
            destinationConcealmentArmed = true
        } else {
            guard destinationConcealmentArmed || concealedDestination != nil else { return }
            destinationConcealmentArmed = false
            guard let layer = concealedDestination else { return }
            concealedDestination = nil
            Motion.fade(layer, to: 1, duration: Motion.crossFades(view) ? Motion.reduced : (Motion.animates(view) ? Motion.crossFade : 0))
        }
    }

    override func loadView() {
        let root = SplitHostRoot()
        root.onMagnify = { [weak self] event in self?.onOverviewPinch?(event) }
        // The root, not the canvas, takes the drop: the address overlay and the pane-corner
        // anchor are the canvas's siblings here and would otherwise be dead zones (D5).
        root.registerForDraggedTypes([TabDrag.pasteboardType])
        root.onDrag = { [weak self] phase, info in self?.handleTabDrag(phase, info) ?? [] }
        root.wantsLayer = true
        root.clipsToBounds = false
        view = root
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 0),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: 0),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 0),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: 0),
        ])
        content.wantsLayer = true
        content.onLayout = { [weak self] in
            guard let self else { return }
            // The animator owns pane frames until completion; a real canvas resize retargets them.
            guard !self.layoutInFlight || self.content.bounds.size != self.layoutSize else { return }
            self.layoutCards()
        }
        content.onPointer = { [weak self] point in self?.pointerMoved(to: point) }
        paneControls.isHidden = true
        paneControls.onControl = { [weak self] control in
            guard let self, let id = self.paneControls.paneID else { return }
            self.hideControls(animated: false)
            self.onPaneControl?(control, id)
        }
        dropPreview.isHidden = true
        dropNote.isHidden = true
    }

    func ownsPresentation(of requested: [BrowserSession]) -> Bool {
        requested.allSatisfy { session in
            cards[session.id].map { session.pageCardHost === $0 } == true
        }
    }

    func display(_ selected: BrowserSession, panes: [BrowserSession], startPage: StartPageModel) {
        loadViewIfNeeded()
        let requested = panes.isEmpty ? [selected] : panes
        let identities = requested.map(ObjectIdentifier.init)
        let requestedLayout = split?()
        // Workspace sync follows rebind on tab operations. Do not rebuild every card,
        // observation registration and divider a second time in that same action.
        let pageStates = requested.flatMap { [$0.showingPage, $0.presentsUnloadedSpace] }
        let ownsCards = ownsPresentation(of: requested)
        guard activeID != selected.id || displayedSessions != identities || displayedLayout != requestedLayout
            || displayedPageStates != pageStates || displayedStartPage != ObjectIdentifier(startPage) || !ownsCards else { return }
        displayedPageStates = pageStates
        displayedStartPage = ObjectIdentifier(startPage)
        // A held drag's cached split and frames are stale now; its next update starts afresh.
        invalidateTabDrag()
        // Zoom ends with another active pane, a member or layout change, or another space.
        if zoomedID != nil, zoomedID != selected.id || requestedLayout?.tabIDs != displayedLayout?.tabIDs
            || requestedLayout?.layout != displayedLayout?.layout || displayedSessions != identities {
            zoomedID = nil
        }
        animatePaneChanges = displayedLayout != nil || requestedLayout != nil
        displayedSessions = identities
        displayedLayout = requestedLayout
        trackingGeneration += 1
        newIDs = []
        let destinationID = destinationConcealmentArmed && concealedDestination == nil
            ? requested.first(where: { sessions[$0.id] !== $0 })?.id : nil
        let previousID = activeID
        let responder = view.window?.firstResponder as? NSView
        let focusedOldPane = previousID.flatMap { cards[$0]?.view }.map { old in
            responder.map { $0 === old || $0.isDescendant(of: old) } ?? false
        } ?? false
        for session in sessions.values { session.isSelectedPagePane = false }
        selected.isSelectedPagePane = true
        activeID = selected.id
        let visible = panes.isEmpty ? [selected] : panes
        visibleIDs = visible.map(\.id)
        for session in visible {
            if sessions[session.id] !== session {
                if let old = cards.removeValue(forKey: session.id) { onRemoveCard?(old); old.unmountHostedPage(); old.view.removeFromSuperview(); old.removeFromParent() }
                sessions[session.id] = session
            }
            let card: PageCardViewController
            if let existing = cards[session.id] { card = existing }
            else if let returning = retiring.removeValue(forKey: session.id) {
                card = returning
                retirementTokens[session.id] = nil
                retirementFinishers[session.id] = nil
                cards[session.id] = card
                if let layer = card.view.layer { Motion.fade(layer, to: 1, duration: Motion.crossFades(content) ? Motion.reduced : Motion.overlayIn) }
            } else {
                card = PageCardViewController()
                newIDs.insert(session.id)
                card.embeddedInSplitHost = true
                cards[session.id] = card
                addChild(card)
            }
            if session.id == destinationID {
                card.loadViewIfNeeded()
                let layer = card.contentClipView.layer
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer?.removeAnimation(forKey: "opacity")
                layer?.opacity = 0
                CATransaction.commit()
                concealedDestination = layer
            }
            card.keyMonitoringSuspended = activationSuspended
            card.roundsPane = split?() != nil
            if card.roundsPane { card.drawsHairline = true }
            card.display(session, startPage: startPage)
            if card.view.superview !== content { content.addSubview(card.view) }
            card.view.isHidden = false
            track(session)
        }
        // Hidden spaces can be opened in another window. Release their presentation
        // without closing sessions or leaving a second SwiftUI owner of the web view.
        for id in Array(cards.keys) where !visibleIDs.contains(id) {
            if let old = cards.removeValue(forKey: id) {
                retire(old, id: id)
            }
            sessions.removeValue(forKey: id)
        }
        var unusedHandles = handles
        handles = (split?()?.dividers ?? []).enumerated().map { index, divider in
            let handle: SplitDragHandle
            if let match = unusedHandles.firstIndex(where: { $0.divider == divider }) {
                handle = unusedHandles.remove(at: match)
            } else {
                handle = SplitDragHandle()
            }
            handle.setAccessibilityElement(true)
            handle.setAccessibilityRole(.splitter)
            handle.setAccessibilityLabel("Divider \(index + 1)")
            handle.setAccessibilityIdentifier("split.divider.\(index + 1)")
            handle.divider = divider
            handle.onStep = { [weak self] divider, delta in self?.step(divider, by: delta) }
            handle.onDrag = { [weak self] point in self?.drag(divider, at: point) }
            handle.onDragEnd = { [weak self] in self?.endDividerDrag() }
            content.addSubview(handle)
            return handle
        }
        // Handles are transparent hit regions. No ring marks the active pane; the address field and focus show it.
        for handle in unusedHandles { handle.removeFromSuperview() }
        reportSplit(split?() != nil)
        content.addSubview(dropPreview)
        content.addSubview(dropNote)
        content.addSubview(paneControls)
        layoutCards(animated: animatePaneChanges)
        installMonitors()
        for (index, pane) in visible.enumerated() {
            guard let card = cards[pane.id] else { continue }
            card.view.setAccessibilityElement(true)
            card.view.setAccessibilityRole(.group)
            card.view.setAccessibilityLabel(panes.isEmpty ? "Page" : "Pane \(index + 1) of \(visible.count)")
            card.view.setAccessibilityValue(pane.id == activeID ? "Active" : "Inactive")
        }
        if previousID != activeID {
            // Keyboard tab selection must move the responder too; the next key's
            // focus monitor otherwise selects the pane we just left.
            if focusedOldPane { selected.focusPage() }
            if selected.failedLoad != nil { selected.focusFailedLoadRetry() }
            if !panes.isEmpty, let card = cards[selected.id], let window = view.window {
                NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                    .announcement: "\(card.view.accessibilityLabel() ?? "Pane"), active",
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ])
            }
        }
    }

    private func track(_ session: BrowserSession) {
        let generation = trackingGeneration
        cards[session.id]?.setProgress(session.progress)
        cards[session.id]?.syncFindBar()
        refreshControls()
        withObservationTracking {
            _ = session.progress
            _ = session.showingPage
            _ = session.pageCrashed
            _ = session.protectionError
            // Find opening or closing in a pane hides or brings back its controls.
            _ = session.pageFind.isPresented
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.trackingGeneration == generation, self.visibleIDs.contains(session.id), !session.closed else { return }
                self.track(session)
            }
        }
    }

    /// Keep WebKit's remote layers attached until the live outgoing pane fades.
    /// Each retirement has its own generation, including retire/return/retire.
    private func retire(_ card: PageCardViewController, id: UUID) {
        // A moved pane relinquishes presentation now, even if no destination
        // window has mounted it yet. The fade must never retain session authority.
        if let session = sessions[id], ownsSession?(session) != true { card.unmountHostedPage() }
        retiring[id] = card
        let token = retirementGeneration.next()
        retirementTokens[id] = token
        let hostToken = card.hostedPageGeneration
        let finish: () -> Void = { [weak self, weak card] in
            guard let self, let card, self.retiring[id] === card,
                  self.retirementTokens[id] == token else { return }
            self.retiring[id] = nil
            self.retirementTokens[id] = nil
            self.retirementFinishers[id] = nil
            self.onRemoveCard?(card)
            if card.hostedPageGeneration == hostToken, card.ownsHostedPage {
                card.unmountHostedPage()
            }
            card.view.removeFromSuperview()
            card.removeFromParent()
        }
        retirementFinishers[id] = finish
        guard animatePaneChanges, let layer = card.view.layer,
              Motion.animates(content) || Motion.crossFades(content) else { finish(); return }
        Motion.fade(layer, to: 0, duration: Motion.crossFades(content) ? Motion.reduced : Motion.overlayOut, completion: finish)
    }

    private func reportSplit(_ shown: Bool) {
        guard shown != requestedSplit else { return }
        requestedSplit = shown
        let token = splitReport.next()
        let settle: TimeInterval = !shown && animatePaneChanges
            ? (Motion.animates(content) ? max(Motion.chrome.appKitDuration, Motion.overlayOut)
                : Motion.crossFades(content) ? Motion.reduced : 0) : 0
        let report = { [weak self] in
            guard let self, self.splitReport.isCurrent(token) else { return }
            if !shown { self.cards.values.forEach { $0.drawsHairline = false } }
            self.onSplitShown?(shown)
        }
        if settle > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: report) } else { report() }
    }

    private func layoutCards(animated: Bool = false) {
        let model = split?()
        if let zoomed = zoomedID, model?.tabIDs.contains(zoomed) != true { zoomedID = nil }
        var frames = model?.frames(in: content.bounds, gap: ChromeTokens.splitGap) ?? activeID.map { [$0: content.bounds] } ?? [:]
        if let zoomed = zoomedID { frames[zoomed] = content.bounds }
        let zoomTransition = appliedZoom != zoomedID
        let raisedID = zoomedID ?? appliedZoom
        appliedZoom = zoomedID
        let changed = frames != targetFrames
        let play = animated && changed && Motion.animates(content)
        let fade = animated && changed && Motion.crossFades(content)
        // Zoom grows or shrinks one card above the others; the covered ones hide once the
        // zoomed card has grown over them, and come back before it shrinks.
        if zoomTransition, play, let raisedID, let layer = cards[raisedID]?.view.layer {
            layer.zPosition = 1
            if zoomedID == nil { cards.values.forEach { $0.view.isHidden = false } }
        } else if zoomTransition || !layoutInFlight {
            // A layout in the middle of a zoom's flight leaves its order to the completion.
            applyZoomVisibility()
        }
        if changed {
            invalidateTabDrag()
            let token = layoutGeneration.next()
            targetFrames = frames
            layoutSize = content.bounds.size
            layoutInFlight = play || fade
            for id in newIDs {
                guard let card = cards[id], let frame = frames[id] else { continue }
                card.view.frame = frame
                guard play || fade, let layer = card.view.layer else { continue }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.opacity = 0
                ChromeTokens.centerScalePivot(card.view)
                if play { layer.setValue(0.96, forKeyPath: "transform.scale") }
                CATransaction.commit()
                Motion.fade(layer, to: 1, duration: fade ? Motion.reduced : Motion.overlayIn)
                if play { Motion.move(layer, "transform.scale", to: 1) }
            }
            newIDs = []
            let finish = Motion.completion(after: fade ? Motion.reduced : Motion.chrome.appKitDuration, token: token,
                isCurrent: { [weak self] in self?.layoutGeneration.isCurrent($0) == true }, run: { [weak self] in
                    guard let self else { return }
                    self.layoutInFlight = false
                    self.applyZoomVisibility()
                    self.content.needsLayout = true
                })
            Motion.animate(Motion.chrome, in: play ? content : nil, changes: {
                for (id, frame) in frames {
                    guard let card = self.cards[id], card.view.frame != frame else { continue }
                    if play { card.view.animator().frame = frame }
                    else { card.view.frame = frame }
                }
            }, completion: fade ? nil : finish)
            if fade { DispatchQueue.main.asyncAfter(deadline: .now() + Motion.reduced, execute: finish) }
        } else if !layoutInFlight {
            for (id, frame) in frames where cards[id]?.view.frame != frame { cards[id]?.view.frame = frame }
        }
        // Each shown pane's top band shows its controls; none without a split.
        let shown = model == nil ? [:] : frames.filter { id, _ in zoomedID.map { $0 == id } ?? true }
        let bands = shown.mapValues {
            CGRect(x: $0.minX, y: $0.minY, width: $0.width, height: min(PaneControlsView.hoverBand, $0.height))
        }
        if bands != hoverBands {
            hoverBands = bands
            content.setHoverBands(bands)
            // Bands moved under a still pointer send no exit: find the pointer again.
            pendingHoverID = currentPointer().flatMap(pane(atBandPoint:))
            hoveredID = pendingHoverID
        }
        refreshControls()
        onPanesLaidOut?()
        guard let model else { return }
        for handle in handles { handle.isHidden = zoomedID != nil }
        for (divider, handle) in zip(model.dividers, handles) {
            let geometry = dividerGeometry(divider, model: model, frames: frames)
            handle.setAccessibilityValue(fraction(divider, in: model))
            Motion.animate(Motion.chrome, in: play ? content : nil, changes: {
                if play { handle.animator().frame = geometry.frame }
                else { handle.frame = geometry.frame }
            })
            handle.vertical = geometry.vertical
            handle.window?.invalidateCursorRects(for: handle)
        }
    }

    /// Gaps derive from the same pane frames used to place the cards.
    private func dividerGeometry(_ divider: SplitDivider, model: Session2Split, frames: [UUID: CGRect]) -> (frame: CGRect, vertical: Bool) {
        func pane(_ index: Int) -> CGRect { frames[model.tabIDs[index]] ?? .zero }
        switch divider {
        case let .panes(after: index):
            let a = pane(index), b = pane(index + 1)
            if model.layout == .stacked { return (CGRect(x: 0, y: a.maxY, width: content.bounds.width, height: b.minY - a.maxY), false) }
            return (CGRect(x: a.maxX, y: 0, width: b.minX - a.maxX, height: content.bounds.height), true)
        case .gridColumns:
            let a = pane(0), b = pane(1)
            return (CGRect(x: a.maxX, y: 0, width: b.minX - a.maxX, height: content.bounds.height), true)
        case let .gridRows(column):
            let top = model.tabIDs.count == 3 ? 1 : column
            let bottom = model.tabIDs.count == 3 ? 2 : column + 2
            let a = pane(top), b = pane(bottom)
            return (CGRect(x: a.minX, y: a.maxY, width: a.width, height: b.minY - a.maxY), false)
        }
    }

    private func fraction(_ divider: SplitDivider, in model: Session2Split) -> Double {
        switch divider {
        case let .panes(after: index): return model.fractions.prefix(index + 1).reduce(0, +)
        case .gridColumns:
            return model.tabIDs.count == 3 ? model.fractions[0] : model.fractions[0] + model.fractions[2]
        case let .gridRows(column):
            let top = model.tabIDs.count == 3 ? 1 : column
            let bottom = model.tabIDs.count == 3 ? 2 : column + 2
            return model.fractions[top] / (model.fractions[top] + model.fractions[bottom])
        }
    }

    private func step(_ divider: SplitDivider, by delta: Double) {
        guard let model = split?(), model.dividers.contains(divider) else { return }
        onResize?(divider, fraction(divider, in: model) + delta)
        layoutCards()
    }

    func drag(_ divider: SplitDivider, at point: NSPoint) {
        guard let model = split?() else { return }
        let geometry = dividerGeometry(divider, model: model, frames: model.frames(in: content.bounds, gap: ChromeTokens.splitGap))
        let vertical = geometry.vertical
        let extent = vertical ? content.bounds.width : content.bounds.height
        guard extent > 0 else { return }
        // Subtract prior gaps so the stored fraction describes usable pane area.
        let gapCount = model.layout == .grid ? 1 : model.tabIDs.count - 1
        let prior: Int
        if case let .panes(after: index) = divider { prior = index } else { prior = 0 }
        let coordinate = (vertical ? point.x : point.y) - CGFloat(prior) * ChromeTokens.splitGap - ChromeTokens.splitGap / 2
        let usable = extent - CGFloat(gapCount) * ChromeTokens.splitGap
        guard usable > 0 else { return }
        var position = Double(coordinate / usable)
        let even = evenPosition(divider, in: model)
        let snapped = abs(position - even) * Double(usable) <= Double(Self.snapDistance)
        if snapped { position = even }
        onResize?(divider, position)
        // At its limit when the move was clamped and a pane now sits at the minimum share; a
        // refused command (suspended, say) is not a limit.
        let stored = split?()
        let clamped = stored.map { abs(fraction(divider, in: $0) - position) > 1e-6
            && $0.fractions.contains { abs($0 - SessionSnapshot2.minimumPaneFraction) < 1e-6 } } ?? false
        let region: DividerRegion = snapped ? .even : (clamped ? .limit : .free)
        if dividerFeedback.update(region), region != .free { TrackpadFeedback.play(.alignment) }
        layoutCards()
    }

    /// The mouse went up: the next drag starts its feedback afresh.
    func endDividerDrag() { dividerFeedback.reset() }

    /// Where Balance Panes puts the divider: its position with every pane at an equal share.
    private func evenPosition(_ divider: SplitDivider, in model: Session2Split) -> Double {
        fraction(divider, in: model.withLayout(model.layout))
    }

    /// True while the panes are drawn away from their model frames.
    var pointerGated: (() -> Bool)?

    func activatePane(_ id: UUID) {
        guard !activationSuspended, visibleIDs.contains(id), activeID != id else { return }
        onActivate?(id)
    }

    private func installMonitors() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.view.window else { return }
                if event.type != .keyDown {
                    // Panes drawn away from their frames (a sidebar fold in flight) take no press.
                    guard self.pointerGated?() != true else { return }
                    // A pane control acts on its own pane; the click doesn't activate it.
                    if !self.paneControls.isHidden,
                       self.paneControls.bounds.contains(self.paneControls.convert(event.locationInWindow, from: nil)) { return }
                    for id in self.visibleIDs {
                        // A pane hidden under a zoomed one takes no click.
                        guard let card = self.cards[id], !card.view.isHidden else { continue }
                        if card.view.bounds.contains(card.view.convert(event.locationInWindow, from: nil)) { self.activatePane(id); break }
                    }
                } else { self.activateFocusedPane() }
            }
            return event
        }
        focusObserver = NotificationCenter.default.addObserver(forName: NSText.didBeginEditingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.activateFocusedPane() }
        }
        // Registered before the view may have a window, so it checks which window resigned.
        resignKeyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let window = self.view.window, note.object as? NSWindow === window else { return }
                self.pointerMoved(to: nil)
            }
        }
    }

    func activateFocusedPane() {
        guard let responder = view.window?.firstResponder as? NSView else { return }
        for id in visibleIDs {
            if let card = cards[id], responder === card.view || responder.isDescendant(of: card.view) { activatePane(id); break }
        }
    }

    // MARK: A tab dragged onto the page (mac-sidebar-drag-split)

    private func handleTabDrag(_ phase: SplitHostRoot.DragPhase, _ info: NSDraggingInfo?) -> NSDragOperation {
        let tab = info?.draggingPasteboard.string(forType: TabDrag.pasteboardType).flatMap(UUID.init(uuidString:))
        switch phase {
        case .entered, .updated:
            guard let tab, let info else { endTabDrag(); return [] }
            if pageDrag?.tab != tab { beginTabDrag(tab) }
            return updateTabDrag(at: content.convert(info.draggingLocation, from: nil))
        case .exited, .ended:
            endTabDrag()
            return []
        case .perform:
            // The zone the preview shows, as it shows it; a refused zone shows nothing.
            guard let tab, let drag = pageDrag, drag.tab == tab, let zone = drag.zone, drag.candidate != nil,
                  split?() == drag.split else {
                endTabDrag()
                return []
            }
            endTabDrag()
            return onDrop?(tab, zone) == true ? .move : []
        }
    }

    /// Entry: settle a fold, hide the pane controls, ask the window once, cache the frames (D5).
    private func beginTabDrag(_ tab: UUID) {
        onDragEntered?()
        view.layoutSubtreeIfNeeded()
        let model = split?()
        let frames = model?.frames(in: content.bounds, gap: ChromeTokens.splitGap)
            ?? activeID.map { [$0: content.bounds] } ?? [:]
        pageDrag = PageDrag(tab: tab, eligible: canDropTab?(tab) == true, split: model, frames: frames)
        dropFeedback.reset()
        hideDropPreview()
        showNote(nil, under: content.bounds)
        hideControls(animated: true)
        dropPreview.refreshStyle()
    }

    /// The pure zone hit test on cached frames; the candidate, the preview and the tick only
    /// when the zone changes. Never lays out panes or touches the catalog beyond the check.
    /// A tab that could drop but can't land here gets a note instead (D7).
    private func updateTabDrag(at point: CGPoint) -> NSDragOperation {
        guard var drag = pageDrag, drag.eligible else {
            hideDropPreview()
            showNote(nil, under: content.bounds)
            return []
        }
        let pane = drag.frames.first(where: { $0.value.contains(point) })?.key ?? drag.pane
            ?? drag.frames.min(by: { abs($0.value.midX - point.x) < abs($1.value.midX - point.x) })?.key
        let full = (drag.split?.tabIDs.count ?? 1) >= SessionSnapshot2.maximumSplitTabCount
        let zone = full ? nil : Session2Split.dropZone(at: point, split: drag.split, frames: drag.frames, current: drag.zone)
        if drag.resolved, zone == drag.zone, pane == drag.pane { return drag.candidate == nil ? [] : .move }
        var candidate = zone.flatMap { dropCandidate?(drag.tab, $0) }
        if let zone, candidate?.dropFits(drag.tab, on: zone, in: content.bounds, gap: ChromeTokens.splitGap) != true {
            candidate = nil
        }
        drag.zone = zone
        drag.candidate = candidate
        drag.pane = pane
        drag.resolved = true
        pageDrag = drag
        guard let zone, let landing = candidate?.frames(in: content.bounds, gap: ChromeTokens.splitGap)[drag.tab] else {
            // Full, or the page under the pointer has no room for a half: say so under it.
            let under = pane.flatMap { drag.frames[$0] }
            showNote(under == nil ? nil : (full ? .full : .noRoom), under: under ?? content.bounds)
            return []
        }
        showNote(nil, under: content.bounds)
        // A tick when the landing page or half changes (`mac-trackpad-feedback`).
        if dropFeedback.update(zone) { TrackpadFeedback.play(.alignment) }
        showDropPreview(at: landing)
        return .move
    }

    /// A held drag's caches no longer match the page: drop them; the next update re-enters.
    private func invalidateTabDrag() {
        guard pageDrag != nil else { return }
        pageDrag = nil
        hideDropPreview()
        showNote(nil, under: content.bounds)
    }

    private func endTabDrag() {
        pageDrag = nil
        dropFeedback.reset()
        hideDropPreview()
        showNote(nil, under: content.bounds)
    }

    /// In: a fade and a small settle; between zones: a glide on the panes' spring (D6).
    private func showDropPreview(at frame: CGRect) {
        _ = previewGeneration.next()
        if content.subviews.contains(dropPreview) == false { content.addSubview(dropPreview) }
        guard let layer = dropPreview.layer else { dropPreview.frame = frame; dropPreview.isHidden = false; return }
        if dropPreview.isHidden {
            // The settle grows the frame from just inside the landing area, so the layer keeps
            // AppKit's own anchor and later glides stay where the frame says.
            let animates = Motion.animates(content)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dropPreview.frame = animates ? frame.insetBy(dx: frame.width * 0.015, dy: frame.height * 0.015) : frame
            layer.opacity = 0
            CATransaction.commit()
            dropPreview.isHidden = false
            if animates {
                Motion.animate(Motion.Spring.settle, in: content) { self.dropPreview.animator().frame = frame }
                Motion.fade(layer, to: 1, duration: Motion.overlayIn)
            } else {
                Motion.fade(layer, to: 1, duration: Motion.crossFades(content) ? Motion.reduced : 0)
            }
            return
        }
        if dropPreview.frame != frame {
            if Motion.animates(content) {
                Motion.animate(Motion.chrome, in: content) { self.dropPreview.animator().frame = frame }
            } else if Motion.crossFades(content) {
                // Reduce Motion: the outline alone fades in at its new place; the pages never fade.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.opacity = 0
                dropPreview.frame = frame
                CATransaction.commit()
            } else {
                dropPreview.frame = frame
            }
        }
        // Back from a fade-out that hadn't finished, or into the new place under Reduce Motion.
        guard Motion.current(layer, "opacity") < 0.999 else { return }
        Motion.fade(layer, to: 1, duration: Motion.animates(content) ? Motion.overlayIn
            : (Motion.crossFades(content) ? Motion.reduced : 0))
    }

    private func hideDropPreview() {
        guard !dropPreview.isHidden else { return }
        let token = previewGeneration.next()
        guard let layer = dropPreview.layer, Motion.animates(content) || Motion.crossFades(content) else {
            dropPreview.layer?.opacity = 0
            dropPreview.isHidden = true
            return
        }
        Motion.fade(layer, to: 0, duration: Motion.crossFades(content) ? Motion.reduced : Motion.overlayOut) { [weak self] in
            guard let self, self.previewGeneration.isCurrent(token) else { return }
            self.dropPreview.isHidden = true
        }
    }

    /// The note at the bottom of the page under the pointer (D7); nil hides it.
    private func showNote(_ kind: SplitDropNote.Kind?, under pane: CGRect) {
        let shown = kind != nil
        let duration = Motion.animates(content) ? (shown ? Motion.overlayIn : Motion.overlayOut)
            : (Motion.crossFades(content) ? Motion.reduced : 0)
        guard let kind else {
            guard !dropNote.isHidden else { return }
            let token = noteGeneration.next()
            guard let layer = dropNote.layer, duration > 0 else {
                dropNote.layer?.opacity = 0
                dropNote.isHidden = true
                return
            }
            Motion.fade(layer, to: 0, duration: duration) { [weak self] in
                guard let self, self.noteGeneration.isCurrent(token) else { return }
                self.dropNote.isHidden = true
            }
            return
        }
        _ = noteGeneration.next()
        hideDropPreview()
        let announce = dropNote.isHidden || dropNote.kind != kind
        dropNote.show(kind)
        dropNote.frame = dropNote.frame(under: pane, in: content.bounds)
        if content.subviews.last !== dropNote { content.addSubview(dropNote) }
        if dropNote.isHidden {
            dropNote.layer?.opacity = 0
            dropNote.isHidden = false
        }
        if announce, let window = view.window {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: kind.rawValue,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
        if let layer = dropNote.layer { Motion.fade(layer, to: 1, duration: duration) }
    }

    /// The landing outline's frame in `paneFrames` coordinates while it shows. Tests read it.
    var dropPreviewFrame: CGRect? { dropPreview.isHidden ? nil : dropPreview.frame }
    /// The note shown under the pointer's page, if any. Tests read it.
    var dropNoteShown: SplitDropNote.Kind? { dropNote.isHidden ? nil : dropNote.kind }

    // MARK: Hover controls

    /// The pointer is at `point` (canvas coordinates; nil when it left the window): the pane
    /// whose top band holds it shows its controls after a short dwell, and leaving every band
    /// hides them after a short grace (mac-pane-controls D3).
    func pointerMoved(to point: CGPoint?) {
        let id = point.flatMap(pane(atBandPoint:))
        guard id != pendingHoverID else { return }
        pendingHoverID = id
        let token = controlsGeneration.next()
        let delay = id == nil ? Self.controlsGrace : (paneControls.isHidden ? Self.controlsDwell : 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.controlsGeneration.isCurrent(token) else { return }
            self.hoveredID = self.pendingHoverID
            self.refreshControls()
        }
    }

    private func pane(atBandPoint point: CGPoint) -> UUID? {
        hoverBands.first { $0.value.contains(point) }?.key
    }

    private func currentPointer() -> CGPoint? {
        guard let window = view.window, window.isKeyWindow else { return nil }
        return content.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    }

    /// Shows the hovered pane's controls when nothing covers that pane's top, else hides them.
    /// Runs on hover, after every layout, and when the address field, Find or a fold changes.
    func refreshControls() {
        guard let id = hoveredID, let frame = paneFrames[id], controlsAllowed(on: id, in: frame) else {
            hideControls(animated: true)
            return
        }
        let moving = paneControls.paneID != id
        // Runs on every layout and progress tick: change only what changed, so the capsule
        // never dirties the canvas it is laid out in.
        let state = ControlsState(pane: id, zoomed: zoomedID == id,
            enabled: PaneControl.allCases.map { paneControlEnabled?($0, id) ?? true })
        if state != shownControlsState {
            shownControlsState = state
            paneControls.paneID = id
            paneControls.setZoomed(state.zoomed)
            for (control, enabled) in zip(PaneControl.allCases, state.enabled) {
                paneControls.setEnabled(enabled, for: control)
            }
        }
        placeControls(in: frame)
        if content.subviews.last !== paneControls { content.addSubview(paneControls) }
        guard paneControls.isHidden || moving || (paneControls.layer?.opacity ?? 1) < 1 else { return }
        _ = controlsGeneration.next()
        paneControls.isHidden = false
        if let layer = paneControls.layer {
            Motion.fade(layer, to: 1, duration: Motion.animates(content) || Motion.crossFades(content) ? Motion.feedback : 0)
        }
    }

    private func controlsAllowed(on id: UUID, in frame: CGRect) -> Bool {
        split?() != nil && !activationSuspended && pageDrag == nil && pointerGated?() != true && paneControlsBlocked?(id) != true
            && sessions[id]?.pageFind.isPresented != true && cards[id] != nil
            && (zoomedID == nil || zoomedID == id)
            // A pane too narrow for the capsule would have it hang over its neighbour.
            && frame.width >= paneControls.preferredWidth + 2 * PaneControlsView.inset
    }

    private struct ControlsState: Equatable {
        var pane: UUID
        var zoomed: Bool
        var enabled: [Bool]
    }
    private var shownControlsState: ControlsState?

    private func placeControls(in frame: CGRect) {
        let width = paneControls.preferredWidth
        let inset = PaneControlsView.inset
        let target = CGRect(x: frame.maxX - inset - width, y: frame.minY + inset,
                            width: width, height: PaneControlsView.height).integral
        if paneControls.frame != target { paneControls.frame = target }
    }

    private func hideControls(animated: Bool) {
        guard !paneControls.isHidden else { return }
        let token = controlsGeneration.next()
        guard animated, let layer = paneControls.layer, Motion.animates(content) || Motion.crossFades(content) else {
            paneControls.layer?.opacity = 0
            paneControls.isHidden = true
            paneControls.paneID = nil
            shownControlsState = nil
            return
        }
        Motion.fade(layer, to: 0, duration: Motion.feedback) { [weak self] in
            guard let self, self.controlsGeneration.isCurrent(token) else { return }
            self.paneControls.isHidden = true
            self.paneControls.paneID = nil
            self.shownControlsState = nil
        }
    }

    /// The pointer at `point` (the coordinates of `paneFrames`), as the window's tracking
    /// areas report it. Tests use this.
    func movePointer(to point: CGPoint?) { pointerMoved(to: point) }

    private func applyZoomVisibility() {
        // Covered panes stay loaded but hidden, so WebKit treats them like background tabs.
        for (id, card) in cards {
            card.view.isHidden = zoomedID.map { $0 != id } ?? false
            card.view.layer?.zPosition = 0
        }
    }

    var paneFrames: [UUID: CGRect] {
        if let zoomedID { return [zoomedID: content.bounds] }
        return split?()?.frames(in: content.bounds, gap: ChromeTokens.splitGap) ?? [:]
    }

    /// Ends a pane's retirement at once, so its page is free for another host (Float Pane).
    func relinquish(_ id: UUID) {
        guard let finish = retirementFinishers[id] else { return }
        retiring[id]?.view.layer?.removeAllAnimations()
        finish()
    }

    /// Zoom Pane on the active pane, or back to the split.
    func toggleZoom() {
        guard let activeID, split?()?.tabIDs.contains(activeID) == true else { return }
        zoomedID = zoomedID == nil ? activeID : nil
        layoutCards(animated: true)
    }
    /// The active pane's resting frame in this view's coordinates: the whole canvas unsplit.
    var activePaneFrame: CGRect {
        guard let activeID, let frame = paneFrames[activeID] else { return content.bounds }
        return view.convert(frame, from: content)
    }
    /// `activePaneFrame` in window coordinates: where a new split's active pane comes to rest
    /// while its card is still moving there (the overview's split zoom lands on it).
    var activePaneFrameInWindow: CGRect { view.convert(activePaneFrame, to: nil) }
    /// Runs after every pane layout (window resize, divider drag, split change, activation).
    var onPanesLaidOut: (() -> Void)?
    var layoutBounds: CGRect { content.bounds }
    /// A window point in `paneFrames` coordinates.
    func layoutContentPoint(fromWindow point: NSPoint) -> CGPoint { content.convert(point, from: nil) }

    func shutdown() {
        concealAdoptedDestination(false)
        activationSuspended = false
        _ = layoutGeneration.next()
        endTabDrag()
        for card in retiring.values {
            card.view.layer?.removeAllAnimations()
            card.releaseHostedPage(ifOwnedByWindow: { self.ownsSession?($0) == true })
            card.view.removeFromSuperview()
            card.removeFromParent()
        }
        retiring = [:]
        retirementTokens = [:]
        retirementFinishers = [:]
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver) }
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        eventMonitor = nil
        focusObserver = nil
        resignKeyObserver = nil
        trackingGeneration += 1
        cards.values.forEach { $0.releaseHostedPage(ifOwnedByWindow: { self.ownsSession?($0) == true }); $0.removeFromParent() }
        cards.removeAll()
        sessions.removeAll()
    }

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver) }
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
    }
}

private final class SplitCanvas: NSView {
    override var isFlipped: Bool { true }
    var onLayout: (() -> Void)?
    /// The pointer entered or left a pane's top band, at this point (canvas coordinates).
    var onPointer: ((CGPoint) -> Void)?
    private var bands: [NSTrackingArea] = []
    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = false
    }
    /// Tracking areas over each pane's top band; entering one shows that pane's controls.
    func setHoverBands(_ rects: [UUID: CGRect]) {
        let current = Dictionary(uniqueKeysWithValues: bands.compactMap { area in
            (area.userInfo?["pane"] as? UUID).map { ($0, area.rect) }
        })
        guard current != rects else { return }
        bands.forEach(removeTrackingArea)
        bands = rects.map { id, rect in
            NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: ["pane": id])
        }
        bands.forEach(addTrackingArea)
    }
    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea?.userInfo?["pane"] is UUID else { return super.mouseEntered(with: event) }
        onPointer?(convert(event.locationInWindow, from: nil))
    }
    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea?.userInfo?["pane"] is UUID else { return super.mouseExited(with: event) }
        // Bands may be entered and left in either order; the point decides which pane it is in.
        onPointer?(convert(event.locationInWindow, from: nil))
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }
    override func layout() { super.layout(); onLayout?() }
}

private final class SplitDragHandle: NSView {
    var vertical = true
    var onDrag: ((NSPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var divider: SplitDivider?
    var onStep: ((SplitDivider, Double) -> Void)?
    override func accessibilityPerformIncrement() -> Bool {
        guard let onStep, let divider else { return false }
        onStep(divider, 0.05)
        return true
    }
    override func accessibilityPerformDecrement() -> Bool {
        guard let onStep, let divider else { return false }
        onStep(divider, -0.05)
        return true
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: vertical ? .resizeLeftRight : .resizeUpDown) }
    override func mouseDown(with event: NSEvent) {
        guard let window, let superview else { return }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            onDrag?(superview.convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp { break }
        }
        onDragEnd?()
    }
}

/// Public responder hook also covers Tab navigation and programmatic WebKit focus.
final class SplitAwareWindow: NSWindow {
    var onFirstResponderChange: (() -> Void)?
    var onOverviewKeyDown: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onOverviewKeyDown?(event) == true { return }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onOverviewKeyDown?(event) == true { return true }
        // ⌘Return and ⌥⌘Return in a Rain text field or the Library's list are that control's
        // own keys (the address field opens its address in a pane, the Library opens a row),
        // not New Pane's menu key. A focused page gets them through WebKit as before.
        if ToolbarAddressEditor.isCommandReturn(event), let responder = firstResponder as? NSView,
           responder is NSTextView || responder is LibraryCollectionView {
            responder.keyDown(with: event)
            return true
        }
        // Rain-first: ⌘P and ⇧⌘P open the palettes before the page sees them (mac-sessions D2),
        // matched by the P key's position so a non-Latin layout works.
        if event.type == .keyDown, Self.isPaletteKey(event), let browser = windowController as? BrowserWindowController {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            if flags == .command { browser.showSessionsPalette(self); return true }
            if flags == [.command, .shift] { browser.showCommandPalette(self); return true }
        }
        // Rain-first: ⌘S reaches this window's controller before the web view, so a page
        // that handles ⌘S itself never keeps the sidebar toggle (mac-keyboard precedence).
        // Called directly: NSWindow and NSSplitViewController answer `toggleSidebar:` too,
        // and theirs would collapse the split's reservation behind the fold host.
        if Self.isRainFirst(event), let browser = windowController as? BrowserWindowController {
            browser.toggleSidebar(self)
            return true
        }
        if super.performKeyEquivalent(with: event) { return true }
        // A site shortcut on a non-Latin layout, which the menu can't match by its letter. An ⌥
        // combination gets here only after the focused field let it go (`mac-site-shortcuts` D3).
        // AppKit can offer one key here twice; it acts once.
        if let item = SiteShortcutMenu.shared.item(matchingNonLatin: event),
           let browser = windowController as? BrowserWindowController, browser.validateMenuItem(item) {
            let identity = (event.timestamp, event.keyCode)
            if lastSiteShortcutKey.map({ $0 == identity }) != true {
                lastSiteShortcutKey = identity
                browser.openSiteShortcut(item, event: event)
            }
            return true
        }
        return false
    }
    private var lastSiteShortcutKey: (TimeInterval, UInt16)?

    /// ⌘S alone: Show/Hide Sidebar. Save As keeps ⇧⌘S, compact mode ⌃⌘S.
    /// A non-Latin layout (Russian ы, say) matches by the S key's position, as menus do.
    /// The P key: by its character on a Latin layout, by position (`kVK_ANSI_P`) otherwise,
    /// as ⌘S does.
    static func isPaletteKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let characters = event.charactersIgnoringModifiers?.lowercased() else { return false }
        if characters == "p" { return true }
        return !characters.unicodeScalars.allSatisfy(\.isASCII) && event.keyCode == 35
    }

    static func isRainFirst(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == .command,
              let characters = event.charactersIgnoringModifiers?.lowercased() else { return false }
        if characters == "s" { return true }
        let latin = characters.unicodeScalars.allSatisfy(\.isASCII)
        return !latin && event.keyCode == 1 // kVK_ANSI_S
    }
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        if accepted { onFirstResponderChange?() }
        return accepted
    }
}

private final class SplitHostRoot: NSView {
    enum DragPhase { case entered, updated, exited, perform, ended }
    var onMagnify: ((NSEvent) -> Void)?
    /// Rain's tab drag over the page (`mac-sidebar-drag-split` D5).
    var onDrag: ((DragPhase, NSDraggingInfo?) -> NSDragOperation)?
    override func magnify(with event: NSEvent) { onMagnify?(event) }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { onDrag?(.entered, sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { onDrag?(.updated, sender) ?? [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { _ = onDrag?(.exited, sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { onDrag?(.perform, sender) == .move }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { _ = onDrag?(.ended, sender) }
    override func draggingEnded(_ sender: NSDraggingInfo) { _ = onDrag?(.ended, sender) }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { false }
}
