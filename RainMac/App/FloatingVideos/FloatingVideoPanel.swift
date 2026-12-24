// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// A borderless, non-activating, always-on-top panel that holds one tab's live web view while
/// its video floats (mac-floating-videos D2). It shows on every desktop and over another
/// app's full-screen desktop, never takes Rain's menus away from the browser window, and
/// keeps the video's aspect ratio as it resizes.
final class FloatingVideoPanel: NSPanel {
    let container = FloatingVideoContainer()
    private let catcher = FloatingVideoCatcher()

    /// What the video does now, from the tab's media reports: for the menu's titles.
    var mediaState: (() -> (playing: Bool, muted: Bool)?)?
    var onTogglePlayback: (() -> Void)?
    var onToggleMute: (() -> Void)?
    var onReturn: (() -> Void)?
    var onClose: (() -> Void)?

    init(title: String, isPrivate: Bool) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: FloatingVideos.defaultWidth, height: 202),
                   styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        // ⌘H hides Rain's windows; a hidden panel would pause a muted video.
        canHide = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        tabbingMode = .disallowed
        isMovableByWindowBackground = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .utilityWindow
        minSize = NSSize(width: 160, height: 90)
        container.wantsLayer = true
        container.layer?.cornerRadius = ChromeTokens.Arc.cardRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        container.layer?.borderWidth = 0.5
        container.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        contentView = container
        catcher.frame = container.bounds
        catcher.autoresizingMask = [.width, .height]
        catcher.panel = self
        container.addSubview(catcher)
        let name = title.isEmpty || title == "Rain" ? "Floating video" : "Floating video: \(title)"
        setAccessibilityTitle(isPrivate ? "Private \(name.prefix(1).lowercased())\(name.dropFirst())" : name)
        initialFirstResponder = catcher
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// The page asking for focus (WebKit on `element.focus()`, a browser window's
    /// `focusPage`) would make the panel itself first responder and cost the catcher its keys.
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if responder is WKWebView || responder == nil || responder === self { return super.makeFirstResponder(catcher) }
        return super.makeFirstResponder(responder)
    }

    /// Hosts the web view under the catcher, which takes every click and key: the page never
    /// becomes first responder or receives a click while its video floats.
    func host(_ webView: WKWebView) {
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = container.bounds
        container.addSubview(webView, positioned: .below, relativeTo: catcher)
        makeFirstResponder(catcher)
    }

    func lockAspectRatio(to video: CGSize) {
        let size = FloatingVideos.size(for: video.width > 0 && video.height > 0 ? video : CGSize(width: 16, height: 9))
        contentAspectRatio = size
    }

    /// ⌘W closes the floating video, before the main menu would close a tab.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            onClose?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { onReturn?() }
}

/// The panel's content view. A tab's web view host never takes a view from it on its own
/// (`WebHostContainer.adopt`).
final class FloatingVideoContainer: NSView {}

/// A transparent view over the whole web view. A click plays or pauses, a drag moves the
/// panel, Space, M and Escape work while the panel is key, and the context menu holds the
/// rest. It never activates Rain on a click from another app.
final class FloatingVideoCatcher: NSView {
    weak var panel: FloatingVideoPanel?
    private var press: (event: NSEvent, dragged: Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Above the web view, so a file or link dropped on the panel never reaches the page
        // (it would navigate the tab away from its video).
        registerForDraggedTypes([.fileURL, .URL, .string, .html, .tiff, .png])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// Keys reach the panel while Rain is the active app; a click from another app leaves
    /// that app's keyboard focus alone.
    override var needsPanelToBecomeKey: Bool { NSApp.isActive }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func mouseDown(with event: NSEvent) {
        press = (event, false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, !press.dragged else { return }
        let start = press.event.locationInWindow, now = event.locationInWindow
        guard hypot(now.x - start.x, now.y - start.y) > 3 else { return }
        self.press = (press.event, true)
        window?.performDrag(with: press.event)
    }

    override func mouseUp(with event: NSEvent) {
        defer { press = nil }
        guard let press, !press.dragged else { return }
        panel?.onTogglePlayback?()
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty else { return super.keyDown(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case " ": panel?.onTogglePlayback?()
        case "m": panel?.onToggleMute?()
        default: super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Floating Video")
        let state = panel?.mediaState?()
        menu.addItem(withTitle: state?.playing == true ? "Pause" : "Play", action: #selector(togglePlayback), keyEquivalent: "").target = self
        menu.addItem(withTitle: state?.muted == true ? "Unmute" : "Mute", action: #selector(toggleMute), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Return Video to Tab", action: #selector(returnToTab), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Close Video", action: #selector(closeVideo), keyEquivalent: "").target = self
        return menu
    }

    @objc private func togglePlayback() { panel?.onTogglePlayback?() }
    @objc private func toggleMute() { panel?.onToggleMute?() }
    @objc private func returnToTab() { panel?.onReturn?() }
    @objc private func closeVideo() { panel?.onClose?() }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { panel?.accessibilityTitle() }
}
