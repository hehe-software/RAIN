// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Option-clicks in one window. The monitor sees events `NSApp` delivers.
/// Tests call `handle(_:)` with synthetic events; `sendEvent` does not reach a local monitor.
@MainActor
final class LinkClickMonitor {
    private weak var window: NSWindow?
    var suspended = false { didSet { if suspended { noteUnrelated() } } }
    /// True while the page is drawn away from its model frame (a sidebar fold in flight):
    /// a press then starts nothing, since hit detection would read the wrong place.
    var isGated: (() -> Bool)?
    private var monitor: Any?
    private var gesture: Gesture?
    /// Keep the last armed view until superseding input retires its pending gesture.
    private weak var armedWebView: RainWebView?

    private struct Gesture {
        var webView: RainWebView
        var origin: NSPoint
    }

    init(window: NSWindow) {
        self.window = window
    }

    func start() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel,
        ]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handle(event) ?? event
            }
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        gesture = nil
        armedWebView = nil
    }

    /// Option alone, left button, on a page web view. The event is never consumed:
    /// WebKit still starts its download navigation, and the policy decision cancels that one.
    @discardableResult
    func handle(_ event: NSEvent) -> NSEvent? {
        guard !suspended else { return event }
        guard let window, event.window === window || event.windowNumber == window.windowNumber else { return event }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type), isGated?() == true {
            noteUnrelated()
            return event
        }
        switch event.type {
        case .leftMouseDown:
            if event.modifierFlags.contains(.control) {
                beginMenu(event)
            } else {
                begin(event)
            }
        case .leftMouseUp:
            end(event)
        case .rightMouseDown:
            beginMenu(event)
        case .keyDown where Self.isKeyboardMenuTrigger(event):
            beginMenu(event)
        default:
            noteUnrelated()
        }
        return event
    }

    /// The context-menu event starts the gesture before WebKit delivers it, so a record
    /// from an earlier click is already gone when the page posts this one.
    private func beginMenu(_ event: NSEvent) {
        gesture = nil
        let hit = event.type == .keyDown
            ? focusedWebView()
            : webView(at: event.locationInWindow)
        let previous = armedWebView
        armedWebView = hit
        if let previous, previous !== hit {
            previous.noteUnrelatedInput()
        }
        guard let hit else {
            previous?.noteUnrelatedInput()
            return
        }
        hit.beginContextMenuGesture(event)
    }

    private func begin(_ event: NSEvent) {
        gesture = nil
        guard event.buttonNumber == 0, Self.isOptionOnly(event.modifierFlags),
              let webView = webView(at: event.locationInWindow) else {
            noteUnrelated()
            return
        }
        if let previous = armedWebView, previous !== webView {
            previous.noteUnrelatedInput()
        }
        armedWebView = webView
        webView.noteOptionMouseDown(event)
        gesture = Gesture(webView: webView, origin: event.locationInWindow)
    }

    private func noteUnrelated() {
        gesture = nil
        armedWebView?.noteUnrelatedInput()
        armedWebView = nil
    }

    private func end(_ event: NSEvent) {
        guard let gesture else { return }
        self.gesture = nil
        let distance = hypot(
            event.locationInWindow.x - gesture.origin.x,
            event.locationInWindow.y - gesture.origin.y
        )
        gesture.webView.noteOptionMouseUp(distance: distance)
    }

    private static func isKeyboardMenuTrigger(_ event: NSEvent) -> Bool {
        // AppKit function-key characters: F10 and the contextual-menu key.
        let characters = event.charactersIgnoringModifiers ?? ""
        return (characters == "\u{f70d}" && event.modifierFlags.contains(.shift))
            || characters == "\u{f735}"
    }

    private func focusedWebView() -> RainWebView? {
        var responder = window?.firstResponder
        while let current = responder {
            if let webView = current as? RainWebView { return webView }
            responder = current.nextResponder
        }
        return nil
    }

    private static func isOptionOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        let device = flags.intersection(.deviceIndependentFlagsMask)
        return device.contains(.option) && device.isDisjoint(with: [.shift, .command, .control])
    }

    private func webView(at windowPoint: NSPoint) -> RainWebView? {
        guard let content = window?.contentView else { return nil }
        let local = content.convert(windowPoint, from: nil)
        if let hit = content.hitTest(local) {
            var view: NSView? = hit
            while let current = view {
                if let webView = current as? RainWebView { return webView }
                view = current.superview
            }
        }
        return frontWebView(in: content, containing: windowPoint)
    }

    /// An empty web view may not hit-test its own bounds until it has painted.
    private func frontWebView(in root: NSView, containing windowPoint: NSPoint) -> RainWebView? {
        for subview in root.subviews.reversed() {
            if let found = frontWebView(in: subview, containing: windowPoint) { return found }
        }
        guard let webView = root as? RainWebView else { return nil }
        return webView.bounds.contains(webView.convert(windowPoint, from: nil)) ? webView : nil
    }
}
