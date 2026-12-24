// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore

/// Borderless command bar. A child of the browser window, over the page card.
@MainActor
final class CommandBarPanelController: NSWindowController {
    static let preferredWidth = ChromeTokens.toolbarFieldMax
    /// The field's radius, so the list matches what it hangs from (`mac-controls` slice 3).
    static let cornerRadius: CGFloat = ChromeTokens.Control.radiusField

    private let panel: CommandBarPanel
    private let backdrop = CommandBarBackdrop()
    private let stack = NSStackView()
    private var offeredRows: [CommandBarRow] = []
    private var rows: [CommandBarRow] = []
    private var rowViews: [CommandBarRowControl] = []
    private var retiringRows: [String: CommandBarRowControl] = [:]
    private var retirementHeight: CGFloat = 0
    private var selection: Int?
    private var mouseMonitor: Any?
    private var parentKeyObserver: NSObjectProtocol?
    private var appearanceObserver: NSObjectProtocol?
    private var closing = false
    private weak var parentWindow: NSWindow?

    var queryProvider: (() -> String)?
    var querySetter: ((String) -> Void)?
    private var storedQuery = ""
    private var presented = false
    private var preparingPresentation = false
    private var motionGeneration = MotionGeneration()
    var onKeyDown: ((NSEvent) -> Bool)?
    var anchor: (() -> NSRect)?
    var onQueryChange: ((String) -> Void)?
    var onPerform: ((CommandBarRow, Bool) -> Void)?
    var onClose: (() -> Void)?
    var onPresentationChange: ((Bool) -> Void)?

    var isPresented: Bool { presented }
    var query: String { queryProvider?() ?? storedQuery }
    var displayedRows: [CommandBarRow] { rows }
    var selectionIndex: Int? { selection }
    var selectedRow: CommandBarRow? {
        guard let selection, rows.indices.contains(selection) else { return nil }
        return rows[selection]
    }

    init() {
        panel = CommandBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.preferredWidth, height: 56),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init(window: panel)
        panel.isFloatingPanel = true
        panel.level = .normal
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isRestorable = false
        panel.hasShadow = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = false
        installViews()
        appearanceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPageTint() }
        }

    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CommandBarPanelController is created in code")
    }

    deinit {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
        }
        if let appearanceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appearanceObserver)
        }
        if let parentKeyObserver { NotificationCenter.default.removeObserver(parentKeyObserver) }
    }

    func present(in parent: NSWindow, text: String, selectAll: Bool) {
        guard parent.attachedSheet == nil else { return }
        if !parent.isKeyWindow, parent.attachedSheet == nil {
            WindowOrdering.makeKeyAndOrderFront(parent)
        }
        guard parent.attachedSheet == nil else { return }
        parentWindow = parent
        if let parentKeyObserver { NotificationCenter.default.removeObserver(parentKeyObserver) }
        parentKeyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
            object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.closeBar() }
            }
        let entering = !presented
        let wasVisible = panel.isVisible
        if entering { _ = motionGeneration.next() }
        if !presented { onPresentationChange?(true) }
        presented = true
        preparingPresentation = true
        let generation = motionGeneration.value
        setQuery(text, notify: true)
        preparingPresentation = false
        guard presented, motionGeneration.isCurrent(generation) else { return }
        reposition()
        // Adding a child can order it on screen. Its first frame must already
        // be under the field, never animated from the initial screen origin.
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        updateVisibility(entering: entering, wasVisible: wasVisible)
        installMonitor()
    }

    func closeBar() {
        guard !closing, presented else { return }
        closing = true
        defer { closing = false }
        if presented { onPresentationChange?(false) }
        presented = false
        let generation = motionGeneration.next()
        removeMonitor()
        if let parentKeyObserver {
            NotificationCenter.default.removeObserver(parentKeyObserver)
            self.parentKeyObserver = nil
        }
        onClose?()
        guard motionGeneration.isCurrent(generation), !presented else { return }
        guard let layer = backdrop.layer,
              Motion.animates(backdrop) || Motion.crossFades(backdrop) else {
            finishClose(generation: generation)
            return
        }
        // Before the first commit, the model contains entry's unseen targets.
        // Rebase both exit properties to the pending animation starts instead.
        if layer.presentation() == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for key in ["opacity", "transform"] {
                if let pending = layer.animation(forKey: key) as? CABasicAnimation,
                   let from = pending.fromValue {
                    layer.removeAnimation(forKey: key)
                    layer.setValue(from, forKeyPath: key)
                }
            }
            CATransaction.commit()
        }
        Motion.fade(layer, to: 0, duration: Motion.crossFades(backdrop) ? Motion.reduced : Motion.overlayOut) { [weak self] in
            self?.finishClose(generation: generation)
        }
    }

    private func finishClose(generation: Int) {
        guard motionGeneration.isCurrent(generation), !presented else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        backdrop.layer?.removeAnimation(forKey: "transform")
    }

    func applyAppearance(_ appearance: NSAppearance) {
        guard presented else { return }
        panel.appearance = appearance
        applyPageTint()
    }

    func reposition() {
        guard let parent = parentWindow ?? panel.parent else { return }
        updateVisibleRows()
        let card = anchor?() ?? parent.contentView?.bounds ?? NSRect(x: 0, y: 0, width: Self.preferredWidth, height: 400)
        if let content = parent.contentView {
            let point = content.convert(NSPoint(x: card.midX, y: card.midY), from: nil)
            panel.appearance = (content.hitTest(point) ?? content).effectiveAppearance
        }
        applyPageTint()
        let screenCard = parent.convertToScreen(card)
        let width = max(0, screenCard.width)
        let height = fittedHeight
        let x = screenCard.midX - width / 2
        let y = screenCard.minY - ChromeTokens.dropdownGap - height
        let frame = NSRect(x: x, y: y, width: width, height: height)
        if panel.frame != frame {
            let scaleAnimation = backdrop.layer?.animation(forKey: "transform") as? CABasicAnimation
            let scale = backdrop.layer?.presentation()?.transform.m11
                ?? (scaleAnimation?.fromValue as? NSValue)?.caTransform3DValue.m11
            let heightChange = frame.height - panel.frame.height
            // Geometry is synchronous; only content fades/scales. A fixed maxY
            // makes result-count changes grow down from the field's bottom edge.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.setFrame(frame, display: true)
            for control in retiringRows.values {
                control.setFrameOrigin(NSPoint(x: control.frame.origin.x, y: control.frame.origin.y + heightChange))
            }
            CATransaction.commit()
            panel.contentView?.layoutSubtreeIfNeeded()
            if let layer = backdrop.layer, let scaleAnimation, let scale {
                let remaining = scaleAnimation.duration - (layer.convertTime(CACurrentMediaTime(), from: nil) - scaleAnimation.beginTime)
                if remaining > 0 { animateScale(from: scale, duration: remaining) }
            }
        }
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    func setRows(_ rows: [CommandBarRow], keepsEditingWhenEmpty: Bool = false) {
        offeredRows = rows
        if rows.isEmpty, presented, !keepsEditingWhenEmpty { closeBar() }
        updateVisibleRows()
        reposition()
        // An empty result set hides only the dropdown. Keep the editing session
        // and its Tabs mode alive until the user explicitly dismisses it.
        if presented, !preparingPresentation { updateVisibility(entering: false, wasVisible: panel.isVisible) }
    }

    private func updateVisibility(entering: Bool, wasVisible: Bool) {
        guard !rows.isEmpty else {
            panel.orderOut(nil)
            return
        }
        WindowOrdering.orderFront(panel)
        if entering || !wasVisible { animateEntry(wasVisible: wasVisible) }
    }

    private var rowCapacity: Int {
        guard let parent = panel.parent ?? parentWindow, let content = parent.contentView,
              let anchor = anchor?() else { return CommandBarModel.rowLimit }
        let bottom = content.convert(content.bounds, to: nil).minY
        let available = anchor.minY - ChromeTokens.dropdownGap - bottom - 2 * ChromeTokens.dropdownPadding
        return min(CommandBarModel.rowLimit, max(0, Int(available / CommandBarRowControl.rowHeight)))
    }

    private func updateVisibleRows() {
        let rows = Array(offeredRows.prefix(rowCapacity))
        guard rows != self.rows else { return }
        let kept = selection.flatMap { self.rows[safe: $0]?.id }
        Motion.crossFadeContents(of: backdrop, duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade)
        self.rows = rows
        rebuildRows()
        if let kept, let index = rows.firstIndex(where: { $0.id == kept && $0.isEnabled }) {
            selection = index
        } else {
            selection = rows.firstIndex(where: \.isEnabled)
        }
        applySelection()
    }

    func testingSetQuery(_ text: String) {
        setQuery(text, notify: true)
    }

    func testingActivate(newTab: Bool) {
        performSelection(newTab: newTab)
    }

    func testingMoveSelection(by delta: Int) {
        moveSelection(by: delta)
    }

    func testingChoose(id: String, newTab: Bool) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        selection = index
        applySelection()
        performSelection(newTab: newTab)
    }

    func testingClickOutside() {
        closeBar()
    }

    func testingDisplay(in parent: NSWindow, text: String, rows: [CommandBarRow]) {
        parentWindow = parent
        _ = motionGeneration.next()
        if !presented { onPresentationChange?(true) }
        presented = true
        preparingPresentation = true
        setQuery(text, notify: false)
        setRows(rows)
        preparingPresentation = false
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.layer?.removeAllAnimations()
        backdrop.layer?.opacity = 1
        backdrop.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
        WindowOrdering.orderFront(panel)
    }

    private func installViews() {
        backdrop.layer?.opacity = 0
        backdrop.setAccessibilityIdentifier("commandBar")
        backdrop.setAccessibilityLabel("Suggestions")
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(stack)
        panel.contentView = backdrop
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            stack.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: ChromeTokens.dropdownPadding),
        ])
        applyPageTint()
    }

    /// The list hangs under the address field in the field's own neutral colours: page theme
    /// colours never reach the chrome (`mac-card-chrome` D9).
    private func applyPageTint() {
        let owner = (parentWindow ?? panel.parent)?.windowController as? BrowserWindowController
        backdrop.effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = SidebarAppearance.isDark
            let foreground = ChromeTokens.Arc.ink.color(dark: dark)
            let fill = ChromeTokens.Arc.cardGround.color(dark: dark)
            if !backdrop.foreground.isEqual(foreground) || !backdrop.fillColor.isEqual(fill) {
                let duration = owner?.toolbarAddress.layer?.animation(forKey: "rain.crossFade")?.duration
                    ?? (Motion.crossFades(backdrop) ? Motion.reduced : Motion.crossFade)
                Motion.crossFadeContents(of: backdrop, duration: duration)
            }
            backdrop.foreground = foreground
            backdrop.fillColor = fill
            backdrop.applyElevation()
            for control in rowViews + Array(retiringRows.values) {
                control.foreground = foreground
                control.panelFill = fill
            }
        }
    }

    private var fittedHeight: CGFloat {
        let rowsHeight = CGFloat(rows.count) * CommandBarRowControl.rowHeight
        return max(rowsHeight + 2 * ChromeTokens.dropdownPadding, retirementHeight)
    }

    private func setQuery(_ text: String, notify: Bool) {
        storedQuery = text
        querySetter?(text)
        if notify { onQueryChange?(text) }
    }

    private func rebuildRows() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let animatesRows = Motion.animates(backdrop) || Motion.crossFades(backdrop)
        if !animatesRows {
            let retired = Array(retiringRows.values)
            retiringRows.removeAll()
            for control in retired {
                control.revive() // Invalidate any pending retirement before detaching.
                control.removeFromSuperview()
            }
            retirementHeight = 0
        }
        let wanted = Set(rows.map(\.id))
        var available = Dictionary(uniqueKeysWithValues: rowViews.map { ($0.rowID, $0) })
        for control in rowViews where !wanted.contains(control.rowID) {
            if animatesRows {
                // Keep outgoing bottom rows inside the child window until their
                // fade finishes; shrinking it now would clip their drawing.
                retirementHeight = max(retirementHeight, backdrop.bounds.height)
            }
            let frame = control.convert(control.bounds, to: backdrop)
            if stack.arrangedSubviews.contains(control) { stack.removeArrangedSubview(control) }
            control.rowWidthConstraint?.isActive = false
            control.removeFromSuperview()
            // Hosted tests and detached windows must not enqueue removals or
            // re-enter reconciliation from an animation completion.
            guard animatesRows else { continue }
            backdrop.addSubview(control, positioned: .above, relativeTo: stack)
            control.frame = frame
            control.onClick = nil
            control.setAccessibilityElement(false)
            retiringRows[control.rowID] = control
            control.retire { [weak self, weak control] in
                guard let self, let control, self.retiringRows[control.rowID] === control,
                      !self.rowViews.contains(where: { $0 === control }),
                      !self.stack.arrangedSubviews.contains(control),
                      control.superview === self.backdrop else { return }
                self.retiringRows.removeValue(forKey: control.rowID)
                control.removeFromSuperview()
                if self.retiringRows.isEmpty {
                    let needsResize = self.retirementHeight > 0
                    self.retirementHeight = 0
                    if self.presented, needsResize { self.reposition() }
                }
            }
        }
        rowViews = rows.enumerated().map { index, row in
            let reused = available.removeValue(forKey: row.id) ?? retiringRows.removeValue(forKey: row.id)
            let control = reused ?? CommandBarRowControl(row: row)
            if reused == nil {
                control.translatesAutoresizingMaskIntoConstraints = false
                control.heightAnchor.constraint(equalToConstant: CommandBarRowControl.rowHeight).isActive = true
                control.rowWidthConstraint = control.widthAnchor.constraint(equalTo: stack.widthAnchor)
            }
            control.revive()
            control.foreground = backdrop.foreground
            control.panelFill = backdrop.fillColor
            control.update(row: row)
            if stack.arrangedSubviews[safe: index] !== control {
                if stack.arrangedSubviews.contains(control) { stack.removeArrangedSubview(control) }
                stack.insertArrangedSubview(control, at: index)
            }
            control.rowWidthConstraint?.isActive = true
            if reused == nil { control.fadeIn() }
            control.onHover = { [weak self] in
                guard let self, row.isEnabled, self.selection != index else { return }
                self.selection = index
                self.applySelection(hover: true)
            }
            control.onClick = { [weak self] in
                self?.selection = index
                self?.applySelection()
                self?.performSelection(newTab: false)
            }
            return control
        }
        if retiringRows.isEmpty { retirementHeight = 0 }
    }

    private func applySelection(hover: Bool = false) {
        for (index, view) in rowViews.enumerated() {
            view.selectionFromHover = hover
            view.isChosen = index == selection
        }
    }

    func moveSelection(by delta: Int) {
        let enabled = rows.indices.filter { rows[$0].isEnabled }
        guard !enabled.isEmpty else {
            selection = nil
            applySelection()
            return
        }
        let current = selection.flatMap { enabled.contains($0) ? $0 : nil } ?? enabled[0]
        guard let position = enabled.firstIndex(of: current) else {
            selection = enabled[0]
            applySelection()
            return
        }
        let next = min(max(position + delta, 0), enabled.count - 1)
        selection = enabled[next]
        applySelection()
    }

    func performSelection(newTab: Bool) {
        guard presented else { return }
        guard let selection, rows.indices.contains(selection) else { return }
        let row = rows[selection]
        guard row.isEnabled else { return }
        onPerform?(row, newTab && row.opensInNewTab)
    }

    /// Entry and exit share the content layer and one generation. Retargeting
    /// reads its presentation values, including a reopen before exit finishes.
    private func animateEntry(wasVisible: Bool) {
        guard let layer = backdrop.layer else { return }
        let moves = Motion.animates(backdrop)
        let fades = Motion.crossFades(backdrop)
        guard moves || fades else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            layer.opacity = 1
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
            return
        }
        // Before the first compositor commit, preserve the pending fade's start.
        if wasVisible, layer.presentation() == nil,
           let pending = layer.animation(forKey: "opacity") as? CABasicAnimation,
           let from = pending.fromValue as? NSNumber {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = from.floatValue
            CATransaction.commit()
        }
        if !wasVisible {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            layer.opacity = 0
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
        Motion.fade(layer, to: 1, duration: 0.12)
        if moves {
            let scale = wasVisible ? layer.presentation()?.transform.m11 ?? layer.transform.m11 : 0.98
            animateScale(from: scale, duration: 0.12)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "transform")
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
    }

    private func animateScale(from scale: CGFloat, duration: TimeInterval) {
        guard let layer = backdrop.layer else { return }
        // Keep AppKit's anchorPoint/position intact. Compensate the scale around
        // the field's bottom-center, just above the panel's top edge.
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = (1 - scale) * layer.bounds.width * (0.5 - layer.anchorPoint.x)
        transform.m42 = (1 - scale) * (layer.bounds.height * (1 - layer.anchorPoint.y) + ChromeTokens.dropdownGap)
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: transform)
        animation.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        animation.duration = duration
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil)
        animation.timingFunction = Motion.curve
        animation.preferredFrameRateRange = Motion.frameRate
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.add(animation, forKey: "transform")
        CATransaction.commit()
    }

    private func installMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.presented, !self.closing else { return false }
                if event.type == .keyDown { return self.onKeyDown?(event) ?? false }
                let inAnchor = event.window === self.parentWindow && self.anchor?().contains(event.locationInWindow) == true
                if event.window !== self.panel && !inAnchor {
                    self.closeBar()
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    private func removeMonitor() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
private final class CommandBarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class CommandBarBackdrop: NSView {
    var foreground = NSColor.labelColor
    var fillColor = NSColor.windowBackgroundColor
    // Rounded corners are transparent even with Reduce Transparency enabled.
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = CommandBarPanelController.cornerRadius
        layer?.masksToBounds = true
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("CommandBarBackdrop is created in code") }

    /// The window supplies the shadow; a content-layer shadow is clipped by its frame.
    func applyElevation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
            layer?.borderColor = ChromeTokens.Arc.hairline.color(dark: SidebarAppearance.isDark).cgColor
            layer?.borderWidth = 1
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyElevation()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Motion.crossFadeContents(of: self, duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade)
        applyElevation()
        needsDisplay = true
    }
}

@MainActor
private final class CommandBarRowControl: NSView {
    static let rowHeight: CGFloat = 32
    var onClick: (() -> Void)?
    var onHover: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var pressed = false {
        didSet {
            guard pressed != oldValue else { return }
            Motion.crossFadeContents(of: self, duration: Motion.reduceMotion ? Motion.reduced : Motion.feedback)
            incoming.isPressed = pressed
            outgoing.isPressed = pressed
        }
    }
    var selectionFromHover = false
    var isChosen = false {
        didSet {
            guard isChosen != oldValue else { return }
            if Motion.reduceMotion || !selectionFromHover || !isChosen {
                Motion.crossFadeContents(of: self, duration: Motion.reduceMotion ? Motion.reduced : (selectionFromHover ? 0.15 : Motion.crossFade))
            }
            incoming.isChosen = isChosen
            outgoing.isChosen = isChosen
        }
    }
    private let incoming: CommandBarRowSurface
    private let outgoing: CommandBarRowSurface
    private var generation = MotionGeneration()
    private var retirementGeneration = MotionGeneration()
    private var retiring = false
    private var fadeDeadline: CFTimeInterval = 0
    var rowWidthConstraint: NSLayoutConstraint?
    var rowID: String { incoming.row.id }
    var foreground = NSColor.labelColor {
        didSet {
            guard !foreground.isEqual(oldValue) else { return }
            incoming.foreground = foreground
            outgoing.foreground = foreground
            outgoing.composite = nil
        }
    }

    var panelFill = NSColor.windowBackgroundColor {
        didSet {
            guard !panelFill.isEqual(oldValue) else { return }
            incoming.panelFill = panelFill
            outgoing.panelFill = panelFill
            outgoing.composite = nil
        }
    }

    init(row: CommandBarRow) {
        incoming = CommandBarRowSurface(row: row)
        outgoing = CommandBarRowSurface(row: row)
        super.init(frame: .zero)
        wantsLayer = true
        for surface in [outgoing, incoming] {
            surface.wantsLayer = true
            surface.setAccessibilityElement(false)
            addSubview(surface)
        }
        outgoing.layer?.opacity = 0
        updateAccessibility(row)
    }

    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        incoming.frame = bounds
        outgoing.frame = bounds
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        retiring || super.hitTest(point) == nil ? nil : self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if !retiring, incoming.row.isEnabled { onHover?() }
    }

    override func mouseExited(with event: NSEvent) { pressed = false }

    override func mouseDown(with event: NSEvent) {
        guard !retiring, incoming.row.isEnabled else { return }
        onHover?()
        pressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let perform = pressed && !retiring && incoming.row.isEnabled && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if perform { onClick?() }
    }

    private func updateAccessibility(_ row: CommandBarRow) {
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityIdentifier(row.id)
        setAccessibilityLabel([row.title, row.subtitle, row.kindHint].filter { !$0.isEmpty }.joined(separator: ", "))
        setAccessibilityEnabled(row.isEnabled)
    }

    func fadeIn() {
        guard Motion.animates(self) || Motion.crossFades(self), let layer = incoming.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        Motion.fade(layer, to: 1, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        CATransaction.commit()
    }

    func retire(completion: @escaping () -> Void) {
        retiring = true
        let token = retirementGeneration.next()
        guard Motion.animates(self) || Motion.crossFades(self), let layer else {
            completion()
            return
        }
        Motion.fade(layer, to: 0, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade) { [weak self] in
            guard let self, self.retirementGeneration.isCurrent(token) else { return }
            completion()
        }
    }

    func revive() {
        guard retiring else { return }
        retiring = false
        _ = retirementGeneration.next()
        updateAccessibility(incoming.row)
        if let layer {
            Motion.fade(layer, to: 1, duration: Motion.crossFades(self) ? Motion.reduced :
                        (Motion.animates(self) ? Motion.crossFade : 0))
        }
    }

    /// Flatten the two visible planes before reusing them. This includes the
    /// partially visible incoming row, so repeated typing never discards it.
    private func captureComposite() -> NSImage? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        incoming.displayIfNeeded()
        outgoing.displayIfNeeded()
        let scale = window?.backingScaleFactor ?? 1
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(bounds.width * scale)), pixelsHigh: Int(ceil(bounds.height * scale)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext else { return nil }
        context.scaleBy(x: scale, y: scale)
        // Render each surface at its presentation opacity, without baking in
        // the control's independent insertion/removal opacity.
        for surface in [outgoing, incoming] {
            guard let layer = surface.layer else { continue }
            if let presentation = layer.presentation() {
                presentation.render(in: context)
            } else {
                let target = layer.opacity
                if let animation = layer.animation(forKey: "opacity") as? CABasicAnimation,
                   let from = animation.fromValue as? NSNumber { layer.opacity = from.floatValue }
                layer.render(in: context)
                layer.opacity = target
            }
        }
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    func update(row: CommandBarRow) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard incoming.row != row else { return }
        updateAccessibility(row)
        let token = generation.next()
        guard let front = incoming.layer, let back = outgoing.layer,
              Motion.animates(self) || Motion.crossFades(self) else {
            incoming.row = row
            outgoing.composite = nil
            incoming.layer?.removeAllAnimations()
            outgoing.layer?.removeAllAnimations()
            incoming.layer?.opacity = 1
            outgoing.layer?.opacity = 0
            fadeDeadline = 0
            return
        }
        let now = CACurrentMediaTime()
        let duration = Motion.crossFades(self) ? Motion.reduced : Motion.crossFade
        let inFlight = front.animation(forKey: "opacity") != nil && fadeDeadline > now
        guard let composite = captureComposite() else {
            // With no laid-out surface there is no visible content to preserve.
            // Keep any insertion fade running while updating its drawing.
            incoming.row = row
            return
        }
        if !inFlight { fadeDeadline = now + duration }
        let remaining = max(0, fadeDeadline - now)
        outgoing.row = incoming.row
        outgoing.composite = composite
        back.removeAnimation(forKey: "opacity")
        front.removeAnimation(forKey: "opacity")
        back.opacity = 1
        incoming.row = row
        front.opacity = 0
        Motion.fade(back, to: 0, duration: remaining) { [weak self] in
            guard let self, self.generation.isCurrent(token) else { return }
            self.outgoing.composite = nil
            self.outgoing.row = self.incoming.row
        }
        Motion.fade(front, to: 1, duration: remaining)
    }

}

@MainActor
final class CommandBarRowSurface: NSView {
    static let rowHeight: CGFloat = 32
    var foreground = NSColor.labelColor { didSet { needsDisplay = true } }

    var panelFill = NSColor.windowBackgroundColor { didSet { needsDisplay = true } }
    /// The chosen row's wash: the controls' selected wash, as in ⌘P (`mac-controls` slice 3).
    var selectionWash: NSColor {
        ChromeTokens.Control.wash(.pressed, dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }
    var textBackground: NSColor {
        row.isEnabled && (isChosen || isPressed)
            ? ToolbarAddressView.composite(selectionWash, over: panelFill) : panelFill
    }
    var secondaryColor: NSColor {
        ToolbarAddressView.secondaryForeground(foreground, over: textBackground)
    }

    var isChosen = false {
        didSet { if isChosen != oldValue { needsDisplay = true } }
    }

    var isPressed = false { didSet { needsDisplay = true } }

    var row: CommandBarRow { didSet { needsDisplay = true } }
    var composite: NSImage? { didSet { needsDisplay = true } }

    init(row: CommandBarRow) {
        self.row = row
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CommandBarRowControl is created in code")
    }

    override func draw(_ dirtyRect: NSRect) {
        if let composite {
            composite.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
            return
        }
        let selected = isChosen && row.isEnabled
        let radius = ChromeTokens.Control.radius
        if selected || (isPressed && row.isEnabled) {
            selectionWash.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: radius, yRadius: radius).fill()
        }
        let titleColor = row.isEnabled ? foreground : secondaryColor
        let subtitleColor = secondaryColor
        let titleFont = NSFont.systemFont(ofSize: ChromeTokens.Control.fontLabel, weight: selected ? .medium : .regular)
        let subtitleFont = NSFont.systemFont(ofSize: ChromeTokens.Control.fontDetail)
        let hintFont = NSFont.systemFont(ofSize: ChromeTokens.Control.fontDetail)
        let hintColor = secondaryColor
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let textY = (bounds.height - titleFont.ascender + titleFont.descender) / 2
        // The 12 pt hint and subtitle share the 13 pt title's baseline.
        let detailY = textY - titleFont.descender + subtitleFont.descender
        let iconRect = NSRect(x: 16, y: (bounds.height - 16) / 2, width: 16, height: 16)
        drawGlyph(row.glyph, in: iconRect, tint: titleColor, fraction: row.isEnabled || selected ? 1 : 0.45)

        let hint = row.kindHint as NSString
        // The chosen row shows the key that opens it, after what it does: "Switch to Tab ↩".
        // Every row keeps the key's slot, so the hints stay one column as the choice moves.
        let key = "↩"
        let keySize = Keycap.size(key)
        let hintWidth = hint.length == 0 ? 0 : ceil(hint.size(withAttributes: [.font: hintFont]).width)
        let hintMaxX = bounds.width - 16 - keySize.width - 6
        let trailing = bounds.width - hintMaxX + hintWidth + (hintWidth > 0 ? 8 : 2)
        let textX: CGFloat = 44
        let textWidth = max(0, bounds.width - textX - trailing)
        if selected {
            let keyRect = NSRect(x: bounds.width - 16 - keySize.width, y: (bounds.height - keySize.height) / 2,
                                 width: keySize.width, height: keySize.height)
            Keycap.draw(key, in: keyRect, dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                        ink: secondaryColor)
        }
        if hint.length > 0 {
            hint.draw(
                in: NSRect(x: hintMaxX - hintWidth, y: detailY, width: hintWidth, height: hintFont.ascender - hintFont.descender),
                withAttributes: [
                    .font: hintFont,
                    .foregroundColor: hintColor,
                    .paragraphStyle: style,
                ]
            )
        }
        let title = row.title as NSString
        let subtitle = row.subtitle as NSString
        if subtitle.length == 0 {
            title.draw(
                in: NSRect(x: textX, y: textY, width: textWidth, height: titleFont.ascender - titleFont.descender),
                withAttributes: [
                    .font: titleFont,
                    .foregroundColor: titleColor,
                    .paragraphStyle: style,
                ]
            )
            return
        }
        let titleWidth = min(title.size(withAttributes: [.font: titleFont]).width, textWidth * 0.62)
        title.draw(
            in: NSRect(x: textX, y: textY, width: titleWidth, height: titleFont.ascender - titleFont.descender),
            withAttributes: [
                .font: titleFont,
                .foregroundColor: titleColor,
                .paragraphStyle: style,
            ]
        )
        let subtitleX = textX + titleWidth + 8
        let subtitleWidth = max(0, textX + textWidth - subtitleX)
        subtitle.draw(
            in: NSRect(x: subtitleX, y: detailY, width: subtitleWidth, height: subtitleFont.ascender - subtitleFont.descender),
            withAttributes: [
                .font: subtitleFont,
                .foregroundColor: row.isEnabled ? subtitleColor : titleColor,
                .paragraphStyle: style,
            ]
        )
    }

    private func drawGlyph(_ glyph: CommandBarGlyph, in iconRect: NSRect, tint: NSColor, fraction: CGFloat) {
        switch glyph {
        case let .symbol(name):
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
            let configured = image.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: ChromeTokens.symbolRow, weight: .medium)
            ) ?? image
            let color: NSColor
            if case let .space(space) = row {
                color = space.color.map { SpaceTint.color(named: $0) } ?? .controlAccentColor
            } else { color = tint }
            let tinted = configured.withSymbolConfiguration(.init(paletteColors: [color])) ?? configured
            tinted.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: fraction)
        case let .monogram(_, source):
            NSGraphicsContext.saveGraphicsState()
            if let context = NSGraphicsContext.current?.cgContext { context.setAlpha(fraction) }
            SiteMonogram.draw(source, in: iconRect)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}
