// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import ObjectiveC

/// A real click or key in one window. WebKit reports `element.click()` as `.linkActivated`,
/// so a main-frame link download is trusted only when this window saw a qualifying event
/// within the last second.
enum DownloadUserGesture {
    static let recentInterval: TimeInterval = 1

    private static let lock = NSLock()
    private static var installed = false
    private static var monitor: Any?
    private static var stamps: [ObjectIdentifier: TimeInterval] = [:]

    /// Local monitor for events `NSApp` delivers, plus `NSWindow.sendEvent` for a click
    /// handed straight to the window. Both record the window that received the event.
    static func install() {
        lock.lock()
        let already = installed
        installed = true
        lock.unlock()
        guard !already else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .keyDown]
        ) { event in
            note(event, deliveredTo: event.window)
            return event
        }
        swizzleSendEvent()
    }

    static func isRecent(in window: NSWindow?) -> Bool {
        stamp(in: window) != nil
    }

    /// The window's current gesture time, if it is still inside `recentInterval`.
    /// Does not consume the stamp: a download and one new tab can both see it.
    static func stamp(in window: NSWindow?) -> TimeInterval? {
        guard let window else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let stamp = stamps[ObjectIdentifier(window)]
        lock.unlock()
        guard let stamp, now - stamp <= recentInterval else { return nil }
        return stamp
    }

    /// `leftMouseDown`, `leftMouseUp`, or Return/Space `keyDown` delivered to `window`.
    static func note(_ event: NSEvent, deliveredTo window: NSWindow?) {
        guard let window, qualifies(event) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let key = ObjectIdentifier(window)
        lock.lock()
        stamps[key] = now
        stamps = stamps.filter { now - $0.value <= recentInterval }
        lock.unlock()
    }

    private static func qualifies(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            return true
        case .keyDown:
            if event.keyCode == 36 || event.keyCode == 49 { return true }
            let characters = event.charactersIgnoringModifiers ?? ""
            return characters == "\r" || characters == " "
        default:
            return false
        }
    }

    /// Records the window `sendEvent` was called on, then runs the original implementation.
    private static func swizzleSendEvent() {
        let cls: AnyClass = NSWindow.self
        let selector = #selector(NSWindow.sendEvent(_:))
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        let original = method_getImplementation(method)
        let block: @convention(block) (NSWindow, NSEvent) -> Void = { window, event in
            note(event, deliveredTo: window)
            let function = unsafeBitCast(
                original,
                to: (@convention(c) (AnyObject, Selector, NSEvent) -> Void).self
            )
            function(window, selector, event)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}
