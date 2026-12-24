// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore

/// A tab in the overview (`mac-tab-overview`): its picture, with a caption below. A real button
/// supplies native activation and VoiceOver; the close is a separate accessible button and the
/// decorative picture never enters VO order.
///
/// Layers: the button itself is unclipped and owns the grid's FLIP position and the entrance
/// and retire scale and fade. `lift` scales the picture on hover, press and as a drop target,
/// and carries its shadow and rings; `content` inside it clips the panes to radius 10. The
/// caption is beside `lift` and never scales.
@MainActor
final class TabOverviewCard: NSButton, NSDraggingSource {
    /// A drag over the overview: the card dragged, a card it can split with, or neither.
    enum DragRole { case none, source, target, other }

    static let captionHeight: CGFloat = 34
    private(set) var item: SidebarModel.Item?
    /// The split this card stands for, and its panes in the split's order; nil for one tab.
    private(set) var split: Session2Split?
    private(set) var paneItems: [SidebarModel.Item] = []
    let closeControl = OverviewCloseButton(frame: NSRect(x: 0, y: 0, width: OverviewCloseButton.hitSize,
                                                         height: OverviewCloseButton.hitSize))
    private let lift = OverviewFlippedView()
    /// The resting shadow, and the deeper one a lifted picture fades to.
    private let restShadow = OverviewShadowView()
    private let liftShadow = OverviewShadowView()
    private let content = OverviewFlippedView()
    private var panes: [UUID: OverviewPaneView] = [:]
    private let plus = NSImageView()
    private let pressWash = NSView()
    private let currentRing = OverviewRingView()
    private let focusRing = OverviewRingView()
    private let checkBadge = OverviewCheckBadge()
    /// Made on the first drop over this card: a glass view per card costs while scrolling.
    private var dropWash: OverviewDropWash?
    private let caption = OverviewCaption()
    private var pictures: [UUID: NSImage] = [:]
    private var favicons: [UUID: NSImage] = [:]
    private var previewBackground: NSColor?
    private var tracking: NSTrackingArea?
    private var retirement = MotionGeneration()
    private var hovering = false
    private var pressing = false
    var onChoose: (() -> Void)?
    var onClose: (() -> Void)?
    /// A ⇧- or ⌘-click on the card (`mac-tab-selection` D3): it adds or removes the card from
    /// the selection, never opens.
    var onSelect: ((NSEvent.ModifierFlags) -> Void)?
    /// Whether this card's tab can be dragged (not a pinned tile, not in a private window).
    var canDrag: (() -> Bool)?
    var onDragBegan: (() -> Void)?
    /// Whether the pointer may lift the card now (not while the overview leaves).
    var hoverAllowed: (() -> Bool)?
    var onDragEnded: (() -> Void)?
    /// The card's VoiceOver actions and context menu, current when asked.
    var actions: (() -> [(title: String, run: () -> Void)])?

    /// In Tab Overview's selection (`mac-tab-selection`): the check badge and the caption capsule.
    private(set) var inSelection = false

    /// `animated` false during a selection rectangle, where nothing moves.
    func setInSelection(_ value: Bool, animated: Bool) {
        guard value != inSelection else { return }
        inSelection = value
        if animated { animateBadge(in: value) }
        applyState()
    }
    /// The keyboard has moved the highlight here: the focus ring shows.
    var keyboardHighlighted = false {
        didSet {
            guard keyboardHighlighted != oldValue else { return }
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            applyState()
        }
    }
    var dragRole: DragRole = .none {
        didSet {
            guard dragRole != oldValue else { return }
            if dragRole != .none { hovering = false; showClose(false) }
            if dragRole != .target { dropSide = nil }
            applyState()
            updateLift()
            if dragRole == .none { DispatchQueue.main.async { [weak self] in self?.syncHoverToPointer() } }
        }
    }
    /// The side a dropped tab would land on (`true`: leading), while this card is the target.
    var dropSide: Bool? {
        didSet {
            guard dropSide != oldValue else { return }
            let appearing = oldValue == nil
            if let dropSide {
                if !appearing, Motion.crossFades(self) || Motion.animates(self) {
                    Motion.crossFadeContents(of: lift, duration: Motion.crossFades(self) ? Motion.reduced : Motion.feedback)
                }
                makeDropWash().leading = dropSide
                needsLayout = true
            }
            setDropWashShown(dropSide != nil)
        }
    }
    var hasSnapshot: Bool { snapshotImage != nil }
    /// The picture's ground as drawn: the window's, or the "+" card's quiet fill.
    var groundColor: CGColor? { content.layer?.backgroundColor }
    /// The picture of the card's own tab (the active pane of a split).
    var snapshotImage: NSImage? { item.flatMap { pictures[$0.id] } }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(item: SidebarModel.Item?) {
        self.item = item
        super.init(frame: .zero)
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.masksToBounds = false
        target = self
        action = #selector(choose)
        setAccessibilityIdentifier(item.map { "tabOverview.card.\($0.id)" } ?? "tabOverview.newTab")
        lift.wantsLayer = true
        lift.layer?.masksToBounds = false
        content.wantsLayer = true
        content.layer?.masksToBounds = true
        content.layer?.cornerRadius = ChromeTokens.radiusCard
        content.layer?.cornerCurve = .continuous
        pressWash.wantsLayer = true
        pressWash.layer?.opacity = 0
        for child in [lift, content, pressWash, currentRing, focusRing, checkBadge, caption, plus] as [NSView] {
            child.setAccessibilityElement(false)
        }
        addSubview(lift)
        lift.addSubview(restShadow)
        lift.addSubview(liftShadow)
        lift.addSubview(content)
        content.addSubview(pressWash)
        focusRing.lineWidth = 3
        focusRing.isHidden = true
        currentRing.isHidden = true
        checkBadge.isHidden = true
        for child in [currentRing, focusRing, checkBadge] as [NSView] { lift.addSubview(child) }
        addSubview(caption)
        if item == nil {
            plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 28, weight: .medium))
            plus.contentTintColor = .secondaryLabelColor
            plus.imageScaling = .scaleNone
            content.addSubview(plus, positioned: .below, relativeTo: pressWash)
            caption.title.stringValue = "New Tab"
            caption.quiet = true
            caption.showsIcons = false
        } else {
            closeControl.toolTip = "Close Tab"
            closeControl.target = self
            closeControl.action = #selector(closeTab)
            closeControl.setAccessibilityLabel("Close \(item?.title ?? "Tab")")
            closeControl.setAccessibilityIdentifier("tabOverview.close.\(item?.id.uuidString ?? "new")")
            closeControl.alphaValue = 0
            lift.addSubview(closeControl)
        }
        reconcilePanes()
        updateCaption()
        applyState()
        applyShadow(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    // MARK: Model

    /// Preserve view identity while a tab's title, selection, loaded state or split changes.
    func update(item: SidebarModel.Item?, panes: [SidebarModel.Item] = [], split: Session2Split? = nil) {
        let panes = split == nil ? [] : panes
        guard self.item != item || self.paneItems != panes || self.split != split else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if captionText(item: item, panes: split == nil ? [] : panes) != caption.title.stringValue
            || self.item?.isSelected != item?.isSelected {
            Motion.crossFadeContents(of: caption, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        if self.item?.isSelected != item?.isSelected {
            Motion.crossFadeContents(of: lift, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        self.item = item
        self.split = split
        self.paneItems = panes
        reconcilePanes()
        updateCaption()
        closeControl.setAccessibilityLabel("Close \(item?.title ?? "Tab")")
        applyState()
        needsLayout = true
    }

    /// The tabs whose pictures this card shows: every pane of its split, or its own tab.
    var shownTabs: [SidebarModel.Item] {
        guard let item else { return [] }
        return split == nil || paneItems.isEmpty ? [item] : paneItems
    }

    private func reconcilePanes() {
        let ids = Set(shownTabs.map(\.id))
        for (id, pane) in panes where !ids.contains(id) {
            pane.removeFromSuperview()
            panes[id] = nil
            pictures[id] = nil
        }
        for tab in shownTabs where panes[tab.id] == nil {
            let pane = OverviewPaneView(id: tab.id)
            content.addSubview(pane, positioned: .below, relativeTo: pressWash)
            panes[tab.id] = pane
        }
        let compact = panes.count > 1
        for tab in shownTabs {
            guard let pane = panes[tab.id] else { continue }
            pane.compact = compact
            pane.set(host: Self.host(of: tab), isStartPage: tab.isStartPage, favicon: favicons[tab.id])
        }
    }

    private static func host(of item: SidebarModel.Item) -> String {
        if item.isStartPage { return "" }
        let url = URL(string: item.faviconKey)
        let fallback = URL(string: "https://" + item.host)
        return AddressResolver.hostForDisplay(url?.host == nil ? fallback : url)
    }

    private func captionText(item: SidebarModel.Item?, panes: [SidebarModel.Item]) -> String {
        guard let item else { return "New Tab" }
        if panes.count > 1 { return panes.map(\.title).joined(separator: " & ") }
        return item.title
    }

    private func updateCaption() {
        guard let item else { return }
        let tabs = shownTabs
        caption.title.stringValue = captionText(item: item, panes: split == nil ? [] : paneItems)
        // A blank New Tab has no icon: its title stands alone, and in a split only the other
        // tab's favicon shows.
        let marked = tabs.filter { !$0.isStartPage }
        caption.showsIcons = !marked.isEmpty
        caption.showsSecondIcon = marked.count > 1
        for (index, icon) in caption.icons.enumerated() {
            guard marked.indices.contains(index) else { continue }
            let tab = marked[index]
            icon.host = Self.host(of: tab)
            icon.isStartPage = false
            icon.image = favicons[tab.id]
        }
        let host = Self.host(of: item)
        let label = tabs.count > 1 ? "Split View, \(caption.title.stringValue)" : (host.isEmpty ? item.title : "\(item.title), \(host)")
        setAccessibilityLabel(label)
        caption.needsLayout = true
    }

    /// Pictures and favicons by tab, and the page's ground behind a picture.
    func update(pictures: [UUID: NSImage], favicons: [UUID: NSImage], background: NSColor?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let duration = Motion.crossFades(self) ? Motion.reduced : (Motion.animates(self) ? Motion.crossFade : 0)
        self.favicons = favicons
        previewBackground = background
        for tab in shownTabs {
            guard let pane = panes[tab.id] else { continue }
            let image = pictures[tab.id]
            self.pictures[tab.id] = image
            pane.set(image: image, background: tab.id == item?.id ? background : nil, duration: duration)
            pane.set(host: Self.host(of: tab), isStartPage: tab.isStartPage, favicon: favicons[tab.id])
        }
        updateCaption()
        applyState()
        needsLayout = true
    }

    // MARK: Geometry

    /// The picture's rect in the card, at rest (no hover scale).
    private var pictureFrame: NSRect {
        NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - Self.captionHeight))
    }

    /// Where the card's own tab is drawn, in the card at rest: the whole picture, or the
    /// active pane's share of a split. The zoom lands here.
    var snapshotBounds: NSRect {
        layoutSubtreeIfNeeded()
        if let item, split != nil, let pane = panes[item.id] { return pane.frame.offsetBy(dx: lift.frame.minX, dy: lift.frame.minY) }
        return pictureFrame
    }

    /// The half a dropped tab would land on, in the card at rest.
    func dropFrame(leading: Bool) -> NSRect {
        let picture = pictureFrame
        let inset: CGFloat = 6
        let width = max(0, picture.width / 2 - inset * 1.5)
        return NSRect(x: leading ? picture.minX + inset : picture.midX + inset / 2, y: picture.minY + inset,
                      width: width, height: max(0, picture.height - inset * 2))
    }

    override func layout() {
        super.layout()
        let picture = pictureFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if lift.frame != picture {
            lift.layer?.removeAnimation(forKey: "rain.lift")
            lift.layer?.transform = CATransform3DIdentity
            lift.frame = picture
        }
        CATransaction.commit()
        let margin = OverviewShadowView.margin
        for shadow in [restShadow, liftShadow] { shadow.frame = lift.bounds.insetBy(dx: -margin, dy: -margin) }
        content.frame = lift.bounds
        pressWash.frame = content.bounds
        currentRing.frame = lift.bounds
        currentRing.radius = ChromeTokens.radiusCard
        // 2 pt clear of the picture at any width (Increase Contrast thickens it).
        let ringOutset = 2 + focusRing.lineWidth
        focusRing.frame = lift.bounds.insetBy(dx: -ringOutset, dy: -ringOutset)
        focusRing.radius = ChromeTokens.radiusCard + ringOutset
        let badge = OverviewCheckBadge.side
        // The disc sits 8 pt in from the picture's corner; its view has 2 pt more for the shadow.
        let badgeInset = OverviewCheckBadge.inset - (badge - OverviewCheckBadge.disc) / 2
        checkBadge.frame = NSRect(x: lift.bounds.maxX - badgeInset - badge, y: lift.bounds.maxY - badgeInset - badge,
                                 width: badge, height: badge)
        let hit = OverviewCloseButton.hitSize
        let circleInset: CGFloat = 8
        closeControl.frame = NSRect(x: circleInset - (hit - OverviewCloseButton.circle) / 2,
                                    y: circleInset - (hit - OverviewCloseButton.circle) / 2, width: hit, height: hit)
        if let dropSide, let dropWash { dropWash.frame = dropFrame(leading: dropSide) }
        caption.frame = NSRect(x: 0, y: picture.maxY, width: bounds.width, height: Self.captionHeight)
        plus.frame = content.bounds
        layoutPanes()
    }

    private func layoutPanes() {
        let bounds = content.bounds
        guard let split, panes.count > 1 else {
            for pane in panes.values {
                pane.frame = bounds
                pane.layer?.cornerRadius = 0
            }
            return
        }
        let frames = split.frames(in: bounds, gap: 2)
        for (id, pane) in panes {
            pane.frame = (frames[id] ?? .zero).integral
            pane.layer?.cornerRadius = 4
        }
    }

    // MARK: State

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    private static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    private func applyState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let contrast = Self.increaseContrast
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // A split's gutters show a hairline's grey between its panes.
            let ground: NSColor = item == nil ? .quaternarySystemFill : (panes.count > 1 ? .separatorColor : .windowBackgroundColor)
            content.layer?.backgroundColor = ground.cgColor
            content.layer?.borderColor = (contrast ? NSColor.labelColor.withAlphaComponent(0.5) : NSColor.separatorColor).cgColor
            pressWash.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor
        }
        content.layer?.borderWidth = item == nil ? 0 : (contrast ? 1 : 0.5)
        currentRing.isHidden = item?.isSelected != true
        currentRing.lineWidth = contrast ? 3 : 2
        focusRing.isHidden = !keyboardHighlighted
        focusRing.color = .keyboardFocusIndicatorColor
        if focusRing.lineWidth != (contrast ? 4 : 3) {
            focusRing.lineWidth = contrast ? 4 : 3
            needsLayout = true
        }
        checkBadge.isHidden = !inSelection
        caption.selected = inSelection
        caption.current = item?.isSelected == true
        let dimmed: CGFloat = switch dragRole {
        case .source: 0.4
        case .other: 0.45
        case .none, .target: 1
        }
        // The picture dims, not the focus ring around it.
        for part in [content, currentRing, checkBadge, caption] as [NSView] { part.alphaValue = dimmed }
        // Selected means in the selection; the window's current tab says so in its value.
        setAccessibilitySelected(inSelection)
        setAccessibilityValue(item?.isSelected == true ? "Current Tab" : nil)
    }

    /// The badge grows in from 0.6 on a soft spring and fades; leaving, it fades (D8).
    private func animateBadge(in value: Bool) {
        guard let layer = checkBadge.layer else { return }
        if Motion.crossFades(self) || !Motion.animates(self) {
            if Motion.crossFades(self) { Motion.crossFadeContents(of: lift, duration: Motion.reduced) }
            return
        }
        if value {
            checkBadge.isHidden = false
            ChromeTokens.centerScalePivot(checkBadge)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.setValue(0.6, forKeyPath: "transform.scale")
            layer.opacity = 0
            CATransaction.commit()
            Motion.move(layer, "transform.scale", to: 1, Motion.Spring.settle)
            Motion.fade(layer, to: 1, duration: Motion.feedback)
        } else {
            Motion.crossFadeContents(of: lift, duration: Motion.feedback)
        }
    }

    private var lifted: Bool { pressing ? false : (dragRole == .target || (hovering && dragRole == .none)) }

    private var liftScale: CGFloat {
        if pressing { return ChromeTokens.Control.pressScale }
        return lifted ? 1.02 : 1
    }

    /// The resting shadow shows unless the picture is lifted, when the deeper one fades in; a
    /// dragged or dimmed card, and the "+" card, have none.
    private func applyShadow(animated: Bool) {
        let dark = isDark
        restShadow.style = .init(blur: 3, offsetY: 1, alpha: dark ? 0.30 : 0.12)
        liftShadow.style = .init(blur: 24, offsetY: 8, alpha: dark ? 0.45 : 0.22)
        let hasShadow = item != nil && dragRole != .source && dragRole != .other
        let targets: [(OverviewShadowView, Float)] = [(restShadow, hasShadow && !lifted ? 1 : 0),
                                                      (liftShadow, hasShadow && lifted ? 1 : 0)]
        for (view, opacity) in targets {
            guard let layer = view.layer else { continue }
            guard animated, Motion.animates(self) || Motion.crossFades(self) else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.removeAnimation(forKey: "opacity")
                layer.opacity = opacity
                CATransaction.commit()
                continue
            }
            let duration = Motion.crossFades(self) ? Motion.reduced : (lifted ? Motion.Spring.settle.duration : Motion.chrome.duration)
            Motion.fade(layer, to: opacity, duration: duration)
        }
    }

    /// The picture's scale and shadow follow hover, press and being a drop target.
    private func updateLift() {
        guard let layer = lift.layer else { return }
        applyShadow(animated: true)
        guard Motion.animates(self) else {
            resetLiftScale()
            return
        }
        ChromeTokens.centerScalePivot(lift)
        let spring: Motion.Spring = pressing ? Motion.Spring(duration: Motion.feedback, bounce: 0)
            : (lifted ? .settle : .chrome)
        Motion.move(layer, "transform.scale", to: liftScale, spring, key: "rain.lift")
    }

    private func resetLiftScale() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lift.layer?.removeAnimation(forKey: "rain.lift")
        lift.layer?.setValue(CGFloat(1), forKeyPath: "transform.scale")
        CATransaction.commit()
    }

    private func setPressed(_ value: Bool) {
        guard pressing != value else { return }
        pressing = value
        if let wash = pressWash.layer {
            Motion.fade(wash, to: value ? 1 : 0, duration: Motion.animates(self) || Motion.crossFades(self) ? Motion.feedback : 0)
        }
        updateLift()
    }

    private func makeDropWash() -> OverviewDropWash {
        if let dropWash { return dropWash }
        let wash = OverviewDropWash()
        wash.isHidden = true
        wash.setAccessibilityElement(false)
        if closeControl.superview === lift { lift.addSubview(wash, positioned: .below, relativeTo: closeControl) }
        else { lift.addSubview(wash) }
        dropWash = wash
        return wash
    }

    private func setDropWashShown(_ shown: Bool) {
        guard let dropWash, let layer = dropWash.layer else { return }
        if shown, dropWash.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0
            CATransaction.commit()
            dropWash.isHidden = false
            layoutSubtreeIfNeeded()
        }
        guard Motion.animates(self) || Motion.crossFades(self) else {
            layer.opacity = shown ? 1 : 0
            dropWash.isHidden = !shown
            return
        }
        Motion.fade(layer, to: shown ? 1 : 0, duration: Motion.crossFades(self) ? Motion.reduced : Motion.feedback) { [weak self] in
            guard let self, self.dropSide == nil else { return }
            self.dropWash?.isHidden = true
        }
    }

    // MARK: Lifecycle

    func revive() {
        ChromeTokens.centerScalePivot(self)
        _ = retirement.next()
        if let layer, superview == nil || !isEnabled {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            layer.transform = CATransform3DIdentity
            layer.opacity = 1
            // A retirement can be reversed before detachment. Start its entrance
            // from the same clean state as a detached card, in either motion mode.
            if superview != nil, Motion.animates(self) || Motion.crossFades(self) {
                layer.opacity = 0
                Motion.fade(layer, to: 1, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
                if Motion.animates(self) {
                    layer.setValue(CGFloat(0.96), forKeyPath: "transform.scale")
                    Motion.move(layer, "transform.scale", to: 1, Motion.chrome)
                }
            }
            CATransaction.commit()
        }
        applyState()
        isEnabled = true
        closeControl.isEnabled = true
    }

    func retire() {
        let token = retirement.next()
        dragRole = .none
        guard let layer, Motion.animates(self) || Motion.crossFades(self) else {
            removeFromSuperview()
            discardSnapshot()
            return
        }
        isEnabled = false
        closeControl.isEnabled = false
        if Motion.animates(self) { Motion.move(layer, "transform.scale", to: 0.96, Motion.chrome) }
        Motion.fade(layer, to: 0, duration: Motion.crossFades(self) ? Motion.reduced : Motion.overlayOut) { [weak self] in
            guard let self, self.retirement.isCurrent(token) else { return }
            self.removeFromSuperview()
            self.discardSnapshot()
        }
    }

    /// Card reuse must not turn the snapshot store's bounded cache into an
    /// unbounded second owner, or retain private images after window teardown.
    func discardSnapshot() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        hovering = false
        pressing = false
        dragRole = .none
        resetLiftScale()
        closeControl.layer?.removeAnimation(forKey: "opacity")
        closeControl.alphaValue = 0
        pressWash.layer?.opacity = 0
        pictures.removeAll()
        for pane in panes.values { pane.discard() }
        applyShadow(animated: false)
    }

    /// Before the zoom measures the picture: back to rest at once, the close hidden.
    func settleForZoom() {
        hovering = false
        pressing = false
        resetLiftScale()
        closeControl.alphaValue = 0
        applyShadow(animated: false)
    }

    func resetMotionIfNeeded() {
        guard Motion.reduceMotion else { return }
        resetLiftScale()
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyState(); applyShadow(animated: false) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyState()
        applyShadow(animated: false)
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        let closeOpacity = closeControl.layer.map { Motion.current($0, "opacity") } ?? closeControl.alphaValue
        if closeOpacity > 0.01, hit === closeControl || hit.isDescendant(of: closeControl) { return hit }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        // ⇧- or ⌘-click adds or removes the card from the selection (`mac-tab-selection` D3).
        let modifiers = event.modifierFlags.intersection([.shift, .command])
        if item != nil, let onSelect, !modifiers.isEmpty {
            onSelect(modifiers)
            return
        }
        // A plain click opens the tab, as before selection came: a click that only selected
        // left the person on Tab Overview. The first click of a double-click has already opened.
        guard event.clickCount < 2 || item == nil else { return }
        setPressed(true)
        defer { setPressed(false) }
        guard item != nil, canDrag?() == true, let window else {
            super.mouseDown(with: event)
            return
        }
        // A press that moves 4 pt drags the tab; one that doesn't opens it on mouse-up inside.
        let start = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { sendAction(action, to: target) }
                return
            }
            if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) >= 4 {
                setPressed(false)
                beginDrag(with: next, grabbedAt: convert(start, from: nil))
                return
            }
        }
    }

    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }

    /// Hover again from where the pointer is, after a drag that tracking areas didn't see.
    func syncHoverToPointer() {
        guard let window, window.isKeyWindow, superview != nil else { return setHover(false) }
        setHover(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    private func setHover(_ value: Bool) {
        let value = value && dragRole == .none && isEnabled && hoverAllowed?() != false
        guard value != hovering else { return }
        hovering = value
        showClose(value)
        updateLift()
    }

    private func showClose(_ shown: Bool) {
        let shown = shown && item != nil
        if shown { closeControl.prepareSurface() }
        if let close = closeControl.layer, Motion.animates(self) || Motion.crossFades(self) {
            let duration = Motion.crossFades(self) ? Motion.reduced : (shown ? Motion.feedback : 0.15)
            Motion.fade(close, to: shown ? 1 : 0, duration: duration)
        } else {
            closeControl.alphaValue = shown ? 1 : 0
        }
    }

    // MARK: Drag

    private func beginDrag(with event: NSEvent, grabbedAt grab: NSPoint) {
        guard let item else { return }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(item.id.uuidString, forType: TabDrag.pasteboardType)
        let dragging = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let picture = pictureFrame
        let scale: CGFloat = 0.6
        // The picture at 60 %, still held where it was grabbed.
        let frame = NSRect(x: grab.x - (grab.x - picture.minX) * scale, y: grab.y - (grab.y - picture.minY) * scale,
                           width: picture.width * scale, height: picture.height * scale)
        dragging.setDraggingFrame(frame, contents: dragImage(size: frame.size))
        hovering = false
        showClose(false)
        updateLift()
        onDragBegan?()
        let session = beginDraggingSession(with: [dragging], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragEnded?()
    }

    /// The picture as the pointer carries it: its snapshot, or the placeholder, rounded, at 0.9.
    private func dragImage(size: NSSize) -> NSImage {
        let image = NSImage(size: size)
        guard size.width > 1, size.height > 1 else { return image }
        let picture = snapshotImage
        let favicon = item.flatMap { favicons[$0.id] }
        let host = item.map(Self.host(of:)) ?? ""
        let startPage = item?.isStartPage == true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            image.lockFocus()
            defer { image.unlockFocus() }
            let rect = NSRect(origin: .zero, size: size)
            let radius = ChromeTokens.radiusCard * 0.6
            NSGraphicsContext.current?.cgContext.setAlpha(0.9)
            NSGraphicsContext.current?.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
            if let picture {
                (previewBackground ?? .windowBackgroundColor).setFill()
                rect.fill()
                picture.draw(in: OverviewImageFill.frame(for: picture.size, in: size, flipped: false))
            } else {
                NSColor.windowBackgroundColor.setFill()
                rect.fill()
                NSColor.quaternarySystemFill.setFill()
                rect.fill()
                let side: CGFloat = 24
                let glyph = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
                if startPage || favicon === SidebarSiteIcon.globe {
                    SiteMonogram.drawSymbol(startPage ? "square.dashed" : "globe", pointSize: side, in: glyph)
                } else if let favicon {
                    favicon.draw(in: glyph)
                } else {
                    SiteMonogram.draw(host, in: glyph)
                }
            }
            NSColor.separatorColor.setStroke()
            let edge = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
            edge.lineWidth = 0.5
            edge.stroke()
            NSGraphicsContext.current?.cgContext.endTransparencyLayer()
        }
        return image
    }

    // MARK: Actions

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let list = actions?() ?? []
        return list.isEmpty ? nil : list.map { entry in
            NSAccessibilityCustomAction(name: entry.title) { entry.run(); return true }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let list = actions?() ?? []
        guard !list.isEmpty else { return nil }
        let menu = NSMenu()
        for entry in list {
            let menuItem = NSMenuItem(title: entry.title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = OverviewMenuAction(run: entry.run)
            menu.addItem(menuItem)
        }
        return menu
    }

    @objc private func runMenuAction(_ sender: NSMenuItem) { (sender.representedObject as? OverviewMenuAction)?.run() }
    @objc private func choose() { onChoose?() }
    @objc private func closeTab() { onClose?() }
}

/// A context menu entry's action, carried on its item.
private final class OverviewMenuAction: NSObject {
    let run: () -> Void
    init(run: @escaping () -> Void) { self.run = run }
}

/// Top-left origin, so a top-aligned snapshot sits at y = 0.
final class OverviewFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The crop shared by a card and the overview zoom: the snapshot fills the frame
/// at its own aspect, top-aligned and centered across, never letterboxed.
enum OverviewImageFill {
    static func frame(for image: NSSize, in bounds: NSSize, flipped: Bool) -> NSRect {
        guard image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else {
            return NSRect(origin: .zero, size: bounds)
        }
        let scale = max(bounds.width / image.width, bounds.height / image.height)
        let size = NSSize(width: image.width * scale, height: image.height * scale)
        return NSRect(x: (bounds.width - size.width) / 2, y: flipped ? 0 : bounds.height - size.height,
                      width: size.width, height: size.height)
    }
}

/// A snapshot as layer contents, scaled to the frame the fill computes.
final class OverviewImagePlane: NSView {
    let image: NSImage

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        updateLayer()
    }

    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.contentsGravity = .resize
        layer?.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}

/// Favicon with the shared site fallback used throughout Rain.
final class PageSiteIcon: NSView {
    var isStartPage = false { didSet { if isStartPage != oldValue { needsDisplay = true } } }
    var host = "" {
        didSet {
            if host != oldValue {
                Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
                needsDisplay = true
            }
        }
    }
    var image: NSImage? {
        didSet {
            guard image !== oldValue else { return }
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isStartPage || image === SidebarSiteIcon.globe {
            let side = min(bounds.width, bounds.height, 32)
            SiteMonogram.drawSymbol(isStartPage ? "square.dashed" : "globe", pointSize: side,
                                    in: NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side))
            return
        }
        if let image {
            let side = min(bounds.width, 32)
            image.draw(in: NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side))
            return
        }
        SiteMonogram.draw(host, in: bounds)
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
