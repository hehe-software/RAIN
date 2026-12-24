// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import WebKit
import QuartzCore

/// The window's controls outside the page (`mac-card-chrome` D3): back, forward and
/// reload/stop in the sidebar's top band, and the one address field the window raises
/// over the page. Actions and validation have one owner. There is no top line.
@MainActor
final class BrowserToolbarController: NSObject {
    let sidebarHeader = ChromeDragRow()
    /// The window's one address field; `AddressOverlayView` places it over the page.
    let addressView = ToolbarAddressView(frame: .zero)
    private weak var owner: BrowserWindowController?
    private var buttons: [NSButton] = []
    private var appearanceObserver: NSObjectProtocol?
    /// Back, forward and reload/stop in the sidebar's top band (`mac-card-chrome` D3).
    let backDoor: HistoryNavigationButton
    let forwardDoor: HistoryNavigationButton
    let reloadDoor = ChromeButton()
    private var doors: [NSButton] { [backDoor, forwardDoor, reloadDoor] }
    private var reloadShowsStop = false
    private weak var readerSession: BrowserSession?
    private var readerGeneration = 0
    private var readerObservation: ReaderObservationLifetime?
    private var readerButton: ChromeButton { addressView.readerButton }

    init(owner: BrowserWindowController) {
        self.owner = owner
        backDoor = HistoryNavigationButton(forward: false, session: { [weak owner] in owner?.session })
        forwardDoor = HistoryNavigationButton(forward: true, session: { [weak owner] in owner?.session })
        super.init()
        sidebarHeader.setAccessibilityIdentifier("sidebar.windowControls")
        sidebarHeader.wantsLayer = true
        sidebarHeader.setAccessibilityElement(true)
        sidebarHeader.setAccessibilityRole(.group)
        sidebarHeader.setAccessibilityLabel("Window Controls")
        addressView.allowsShields = { [weak owner] in
            owner?.validateUserInterfaceItem(NSMenuItem(title: "", action: #selector(BrowserWindowController.showShieldsForThisSite(_:)), keyEquivalent: "")) ?? false
        }
        let doorGlyph = ChromeTokens.Arc.doorGlyph
        configure(backDoor, glyphSize: doorGlyph, weight: .medium, symbol: "chevron.left", label: "Back", id: "toolbar.back",
                  target: owner, action: #selector(BrowserWindowController.goBack(_:)))
        configure(forwardDoor, glyphSize: doorGlyph, weight: .medium, symbol: "chevron.right", label: "Forward", id: "toolbar.forward",
                  target: owner, action: #selector(BrowserWindowController.goForward(_:)))
        configure(reloadDoor, glyphSize: doorGlyph, weight: .medium, symbol: "arrow.clockwise", label: "Reload", id: "toolbar.reload",
                  target: owner, action: #selector(BrowserWindowController.reloadOrStop(_:)))
        for door in doors {
            (door as? ChromeButton)?.zone = .column
            door.contentTintColor = ChromeTokens.Arc.muted.dynamic
            sidebarHeader.addSubview(door)
        }
        configure(readerButton, glyphSize: ChromeTokens.Arc.fieldGlyph, symbol: "doc.plaintext", label: "Show Reader",
                  id: "toolbar.reader", target: self, action: #selector(toggleReader(_:)))
        addressView.readerAvailable = { [weak owner] in
            guard let owner else { return false }
            return owner.session.readerAvailability.isReaderable || owner.session.readerAvailability.isShowing
        }
        sidebarHeader.onLayout = { [weak self] in
            self?.layoutDoors()
            self?.positionWindowButtons()
        }
        appearanceObserver = NotificationCenter.default.addObserver(forName: BrowserAppearanceSettings.didChange,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
    }
    deinit {
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
    }
    private func fadeContents(of button: NSButton) {
        guard Motion.animates(button) || Motion.crossFades(button) else { return }
        Motion.crossFadeContents(of: button, duration: Motion.crossFades(button) ? Motion.reduced : Motion.crossFade)
    }
    private func configure(_ button: NSButton, glyphSize: CGFloat, weight: NSFont.Weight = .regular,
                           symbol: String, label: String, id: String, target: AnyObject?, action: Selector) {
        button.image = ChromeButton.symbol(symbol, label: label, pointSize: glyphSize, weight: weight)
        button.wantsLayer = true
        button.target = target
        button.action = action
        button.isBordered = false
        button.imagePosition = .imageOnly
        if let chrome = button as? ChromeButton {
            chrome.toolTipTitle = label
            chrome.shortcutAction = action
        } else {
            button.toolTip = label
        }
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(id)
        buttons.append(button)
    }
    private func observeReader(_ session: BrowserSession, generation: Int) {
        guard readerGeneration == generation, readerSession === session,
              owner?.session === session else { return }
        let observation = ReaderObservationLifetime()
        readerObservation = observation
        withObservationTracking {
            _ = observation.isActive
            _ = session.readerAvailability
        } onChange: { [weak self, weak session] in
            // Both dependencies change on the main actor. Invalidating the
            // lifetime removes this registration from the previous session too.
            MainActor.assumeIsolated {
                guard let self, let session, self.readerGeneration == generation,
                      self.readerSession === session, self.owner?.session === session else { return }
                DispatchQueue.main.async { [weak self, weak session] in
                    guard let self, let session, self.readerGeneration == generation,
                          self.readerSession === session, self.owner?.session === session else { return }
                    self.observeReader(session, generation: generation)
                    self.refresh()
                }
            }
        }
    }
    private func invalidateReaderObservation() {
        readerGeneration += 1
        readerObservation?.isActive = false
        readerObservation = nil
    }
    @objc private func toggleReader(_ sender: Any?) {
        // Reader opens over the page, never under the field's cover.
        if owner?.addressPresentation.isRestingOnNewTab != true { addressView.endEditing() }
        guard let owner, owner.canInteract?() != false else { return }
        let session = owner.session
        if session.readerAvailability.isShowing { session.hideReader() }
        else if session.readerAvailability.isReaderable { session.showReader() }
    }
    /// The doors sit right of the lights (Search's `Side.swift` top band): from the column's
    /// padding plus `doorsLead`, giving way in a narrow column down to `doorsMinLead`, just
    /// clear of the zoom button. Doors that still don't fit are hidden from the reload end.
    /// In full screen AppKit takes the lights away and the doors move up to the padding.
    func layoutDoors() {
        guard let owner else { return }
        let bounds = sidebarHeader.bounds
        let padding = ChromeTokens.Arc.columnPadding
        let side = ChromeTokens.Arc.door
        let pitch = side + ChromeTokens.Arc.doorGap
        let span = 3 * side + 2 * ChromeTokens.Arc.doorGap
        let lead = owner.appKitOwnsWindowButtons ? 0
            : max(ChromeTokens.Arc.doorsMinLead, min(ChromeTokens.Arc.doorsLead, bounds.width - 2 * padding - span))
        for (index, door) in doors.enumerated() {
            let x = padding + lead + CGFloat(index) * pitch
            let frame = NSRect(x: x, y: bounds.maxY - ChromeTokens.Arc.bandLightsCenterY - side / 2, width: side, height: side)
            let fits = frame.maxX <= bounds.width - padding
            if door.isHidden == fits { door.isHidden = !fits }
            if door.frame != frame { door.frame = frame }
        }
    }

    func shutdown() {
        invalidateReaderObservation()
        readerSession = nil
    }
    func refresh() {
        guard let owner else { return }
        if readerSession !== owner.session {
            invalidateReaderObservation()
            readerSession = owner.session
            observeReader(owner.session, generation: readerGeneration)
        }
        addressView.refresh()
        let loading = owner.session.showingPage && owner.session.isPageLoading
        if reloadShowsStop != loading {
            fadeContents(of: reloadDoor)
            reloadShowsStop = loading
        }
        let reloadLabel = loading ? "Stop" : "Reload"
        reloadDoor.image = ChromeButton.symbol(loading ? "xmark" : "arrow.clockwise", label: reloadLabel,
                                                      pointSize: ChromeTokens.Arc.doorGlyph, weight: .medium)
        // The door sends reload-or-stop; its tooltip names the menu command it does now.
        reloadDoor.setToolTip(title: loading ? "Stop" : "Reload Page",
                              shortcutAction: loading ? #selector(BrowserWindowController.stopLoading(_:))
                                  : #selector(BrowserWindowController.reloadPage(_:)))
        reloadDoor.setAccessibilityLabel(reloadLabel)
        for button in buttons where button !== readerButton {
            let item = NSMenuItem(title: "", action: button.action, keyEquivalent: "")
            let enabled = owner.validateUserInterfaceItem(item)
            if button.isEnabled != enabled { fadeContents(of: button) }
            button.isEnabled = enabled
        }
        // Unavailable doors dim and take no clicks (`isEnabled`), as Search's do.
        for door in doors {
            let alpha: CGFloat = door.isEnabled ? 1 : ChromeTokens.Arc.doorDisabledAlpha
            if door.alphaValue != alpha { door.alphaValue = alpha }
        }
        readerButton.isEnabled = owner.canInteract?() != false && !owner.session.readerAvailability.isPreparing
        let readerLabel = owner.session.readerAvailability.isShowing ? "Hide Reader" : "Show Reader"
        readerButton.toolTipTitle = readerLabel
        readerButton.setAccessibilityLabel(readerLabel)
        positionWindowButtons()
    }
    /// Lays the band and the window controls out at the current state's resting geometry.
    /// A fold calls this once at its start; its own springs move each control there.
    func positionWindowButtons() {
        guard let owner else { return }
        let headerHidden = owner.compactMode.state == .hidden
        if sidebarHeader.isHidden != headerHidden {
            Motion.crossFadeContents(of: sidebarHeader, duration: Motion.crossFades(sidebarHeader) ? Motion.reduced : Motion.crossFade)
        }
        sidebarHeader.isHidden = headerHidden
        // Full screen moves the doors to the column's padding (the lights leave with AppKit).
        layoutDoors()
        // The standard controls remain in AppKit's title bar; they ride the sidebar column.
        owner.positionTitlebarControls()
        let order = doors.filter { !$0.isHidden }
        for (left, right) in zip(order, order.dropFirst()) { left.nextKeyView = right }
    }
}

@Observable @MainActor
private final class ReaderObservationLifetime {
    var isActive = true
}

/// Empty chrome drags the window; the controls receive their own events. A double-click
/// does what the system setting asks of a title bar (zoom by default, minimize or nothing).
@MainActor
class ChromeDragRow: NSView {
    var onLayout: (() -> Void)?
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2 else { window?.performDrag(with: event); return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }
    override func layout() { super.layout(); onLayout?() }
}

/// The window frame around the page card (`mac-card-chrome` D1): it sits behind the card,
/// never around it, so only the frame itself counts as window chrome.
@MainActor
final class WindowFrameDragView: ChromeDragRow {}

/// AppKit sizes a top accessory to the full titlebar, over the top of the window's content:
/// the sidebar's band, the frame and the page card's top (`mac-card-chrome` D2). It keeps the
/// titlebar tall enough for the lights in the band and hands clicks to Rain's views under it.
@MainActor
final class TitlebarControlsView: ChromeDragRow {
    var onAppearanceChange: (() -> Void)?
    /// Views under the titlebar that take their own clicks besides window chrome: the page card.
    var forwardsClicks: ((NSView) -> Bool)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // AppKit stretches this accessory, and its clip view, across the whole titlebar. Returning
        // nil let that clip view take every click. Hand
        // the click to Rain's view underneath when it is window chrome (the band, its doors, the
        // frame) or the page card; anything else stays with AppKit, which drags and zooms.
        guard let superview, let content = window?.contentView, let frame = content.superview else { return nil }
        let target = content.hitTest(frame.convert(superview.convert(point, to: nil), from: nil))
        guard let target else { return nil }
        if forwardsClicks?(target) == true { return target }
        var view: NSView? = target
        while let current = view {
            if current is ChromeDragRow, current !== self { return target }
            view = current.superview
        }
        return nil
    }
}

/// A normal toolbar click navigates once; secondary click and a held press show history.
@MainActor
final class HistoryNavigationButton: ChromeButton {
    private let forward: Bool
    private let session: () -> BrowserSession?

    init(forward: Bool, session: @escaping () -> BrowserSession?) {
        self.forward = forward
        self.session = session
        super.init(frame: .zero)
        let press = NSPressGestureRecognizer(target: self, action: #selector(showHistory(_:)))
        press.minimumPressDuration = 0.5
        press.delaysPrimaryMouseButtonEvents = true
        addGestureRecognizer(press)
    }

    required init?(coder: NSCoder) { nil }

    func historyMenu() -> NSMenu {
        let menu = NSMenu(title: forward ? "Forward" : "Back")
        menu.autoenablesItems = false
        let entries = forward ? session()?.forwardHistory : session()?.backHistory
        for entry in entries ?? [] {
            let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let item = NSMenuItem(title: title.isEmpty ? (entry.url.host ?? entry.url.absoluteString) : title,
                                  action: #selector(selectHistory(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry
            menu.addItem(item)
        }
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? { historyMenu() }

    /// The list hangs under the button, so the pointer that held it isn't over an entry and
    /// releasing without moving leaves the list open (on screen 2026-11-18 it popped with
    /// the first entry under the pointer and the release chose it).
    @objc private func showHistory(_ press: NSPressGestureRecognizer) {
        guard press.state == .began else { return }
        historyMenu().popUp(positioning: nil, at: historyMenuOrigin, in: self)
    }

    /// The menu's top-left corner: the button's bottom-left, a little below it.
    var historyMenuOrigin: NSPoint {
        NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY + 4 : bounds.minY - 4)
    }

    @objc private func selectHistory(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? WKBackForwardListItem else { return }
        session()?.go(to: item)
    }
}
