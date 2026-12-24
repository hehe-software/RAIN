// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Compact mode's window input: pointer and menu monitors feeding the pure
/// `CompactModeController`. Presentation belongs to `SidebarFoldHost`; this type
/// never moves or reparents the sidebar.
@MainActor
final class CompactModeInput {
    let mode: CompactModeController
    private weak var window: NSWindow?
    private let sidebar: SidebarViewController
    private(set) var mouseMonitor: Any?
    private(set) var globalMonitor: Any?
    private var menuObservers: [NSObjectProtocol] = []
    private var heldMenus: Set<ObjectIdentifier> = []
    private var previousAcceptsMouseMoved = false
    /// The left button went down on the page, not the sidebar: its drag is a selection.
    private var dragBeganOnPage = false
    var pointerMonitoringSuspended = false
    /// The sidebar's width as the window shows it (clamped by the caller).
    var sidebarWidth: () -> CGFloat = { SidebarWidthPolicy.defaultExpanded }
    /// True while the sidebar's panel is on screen.
    var isSidebarVisible: () -> Bool = { false }
    var side: CompactModeController.SidebarSide = .leading

    init(window: NSWindow, sidebar: SidebarViewController, clock: any CompactClock) {
        self.window = window
        self.sidebar = sidebar
        mode = CompactModeController(clock: clock)
    }

    var width: CGFloat { sidebarWidth() }

    /// The window's content in screen space: the edge is measured against the
    /// whole content view (it reaches under the titlebar, `mac-card-chrome` D5).
    var contentScreenFrame: NSRect {
        guard let window, let root = window.contentView else { return .zero }
        return window.convertToScreen(root.convert(root.bounds, to: nil))
    }

    /// The single entry point used by real events and the injected-clock flow.
    func pointerMoved(to point: NSPoint, pageDrag: Bool = false) {
        guard !pointerMonitoringSuspended else { return }
        mode.pointerMoved(to: point, windowFrame: contentScreenFrame, sidebarSide: side, sidebarWidth: width,
                          fullScreen: window?.styleMask.contains(.fullScreen) == true,
                          onScreen: NSScreen.screens.isEmpty || NSScreen.screens.contains { $0.visibleFrame.contains(point) },
                          pageDrag: pageDrag)
    }

    /// Notes where a left press began: a drag from the page holds the sidebar back.
    private func notePress(_ event: NSEvent) {
        guard event.window === window else { return }
        if event.type == .leftMouseUp { dragBeganOnPage = false; return }
        let inSidebar = isSidebarVisible()
            && sidebar.view.bounds.contains(sidebar.view.convert(event.locationInWindow, from: nil))
        dragBeganOnPage = !inSidebar
    }

    /// Monitors run only while the sidebar is hidden or peeking.
    func setMonitoring(_ active: Bool) {
        if active { installMonitors() } else { removeMonitors() }
    }

    private func installMonitors() {
        guard mouseMonitor == nil, let window else { return }
        previousAcceptsMouseMoved = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if event.type == .leftMouseDown || event.type == .leftMouseUp { self.notePress(event); return }
                if let window = self.window, window.isKeyWindow {
                    self.pointerMoved(to: event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation,
                                      pageDrag: event.type == .leftMouseDragged && self.dragBeganOnPage)
                }
            }
            return event
        }
        // Public, mouse-only global monitoring supplies outside-window slack;
        // it does not require keyboard monitoring or Accessibility permission.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.window?.isKeyWindow == true else { return }
                self.pointerMoved(to: NSEvent.mouseLocation,
                                  pageDrag: event.type == .leftMouseDragged && self.dragBeganOnPage)
            }
        }
        for (name, begin) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            menuObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let menu = note.object as? NSMenu else { return }
                    if begin {
                        guard let window = self.window, window.isKeyWindow, self.isSidebarVisible() else { return }
                        let mouseInside = self.sidebar.view.bounds.contains(self.sidebar.view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
                        let focusInside = (window.firstResponder as? NSView)?.isDescendant(of: self.sidebar.view) == true
                        guard !self.heldMenus.isEmpty || mouseInside || focusInside else { return }
                        self.menuTrackingChanged(menu, began: true, fromSidebar: true)
                    } else { self.menuTrackingChanged(menu, began: false, fromSidebar: false) }
                }
            })
        }
    }

    /// Also used by the flow test to synthesize menu tracking without opening a menu.
    func menuTrackingChanged(_ menu: NSMenu, began: Bool, fromSidebar: Bool) {
        let id = ObjectIdentifier(menu)
        if began {
            guard mode.state != .docked, fromSidebar || !heldMenus.isEmpty else { return }
            if heldMenus.insert(id).inserted { mode.holdBegan(.menu) }
        } else if heldMenus.remove(id) != nil { mode.holdEnded(.menu) }
    }

    private func removeMonitors() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if mouseMonitor != nil { window?.acceptsMouseMovedEvents = previousAcceptsMouseMoved }
        mouseMonitor = nil
        globalMonitor = nil
        dragBeganOnPage = false
        menuObservers.forEach { NotificationCenter.default.removeObserver($0) }
        menuObservers = []
        for _ in heldMenus { mode.holdEnded(.menu) }
        heldMenus = []
    }

    func shutdown() {
        mode.onStateChange = nil
        if mode.isCompact { mode.toggleCompact() }
        mode.setSidebarHidden(false)
        removeMonitors()
        sidebarWidth = { SidebarWidthPolicy.defaultExpanded }
        isSidebarVisible = { false }
    }
}
