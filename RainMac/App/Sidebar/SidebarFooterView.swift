// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import Observation

/// Library, space dots, and the create menu, in muted ink (`mac-card-chrome` D9); the
/// servers glyph joins Library while local servers run. Dots overflow only when they cannot fit;
/// the strip then shows a run of sessions that always holds the current one (`mac-sidebar-details`).
@MainActor
final class SidebarFooterView: NSView {
    static let iconSide: CGFloat = ChromeTokens.Arc.door

    var onShowSpace: ((SpaceKey) -> Void)?
    var onHoverSpace: ((SpaceKey) -> Void)?
    var onDropTab: ((SpaceKey, UUID) -> Void)?
    var owningSpace: ((UUID) -> SpaceKey?)?
    var onNewSplit: (() -> Void)?
    var canNewSplit: (() -> Bool)?
    var onNewTab: (() -> Void)?
    /// New Folder (mac-sidebar-folders F7), offered while `canNewFolder` says one fits.
    var onNewFolder: (() -> Void)?
    var canNewFolder: (() -> Bool)?
    var onNewSpace: (() -> Void)?
    var onToggleLibrary: (() -> Void)?
    var onShowServers: ((NSButton) -> Void)?

    private let libraryButton = ChromeButton()
    /// The Library glyph's download badge (`mac-download-feedback`).
    private let downloadBadge = DownloadBadge()
    private var seenStarts: Int?
    private var badgeUpdated = Date.distantPast
    private var badgeUpdatePending = false
    private let serversButton = ChromeButton()
    private var serversObservationStopped = false
    private let createButton = ChromeButton()
    private let overflowButton = ChromeButton()
    private var libraryActive = false
    private var spaceButtons: [SpaceSwitchButton] = []
    private var allSpaces: [SidebarModel.SpaceButton] = []
    private var visibleLimit = 0
    /// The first session the strip shows while it overflows.
    private var visibleStart = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure(libraryButton, symbol: "books.vertical", size: ChromeTokens.Arc.footerGlyph,
                  label: "Library", identifier: "sidebar.library", action: #selector(toggleLibrary(_:)))
        configure(createButton, symbol: "plus", size: ChromeTokens.Arc.createGlyph,
                  label: "Create", identifier: "sidebar.create", action: #selector(createSpace(_:)))
        configure(overflowButton, symbol: "ellipsis", size: ChromeTokens.Arc.createGlyph,
                  label: "All Sessions", identifier: "sidebar.spaceOverflow", action: #selector(showOverflow(_:)))
        configure(serversButton, symbol: "server.rack", size: ChromeTokens.Arc.footerGlyph,
                  label: "Local Servers", identifier: "sidebar.localServers", action: #selector(showServers(_:)))
        serversButton.isHidden = true
        addSubview(libraryButton)
        addSubview(serversButton)
        addSubview(createButton)
        downloadBadge.layer.zPosition = 1
        libraryButton.layer?.addSublayer(downloadBadge.layer)
        setAccessibilityIdentifier("sidebarFooter")
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Library and Sessions")
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        observeDownloads()
        renderDownloads()
        observeLocalServers()
    }

    func stopObserving() { serversObservationStopped = true }

    /// The servers glyph shows while the monitor finds servers on this Mac.
    private func observeLocalServers() {
        guard !serversObservationStopped else { return }
        let monitor = LocalServersMonitor.shared
        let count = monitor.servers.count
        let hidden = !monitor.showsButton
        if serversButton.isHidden != hidden {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            serversButton.isHidden = hidden
            needsLayout = true
        }
        let label = count == 1 ? "Local Servers: 1 running" : "Local Servers: \(count) running"
        serversButton.toolTipTitle = label
        serversButton.setAccessibilityLabel(label)
        withObservationTracking { _ = monitor.servers } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeLocalServers() }
        }
    }

    @objc private func showServers(_ sender: NSButton) { onShowServers?(sender) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SidebarFooterView is created in code") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: ChromeTokens.Arc.footerHeight)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { layoutControls(); needsLayout = true }
    }

    override func setBoundsSize(_ newSize: NSSize) {
        let changed = bounds.size != newSize
        super.setBoundsSize(newSize)
        if changed { layoutControls(); needsLayout = true }
    }

    private func configure(_ button: NSButton, symbol: String, size: CGFloat, label: String,
                           identifier: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        button.contentTintColor = ChromeTokens.Arc.muted.dynamic
        button.target = self
        button.action = action
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.setAccessibilityIdentifier(identifier)
        button.setAccessibilityLabel(label)
        (button as? ChromeButton)?.zone = .column
        (button as? ChromeButton)?.toolTipTitle = label
        button.refusesFirstResponder = false
    }

    /// The Library glyph answers a download at once (`mac-download-feedback`): a pulse on each
    /// start, then the badge. A small file lands in milliseconds; with nothing to see, the owner
    /// clicked again (2026-12-10). One observation is always registered; a start or a new badge
    /// shows at once, progress alone at most ten times a second.
    private func observeDownloads() {
        let list = DownloadCoordinator.shared.list
        withObservationTracking {
            _ = (list.started, list.badge, list.fraction)
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.downloadsChanged() }
        }
    }

    private func downloadsChanged() {
        observeDownloads()
        let list = DownloadCoordinator.shared.list
        let wait = 0.1 - Date().timeIntervalSince(badgeUpdated)
        if list.started != seenStarts || list.badge != downloadBadge.shown || wait <= 0 {
            renderDownloads()
            return
        }
        guard !badgeUpdatePending else { return }
        badgeUpdatePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.badgeUpdatePending else { return }
            self.renderDownloads()
        }
    }

    private func renderDownloads() {
        badgeUpdatePending = false
        badgeUpdated = Date()
        let list = DownloadCoordinator.shared.list
        let starts = list.started
        let badge = list.badge
        // Search's values: up to 1.35 in 0.12 s, back in 0.18 s. Under Reduce Motion the glyph
        // stays still and the badge alone shows.
        if let seenStarts, starts != seenStarts { libraryButton.pulse(peak: 1.35, up: 0.12, down: 0.18) }
        seenStarts = starts
        downloadBadge.show(badge, fraction: list.fraction, live: Motion.animates(self) || Motion.crossFades(self))
        let active = list.activeCount
        let value = switch badge {
        case .running: active == 1 ? "1 active download" : "\(active) active downloads"
        case .done: "Download finished"
        case .none: ""
        }
        if libraryButton.accessibilityValue() as? String != value { libraryButton.setAccessibilityValue(value) }
    }

    /// A badge first shown off screen gets its turning arc and fades once the footer is in a window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { renderDownloads() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layoutControls()
    }

    private func layoutControls() {
        let limit = Self.visibleLimit(width: bounds.width, count: allSpaces.count, collapsed: false, servers: !serversButton.isHidden)
        if limit != visibleLimit || shownStart(limit: limit) != visibleStart { rebuild(limit: limit) }
        let side = Self.iconSide
        let centerY = bounds.midY
        libraryButton.frame = NSRect(x: ChromeTokens.Arc.footerGlyphCenterX - side / 2, y: centerY - side / 2, width: side, height: side)
        serversButton.frame = libraryButton.frame.offsetBy(dx: side + ChromeTokens.Arc.doorGap, dy: 0)
        createButton.frame = NSRect(x: bounds.width - ChromeTokens.Arc.footerGlyphCenterX - side / 2, y: centerY - side / 2, width: side, height: side)
        downloadBadge.place(in: libraryButton.bounds, inset: 5, flipped: libraryButton.isFlipped,
                            scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        downloadBadge.paint(ground: ChromeTokens.Arc.windowGround, muted: ChromeTokens.Arc.muted.dynamic,
                            ink: ChromeTokens.Arc.ink.dynamic, accent: .controlAccentColor, appearance: effectiveAppearance)
        let overflow = overflowButton.superview != nil
        let width = CGFloat(spaceButtons.count) * ChromeTokens.Arc.dotPitch + (overflow ? side : 0)
        let region = Self.spaceRegion(width: bounds.width, servers: !serversButton.isHidden)
        var x = region.lowerBound + (region.upperBound - region.lowerBound - width) / 2
        for button in spaceButtons {
            button.frame = NSRect(x: x, y: centerY - ChromeTokens.Arc.dotHit.height / 2,
                                  width: ChromeTokens.Arc.dotHit.width, height: ChromeTokens.Arc.dotHit.height)
            x += ChromeTokens.Arc.dotPitch
        }
        if overflow {
            overflowButton.frame = NSRect(x: x, y: centerY - side / 2, width: side, height: side)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        needsLayout = true
    }

    func apply(spaces: [SidebarModel.SpaceButton], collapsed: Bool, allowsCreate: Bool = true, libraryActive: Bool = false) {
        self.libraryActive = libraryActive
        allSpaces = allowsCreate ? spaces : []
        libraryButton.marksSelected = libraryActive
        libraryButton.setAccessibilitySelected(libraryActive)
        libraryButton.contentTintColor = libraryActive ? ChromeTokens.Arc.ink.dynamic : ChromeTokens.Arc.muted.dynamic
        createButton.isHidden = !allowsCreate
        let limit = Self.visibleLimit(width: bounds.width, count: allSpaces.count, collapsed: false, servers: !serversButton.isHidden)
        let start = shownStart(limit: limit)
        let visible = Array(allSpaces.dropFirst(start).prefix(limit))
        if visible.map(\.id) != spaceButtons.map(\.space) || (allSpaces.count > limit) != (overflowButton.superview != nil) {
            rebuild(limit: limit)
        } else {
            visibleLimit = limit
            visibleStart = start
            for (button, space) in zip(spaceButtons, visible) { update(button, space: space) }
        }
        needsLayout = true
        needsDisplay = true
    }

    static func visibleLimit(width: CGFloat, count: Int, collapsed: Bool, servers: Bool = false) -> Int {
        guard count > 0 else { return 0 }
        let region = spaceRegion(width: width, servers: servers)
        let available = region.upperBound - region.lowerBound
        if CGFloat(count) * ChromeTokens.Arc.dotPitch <= available { return count }
        return min(count, max(0, Int(floor((available - iconSide) / ChromeTokens.Arc.dotPitch))))
    }

    /// Where the strip starts while it overflows: it moves only as far as it must to keep the
    /// current session in it, as a page control's dots do.
    static func windowStart(previous: Int, current: Int?, limit: Int, count: Int) -> Int {
        guard limit > 0, limit < count else { return 0 }
        var start = min(max(0, previous), count - limit)
        if let current {
            if current < start { start = current }
            if current >= start + limit { start = current - limit + 1 }
        }
        return start
    }

    private func shownStart(limit: Int) -> Int {
        Self.windowStart(previous: visibleStart, current: allSpaces.firstIndex(where: \.isCurrent),
                         limit: limit, count: allSpaces.count)
    }

    private static func spaceRegion(width: CGFloat, servers: Bool) -> ClosedRange<CGFloat> {
        let width = width.isFinite ? max(0, width) : 0
        // Keep one dot pitch clear of each glyph's hit area, symmetrically.
        // Room for Library (and the servers glyph beside it), mirrored on the "+" side.
        let inset = ChromeTokens.Arc.footerGlyphCenterX + iconSide / 2 + ChromeTokens.Arc.dotPitch
            + (servers ? ChromeTokens.Arc.doorGap + iconSide : 0)
        let leading = min(inset, width / 2)
        return leading...max(leading, width - inset)
    }

    private func rebuild(limit: Int) {
        spaceButtons.forEach { $0.removeFromSuperview() }
        spaceButtons = []
        overflowButton.removeFromSuperview()
        visibleLimit = limit
        let start = shownStart(limit: limit)
        // The run moved: the dots change places together, not in a jump.
        if start != visibleStart, window != nil {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        visibleStart = start
        for space in allSpaces.dropFirst(visibleStart).prefix(limit) {
            let button = SpaceSwitchButton(space: space.id, current: space.isCurrent && !libraryActive)
            update(button, space: space)
            button.menuProvider = { [weak self] in self?.profilesMenu() }
            button.onPress = { [weak self] in self?.onShowSpace?($0) }
            button.onHover = { [weak self] in self?.onHoverSpace?($0) }
            button.onDrop = { [weak self] in self?.onDropTab?($0, $1) }
            button.owningSpace = { [weak self] in self?.owningSpace?($0) }
            button.identifier = NSUserInterfaceItemIdentifier("space.\(space.name)")
            spaceButtons.append(button)
            addSubview(button)
        }
        if allSpaces.count > limit { addSubview(overflowButton) }
    }

    private func update(_ button: SpaceSwitchButton, space: SidebarModel.SpaceButton) {
        button.current = space.isCurrent && !libraryActive
        button.tint = SpaceTint.color(named: space.colorName)
        button.toolTip = space.name
        button.setAccessibilityLabel(space.name)
        button.setAccessibilityRole(.radioButton)
        button.setAccessibilitySelected(button.current)
        button.identifier = NSUserInterfaceItemIdentifier("space.\(space.name)")
    }

    private func profilesMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = NSMenuItem(title: "Profiles…", action: #selector(showProfiles(_:)), keyEquivalent: "")
        item.target = self
        item.identifier = NSUserInterfaceItemIdentifier("footer.profiles")
        menu.addItem(item)
        return menu
    }

    @objc private func toggleLibrary(_ sender: Any?) { onToggleLibrary?() }
    @objc private func showProfiles(_ sender: Any?) {
        NSApp.sendAction(#selector(AppDelegate.showProfiles(_:)), to: nil, from: sender)
    }

    @objc private func showOverflow(_ sender: NSButton) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // Every session, not only the hidden ones: the strip's dots carry no names, so this is
        // the one place in the bar that says which session is which.
        for space in allSpaces {
            let item = NSMenuItem(title: space.name, action: #selector(overflowSelect(_:)), keyEquivalent: "")
            item.target = self
            item.state = space.isCurrent && !libraryActive ? .on : .off
            item.image = Self.dotImage(SpaceTint.color(named: space.colorName))
            item.representedObject = SpaceMenuToken(space.id)
            item.identifier = NSUserInterfaceItemIdentifier("space.overflow.\(space.name)")
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if let profiles = profilesMenu().items.first {
            profiles.menu = nil
            menu.addItem(profiles)
        }
        popUpAbove(menu, sender)
    }

    /// The footer is the window's bottom edge, and often the screen's: a menu opened downward
    /// from it is cut to a few rows with a scroll arrow. It
    /// opens upward, its bottom edge on the button's top.
    private func popUpAbove(_ menu: NSMenu, _ sender: NSView) {
        let rise = menu.size.height + 4
        let top = sender.isFlipped ? -rise : sender.bounds.height + rise
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: top), in: sender)
    }

    private static func dotImage(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    @objc private func overflowSelect(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? SpaceMenuToken else { return }
        onShowSpace?(token.space)
    }

    @objc private func createSpace(_ sender: NSButton) {
        popUpAbove(makeCreateMenu(), sender)
    }

    func makeCreateMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, action, command, enabled) in [
            ("New Tab", #selector(newTab(_:)), #selector(AppDelegate.makeNewTab(_:)), true),
            ("New Split View", #selector(newSplit(_:)), #selector(BrowserWindowController.newSplit(_:)), canNewSplit?() == true),
            ("New Folder", #selector(newFolder(_:)), #selector(BrowserWindowController.newFolderFromMenu(_:)), canNewFolder?() == true),
            ("New Session", #selector(newSpace(_:)), #selector(AppDelegate.makeNewSpace(_:)), true)
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            // The menu shows the key the main menu's same command has (New Tab ⌘T, New Session ⌃⌘N).
            if let main = MenuShortcut.item(action: command) {
                item.keyEquivalent = main.keyEquivalent
                item.keyEquivalentModifierMask = main.keyEquivalentModifierMask
            }
            menu.addItem(item)
        }
        return menu
    }
    @objc private func newTab(_ sender: Any?) { onNewTab?() }
    @objc private func newSplit(_ sender: Any?) { onNewSplit?() }
    @objc private func newFolder(_ sender: Any?) { onNewFolder?() }
    @objc private func newSpace(_ sender: Any?) { onNewSpace?() }
}

/// Footer space icon. A real button: keyboard focus, Space, Return, and the press action.
/// A click on the current space does nothing. A tab drag hovers for half a second, then drops.
/// Dropping onto the space that already owns the tab shakes instead of staying silent.
final class SpaceSwitchButton: NSButton {
    let space: SpaceKey
    var current: Bool {
        didSet {
            guard current != oldValue else { return }
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            needsDisplay = true
        }
    }
    var tint: NSColor = .systemBlue { didSet { contentTintColor = tint; needsDisplay = true } }
    var onPress: ((SpaceKey) -> Void)?
    var onHover: ((SpaceKey) -> Void)?
    var onDrop: ((SpaceKey, UUID) -> Void)?
    var owningSpace: ((UUID) -> SpaceKey?)?
    var menuProvider: (() -> NSMenu?)?
    private var hoverTask: Task<Void, Never>?

    init(space: SpaceKey, current: Bool) {
        self.space = space
        self.current = current
        super.init(frame: .zero)
        wantsLayer = true
        isBordered = false
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        target = self
        action = #selector(press(_:))
        refusesFirstResponder = false
        focusRingType = .default
        registerForDraggedTypes([TabDrag.pasteboardType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SpaceSwitchButton is created in code")
    }

    override var isOpaque: Bool { false }

    private var hovering = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let diameter = current ? ChromeTokens.Arc.dotCurrent : ChromeTokens.Arc.dotOther
        let dot = NSRect(
            x: (bounds.width - diameter) / 2,
            y: (bounds.height - diameter) / 2,
            width: diameter,
            height: diameter
        )
        let path = NSBezierPath(ovalIn: dot)
        (current ? tint : ChromeTokens.Arc.dot(current: hovering || isHighlighted, dark: SidebarAppearance.isDark)).setFill()
        path.fill()
    }

    @objc private func press(_ sender: Any?) {
        guard !current else { return }
        onPress?(space)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        scheduleHover()
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        hoverTask?.cancel()
        hoverTask = nil
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { .move }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        hoverTask?.cancel()
        hoverTask = nil
        guard let raw = sender.draggingPasteboard.string(forType: TabDrag.pasteboardType),
              let id = UUID(uuidString: raw) else { return false }
        if owningSpace?(id) == space {
            shake()
            return true
        }
        onDrop?(space, id)
        return true
    }

    private func shake() {
        guard Motion.animates(self), let layer else { return }
        let from = Motion.current(layer, "transform.translation.x")
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [from, from - 5, from + 5, from - 3, from + 3, 0]
        animation.duration = Motion.chrome.duration
        animation.timingFunction = Motion.curve
        animation.preferredFrameRateRange = Motion.frameRate
        animation.isRemovedOnCompletion = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(0, forKeyPath: "transform.translation.x")
        layer.add(animation, forKey: "sameSpace")
        CATransaction.commit()
    }

    private func scheduleHover() {
        guard !current else { return }
        hoverTask?.cancel()
        let key = space
        hoverTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self.onHover?(key)
        }
    }
}
