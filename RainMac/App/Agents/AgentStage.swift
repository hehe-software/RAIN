// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Where an agent's page waits while it is clicked and typed into (mac-agent-bridge D13): a
/// window that is never ordered in, never key or main, and never under the mouse. Native
/// events sent straight to a web view in it arrive as trusted input without activating Rain.
///
/// Test tabs (D30) live in a second window that renders: 2×2 points at 1 % opacity in the
/// corner of the menu-bar screen, above every other window and transparent to the mouse,
/// holding pages laid out at full size. WebKit counts its pages as visible, so animation
/// frames, transitions and timers run as on screen, and nobody can see or touch it.
@MainActor
final class AgentStage {
    static let shared = AgentStage()

    private final class StageWindow: NSWindow {
        /// Only the stage itself orders the rendering window in.
        var ordersIn = false
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        /// An unhandled key ends here, silently: no beep from a window nobody sees.
        override func noResponder(for eventSelector: Selector) {}
        // Nothing, WebKit's own focus handling included, can order it in or make it key.
        override func orderFront(_ sender: Any?) {}
        override func orderFrontRegardless() {}
        override func makeKeyAndOrderFront(_ sender: Any?) {}
        override func makeKey() {}
        override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
            if place == .out || ordersIn { super.order(place, relativeTo: otherWin) }
        }
    }

    /// Swallows keys and clicks the page didn't handle, so nothing climbs to the app.
    private final class StageView: NSView {
        override func keyDown(with event: NSEvent) {}
        override func keyUp(with event: NSEvent) {}
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {}
        override func doCommand(by selector: Selector) {}
    }

    private(set) lazy var window: NSWindow = {
        let window = StageWindow(
            contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: BrowserWorkspace.agentViewport),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.ignoresCycle, .transient, .stationary]
        window.animationBehavior = .none
        window.hasShadow = false
        window.isRestorable = false
        window.contentView = StageView(frame: NSRect(origin: .zero, size: BrowserWorkspace.agentViewport))
        window.setAccessibilityElement(false)
        dropUnhandledEvents(of: window)
        return window
    }()

    /// The rendering window for test tabs (D30): made on first use, ordered in only while
    /// it holds a page.
    private var renderingWindow: StageWindow?
    static let renderingSize = NSSize(width: 2, height: 2)

    private func makeRenderingWindow() -> StageWindow {
        if let renderingWindow { return renderingWindow }
        let window = StageWindow(contentRect: NSRect(origin: Self.renderingOrigin(), size: Self.renderingSize),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.alphaValue = 0.01
        // Rain hidden with ⌘H or another app in front: the 2 points stay, so tests run on.
        window.canHide = false
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary, .stationary]
        window.animationBehavior = .none
        window.hasShadow = false
        window.isRestorable = false
        window.sharingType = .none
        window.contentView = StageView(frame: NSRect(origin: .zero, size: Self.renderingSize))
        window.setAccessibilityElement(false)
        dropUnhandledEvents(of: window)
        screensObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated { window?.setFrameOrigin(Self.renderingOrigin()) }
        }
        renderingWindow = window
        return window
    }

    /// The bottom-left corner of the screen with the menu bar.
    private static func renderingOrigin() -> NSPoint {
        NSScreen.screens.first?.frame.origin ?? .zero
    }

    private var monitors: [Any] = []
    private var screensObserver: NSObjectProtocol?

    /// A key or click WebKit hands back to the app (an unhandled one) is dropped here,
    /// whatever window is key: only the stage's own events carry its window number.
    private func dropUnhandledEvents(of window: NSWindow) {
        let number = window.windowNumber
        guard number > 0, let monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .mouseMoved, .flagsChanged],
            handler: { event in event.windowNumber == number ? nil : event }
        ) else { return }
        monitors.append(monitor)
    }

    /// Either stage window: an agent's page there is on nobody's screen.
    func isStage(_ candidate: NSWindow?) -> Bool {
        guard let candidate else { return false }
        return candidate === window || candidate === renderingWindow
    }

    /// Whether `view` is in the rendering window, where its page animates.
    func renders(_ view: WKWebView) -> Bool {
        renderingWindow != nil && view.window === renderingWindow
    }

    /// How long the rendering window stays in after the last call that used it.
    var litLinger: TimeInterval = 30
    private var darkening: DispatchWorkItem?

    /// Puts a test tab's page in the rendering window at `size` (CSS pixels at zoom 1), its
    /// top left at the window's, and lights the window. A view another window holds is
    /// never taken.
    @discardableResult
    func render(_ view: WKWebView, size: NSSize, for connection: UInt64) -> Bool {
        let window = makeRenderingWindow()
        guard let content = window.contentView else { return false }
        if view.window !== window {
            guard view.superview == nil || isStage(view.window) else { return false }
            view.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = true
            view.autoresizingMask = []
            content.addSubview(view)
        }
        let frame = NSRect(x: 0, y: Self.renderingSize.height - size.height, width: size.width, height: size.height)
        if view.frame != frame { view.frame = frame }
        parked[ObjectIdentifier(view)] = Parked(view: view, connection: connection)
        light()
        return true
    }

    /// Orders the rendering window in, so its pages animate, until `litLinger` after the
    /// last call: a test page's own animation runs only while a test does.
    func light() {
        guard let window = renderingWindow, window.contentView?.subviews.isEmpty == false else { return }
        if !window.isVisible {
            window.setFrameOrigin(Self.renderingOrigin())
            // Ordered in by level, not by `orderFrontRegardless`: nothing about it asks to
            // be front, and its level already puts its 2 points above every other window.
            window.ordersIn = true
            window.order(.above, relativeTo: 0)
            window.ordersIn = false
        }
        darkening?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.darken() }
        darkening = work
        DispatchQueue.main.asyncAfter(deadline: .now() + litLinger, execute: work)
    }

    /// Orders the rendering window out: its pages stop animating until the next `light`.
    func darken() {
        darkening?.cancel()
        darkening = nil
        renderingWindow?.orderOut(nil)
    }

    /// Whether the rendering window is in and on a screen the window server shows.
    var isLit: Bool {
        guard let renderingWindow, renderingWindow.isVisible else { return false }
        return renderingWindow.occlusionState.contains(.visible)
    }

    /// The rendering window's frame, for the focus tripwire.
    var renderingFrame: NSRect? { renderingWindow?.frame }
    var renderingAlpha: CGFloat? { renderingWindow?.alphaValue }

    private func hideRenderingWindowIfEmpty() {
        guard let renderingWindow, renderingWindow.contentView?.subviews.isEmpty != false else { return }
        darken()
    }

    private final class Parked {
        weak var view: WKWebView?
        var connection: UInt64
        init(view: WKWebView, connection: UInt64) { self.view = view; self.connection = connection }
    }

    private var parked: [ObjectIdentifier: Parked] = [:]

    /// Parks `view` for an input action, only if no window holds it. True when it is in
    /// a stage window now (a test tab's page already is, in the rendering one).
    @discardableResult
    func park(_ view: WKWebView, for connection: UInt64) -> Bool {
        if isStage(view.window) {
            // The latest connection to use it is the one whose end lets it go.
            parked[ObjectIdentifier(view)]?.connection = connection
            return true
        }
        guard view.superview == nil, let content = window.contentView else { return false }
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = [.width, .height]
        view.frame = content.bounds
        content.addSubview(view)
        parked[ObjectIdentifier(view)] = Parked(view: view, connection: connection)
        return true
    }

    func holds(_ view: WKWebView) -> Bool { isStage(view.window) }

    /// A closed tab's page leaves at once.
    func unpark(_ view: WKWebView) {
        if isStage(view.window) { view.removeFromSuperview() }
        parked[ObjectIdentifier(view)] = nil
        hideRenderingWindowIfEmpty()
    }

    /// Lets go of every page parked for `connection` that is still here; a page a card
    /// took meanwhile stays where it is.
    func release(connection: UInt64) {
        for (key, entry) in parked where entry.connection == connection || entry.view == nil {
            if let view = entry.view, isStage(view.window) { view.removeFromSuperview() }
            parked[key] = nil
        }
        hideRenderingWindowIfEmpty()
    }

    var parkedCount: Int { parked.values.filter { isStage($0.view?.window) }.count }
}

/// Native input sent straight to a web view (mac-agent-bridge D15): never through `NSApp`,
/// the system event queue or the pointer.
@MainActor
enum AgentInput {
    struct Key {
        let code: UInt16
        let characters: String
        var flags: NSEvent.ModifierFlags = []
    }

    /// The keys `press` allows, by name; one printable character is also allowed.
    static let named: [String: Key] = {
        func scalar(_ value: Int) -> String { String(UnicodeScalar(UInt16(value)).map(Character.init) ?? " ") }
        return [
            "Enter": Key(code: 36, characters: "\r"),
            "Return": Key(code: 36, characters: "\r"),
            "Tab": Key(code: 48, characters: "\t"),
            "Space": Key(code: 49, characters: " "),
            "Backspace": Key(code: 51, characters: "\u{7f}"),
            "Escape": Key(code: 53, characters: "\u{1b}"),
            "Delete": Key(code: 117, characters: scalar(NSDeleteFunctionKey), flags: .function),
            "Home": Key(code: 115, characters: scalar(NSHomeFunctionKey), flags: .function),
            "End": Key(code: 119, characters: scalar(NSEndFunctionKey), flags: .function),
            "PageUp": Key(code: 116, characters: scalar(NSPageUpFunctionKey), flags: .function),
            "PageDown": Key(code: 121, characters: scalar(NSPageDownFunctionKey), flags: .function),
            "ArrowLeft": Key(code: 123, characters: scalar(NSLeftArrowFunctionKey), flags: [.function, .numericPad]),
            "ArrowRight": Key(code: 124, characters: scalar(NSRightArrowFunctionKey), flags: [.function, .numericPad]),
            "ArrowDown": Key(code: 125, characters: scalar(NSDownArrowFunctionKey), flags: [.function, .numericPad]),
            "ArrowUp": Key(code: 126, characters: scalar(NSUpArrowFunctionKey), flags: [.function, .numericPad]),
        ]
    }()

    private static let letterCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40,
        "n": 45, "m": 46,
    ]

    static func key(_ name: String) -> Key? {
        if let key = named[name] { return key }
        guard name.count == 1, let character = name.first, !character.isNewline,
              character.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return Key(code: letterCodes[Character(character.lowercased())] ?? 0, characters: name)
    }

    /// A left click at `point` (CSS pixels from the page's top left).
    /// Every event goes only to a page in the stage: never one a card took meanwhile.
    static func click(_ view: WKWebView, at point: CGPoint, count: Int = 1) -> Bool {
        guard let window = view.window, AgentStage.shared.holds(view) else { return false }
        let scale = view.pageZoom * view.magnification
        let local = NSPoint(x: point.x * scale, y: view.isFlipped ? point.y * scale : view.bounds.height - point.y * scale)
        let location = view.convert(local, to: nil)
        for click in 1...max(1, min(count, 2)) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: click,
                    pressure: type == .leftMouseDown ? 1 : 0
                ) else { return false }
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        return true
    }

    static func press(_ view: WKWebView, _ key: Key) -> Bool {
        guard let window = view.window, AgentStage.shared.holds(view) else { return false }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: key.flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: key.characters,
                charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.code
            ) else { return false }
            if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
        }
        return true
    }

    /// Text as the keyboard would insert it: trusted `beforeinput` and `input` events. A
    /// newline is a Return key, as typing one would be.
    @discardableResult
    static func type(_ view: WKWebView, _ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            guard AgentStage.shared.holds(view) else { return false }
            if !line.isEmpty { view.insertText(line) }
            if index < lines.count - 1, let enter = named["Enter"], !press(view, enter) { return false }
        }
        return true
    }
}
