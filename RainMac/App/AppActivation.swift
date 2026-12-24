// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
#if DEBUG
import ObjectiveC
import os
#endif

/// What `AppActivation.activate()` does. Production activates. The XCTest host does not,
/// so a hosted run never takes the menu bar or the keyboard.
enum AppActivationDecision: Equatable {
    case activate
    case suppress
}

/// Routes `NSApp.activate`. Release and a normal Debug launch call the same AppKit method
/// the call sites used to call. The XCTest host returns without activating.
enum AppActivation {
    /// Pure mapping. `false` is production and activates. `true` is the test host and does nothing.
    static func decision(isXCTestHost: Bool) -> AppActivationDecision {
        isXCTestHost ? .suppress : .activate
    }

    /// Applies a decision. `.activate` runs `activate`. `.suppress` does not.
    static func perform(_ decision: AppActivationDecision, activate: () -> Void) {
        if decision == .activate {
            activate()
        }
    }

    /// True while this process must not become frontmost.
    /// Before `app.run()`, XCTest may not be loaded yet, so the decision is
    /// `TestHostIsolation.isVerifiedHostLaunch` (an XCTest variable and an Xcode
    /// injection marker). After launch, that identity and `isXCTestHost` have to agree.
    /// A mismatch leaves any installed hooks in place and stops suppressing.
    static var isSuppressed: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let verified = TestHostIsolation.isVerifiedHostLaunch(environment)
        if launchSettled {
            return verified && TestHostIsolation.isXCTestHost
        }
        return verified
        #else
        return false
        #endif
    }

    /// Called from `applicationDidFinishLaunching`. Compares the pre-launch identity
    /// with the loaded XCTest class. Does not remove hooks.
    static func noteLaunchFinished() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let verified = TestHostIsolation.isVerifiedHostLaunch(environment)
        let loaded = TestHostIsolation.isXCTestHost
        if verified != loaded {
            identityLog.error(
                "Host identity disagreed after launch (verified=\(verified ? "true" : "false", privacy: .public), xctest=\(loaded ? "true" : "false", privacy: .public)). Hooks stay installed. New activations are not suppressed."
            )
        }
        launchSettled = true
        #endif
    }

    #if DEBUG
    private static let identityLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "TestHost")
    private static var launchSettled = false
    #endif

    static func activate() {
        perform(decision(isXCTestHost: isSuppressed)) {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// `makeKeyAndOrderFront` and `orderFrontRegardless` for app code.
/// Both activate or cover the user's windows. The test host only orders inside this app.
enum WindowOrdering {
    static func makeKeyAndOrderFront(_ window: NSWindow?, sender: Any? = nil) {
        guard let window else { return }
        #if DEBUG
        if AppActivation.isSuppressed {
            orderFrontWithoutActivating(window)
            return
        }
        #endif
        window.makeKeyAndOrderFront(sender)
    }

    /// Shows a window without making it key. Restore uses this so only the front window takes key.
    static func orderFront(_ window: NSWindow?) {
        guard let window else { return }
        #if DEBUG
        if AppActivation.isSuppressed {
            window.hidesOnDeactivate = false
            window.orderFront(nil)
            return
        }
        #endif
        window.orderFront(nil)
    }

    static func orderFrontRegardless(_ window: NSWindow?) {
        guard let window else { return }
        #if DEBUG
        if AppActivation.isSuppressed {
            orderFrontWithoutActivating(window)
            return
        }
        #endif
        window.orderFrontRegardless()
    }

    #if DEBUG
    /// `orderFront` shows the window inside this app. `makeKey()` is not called:
    /// on current macOS it activates an inactive app. Panels hide when the app
    /// resigns, so the test host keeps the window up without taking the keyboard.
    static func orderFrontWithoutActivating(_ window: NSWindow) {
        window.hidesOnDeactivate = false
        conceal(window)
        window.orderFront(nil)
        TestHostKeyWindow.assign(window)
        TestHostActivationGuard.resignIfFront()
    }

    /// Puts a test window behind the desktop and fades it out. The frame stays
    /// on the display: moving it fully offscreen let RunningBoard suspend a
    /// detached web view even with `inactiveSchedulingPolicy == .none`. Alpha 0
    /// froze that process mid-navigation. 0.01 keeps it scheduled and leaves
    /// nothing to see. Clicks fall through on the first order only, so a test
    /// can clear `ignoresMouseEvents` and still watch a sheet. Sheets stay
    /// with their parent. `cacheDisplay` draws the view, not the window alpha.
    static func conceal(_ window: NSWindow) {
        guard AppActivation.isSuppressed else { return }
        enum Mark { static var key: UInt8 = 0 }
        if objc_getAssociatedObject(window, &Mark.key) == nil {
            window.ignoresMouseEvents = true
            objc_setAssociatedObject(window, &Mark.key, NSNumber(value: true), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        guard window.parent == nil, !window.isSheet else { return }
        window.isOpaque = false
        window.alphaValue = 0.01
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
    }
    #endif
}

#if DEBUG
/// The window last ordered front while the test host stays inactive.
/// AppKit's `keyWindow` stays nil in that state. Workspaces record their own browser.
enum TestHostKeyWindow {
    private(set) static weak var current: NSWindow?
    private static var observers: [ObjectIdentifier: (NSWindow) -> Void] = [:]

    static func addObserver(_ owner: AnyObject, handler: @escaping (NSWindow) -> Void) {
        observers[ObjectIdentifier(owner)] = handler
    }

    static func removeObserver(_ owner: AnyObject) {
        observers.removeValue(forKey: ObjectIdentifier(owner))
    }

    static func assign(_ window: NSWindow) {
        current = window
        let handlers = Array(observers.values)
        for handler in handlers {
            handler(window)
        }
    }
}

/// Direct AppKit calls (`showWindow`, tests, WebKit, Launch Services) bypass
/// `AppActivation` and `WindowOrdering`. Installed only for a suppressed launch,
/// before `app.run()`. Release never compiles this.
enum TestHostActivationGuard {
    private static var installed = false
    private static var resigning = false
    private static var resignObserver: CFRunLoopObserver?
    /// Held for the process. A hidden test host is occluded, and WebKit's
    /// foreground assertion is denied, so the system would suspend loads.
    private static var schedulingActivity: NSObjectProtocol?

    static func install() {
        guard AppActivation.isSuppressed, !installed else { return }
        installed = true
        exchange(
            NSWindow.self,
            #selector(NSWindow.makeKeyAndOrderFront(_:)),
            #selector(NSWindow.rain_makeKeyAndOrderFrontWithoutActivating(_:))
        )
        exchange(
            NSWindow.self,
            #selector(NSWindow.orderFrontRegardless),
            #selector(NSWindow.rain_orderFrontRegardlessWithoutActivating)
        )
        exchange(
            NSWindow.self,
            #selector(NSWindow.orderFront(_:)),
            #selector(NSWindow.rain_orderFrontConcealed(_:))
        )
        // The replacement selectors now hold the original IMPs. Calling them later
        // forwards without uninstalling the hook.
        if let method = class_getInstanceMethod(
            NSWindow.self,
            #selector(NSWindow.rain_makeKeyAndOrderFrontWithoutActivating(_:))
        ) {
            rainOriginalMakeKey = unsafeBitCast(method_getImplementation(method), to: RainMakeKeyIMP.self)
        }
        if let method = class_getInstanceMethod(
            NSWindow.self,
            #selector(NSWindow.rain_orderFrontRegardlessWithoutActivating)
        ) {
            rainOriginalRegardless = unsafeBitCast(method_getImplementation(method), to: RainRegardlessIMP.self)
        }
        if let method = class_getInstanceMethod(
            NSWindow.self,
            #selector(NSWindow.rain_orderFrontConcealed(_:))
        ) {
            rainOriginalOrderFront = unsafeBitCast(method_getImplementation(method), to: RainOrderFrontIMP.self)
        }
        // Launch Services delivers activation after `main` returns, inside `app.run()`.
        // `NSApp.activate` is not the only entry: AppKit and WebKit also use these.
        rainInstallNoop(NSApplication.self, "activate", rainNoop as RainNoopIMP)
        rainInstallNoop(NSApplication.self, "activateIgnoringOtherApps:", rainNoopBool as RainNoopBoolIMP)
        for name in ["_activateWithInfo:", "activateUsingEvent:", "_handleActivateDeferredEvent:", "_handleReactivateEvent:"] {
            rainInstallNoop(NSApplication.self, name, rainNoopObj as RainNoopObjIMP)
        }
        rainInstallRunningApplicationSuppressors()
        schedulingActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "XCTest host"
        )
        let center = NotificationCenter.default
        center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { _ in
            resignIfFront()
        }
        var context = CFRunLoopObserverContext()
        if let observer = CFRunLoopObserverCreate(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            true,
            0,
            rainResignOnWait,
            &context
        ) {
            resignObserver = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }

    /// If this process is frontmost, give the keyboard back. No-op when another app is front.
    static func resignIfFront() {
        guard !resigning, AppActivation.isSuppressed else { return }
        let current = NSRunningApplication.current
        guard current.isActive || NSApp.isActive else { return }
        resigning = true
        NSApp.deactivate()
        resigning = false
    }

    private static func exchange(_ cls: AnyClass, _ original: Selector, _ replacement: Selector) {
        guard let method = class_getInstanceMethod(cls, original),
              let swapped = class_getInstanceMethod(cls, replacement) else { return }
        method_exchangeImplementations(method, swapped)
    }
}

private typealias RainNoopIMP = @convention(c) (AnyObject, Selector) -> Void
private typealias RainNoopBoolIMP = @convention(c) (AnyObject, Selector, UInt8) -> Void
private typealias RainNoopObjIMP = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> Void
private typealias RainActivateOptionsIMP = @convention(c) (AnyObject, Selector, UInt64) -> UInt8
private typealias RainActivateFromIMP = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?, UInt64) -> UInt8
private typealias RainMakeKeyIMP = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> Void
private typealias RainRegardlessIMP = @convention(c) (AnyObject, Selector) -> Void
private typealias RainOrderFrontIMP = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> Void

private var rainOriginalMakeKey: RainMakeKeyIMP?
private var rainOriginalRegardless: RainRegardlessIMP?
private var rainOriginalOrderFront: RainOrderFrontIMP?

private var rainOriginalActivateOptions: RainActivateOptionsIMP?
private var rainOriginalActivateFrom: RainActivateFromIMP?

private var rainOriginalBySelector: [String: IMP] = [:]

private func rainForward(_ object: AnyObject, _ selector: Selector, _ invoke: (IMP) -> Void) {
    guard !AppActivation.isSuppressed else { return }
    let name = NSStringFromSelector(selector)
    guard let original = rainOriginalBySelector[name] else { return }
    invoke(original)
}

private func rainNoop(_ object: AnyObject, _ selector: Selector) {
    rainForward(object, selector) { original in
        unsafeBitCast(original, to: RainNoopIMP.self)(object, selector)
    }
}

private func rainNoopBool(_ object: AnyObject, _ selector: Selector, _ flag: UInt8) {
    rainForward(object, selector) { original in
        unsafeBitCast(original, to: RainNoopBoolIMP.self)(object, selector, flag)
    }
}

private func rainNoopObj(_ object: AnyObject, _ selector: Selector, _ info: UnsafeMutableRawPointer?) {
    rainForward(object, selector) { original in
        unsafeBitCast(original, to: RainNoopObjIMP.self)(object, selector, info)
    }
}

private func rainIsThisProcess(_ object: AnyObject) -> Bool {
    guard let application = object as? NSRunningApplication else { return false }
    return application.processIdentifier == ProcessInfo.processInfo.processIdentifier
}

private func rainSuppressActivateOptions(_ object: AnyObject, _ selector: Selector, _ options: UInt64) -> UInt8 {
    if AppActivation.isSuppressed, rainIsThisProcess(object) { return 0 }
    return rainOriginalActivateOptions?(object, selector, options) ?? 0
}

private func rainSuppressActivateFrom(
    _ object: AnyObject,
    _ selector: Selector,
    _ from: UnsafeMutableRawPointer?,
    _ options: UInt64
) -> UInt8 {
    if AppActivation.isSuppressed, rainIsThisProcess(object) { return 0 }
    return rainOriginalActivateFrom?(object, selector, from, options) ?? 0
}

private func rainInstallNoop<IMPType>(_ cls: AnyClass, _ name: String, _ function: IMPType) {
    guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)) else { return }
    rainOriginalBySelector[name] = method_getImplementation(method)
    method_setImplementation(method, unsafeBitCast(function, to: IMP.self))
}

private func rainInstallRunningApplicationSuppressors() {
    if let method = class_getInstanceMethod(NSRunningApplication.self, NSSelectorFromString("activateWithOptions:")) {
        rainOriginalActivateOptions = unsafeBitCast(method_getImplementation(method), to: RainActivateOptionsIMP.self)
        method_setImplementation(method, unsafeBitCast(rainSuppressActivateOptions as RainActivateOptionsIMP, to: IMP.self))
    }
    if let method = class_getInstanceMethod(
        NSRunningApplication.self,
        NSSelectorFromString("activateFromApplication:options:")
    ) {
        rainOriginalActivateFrom = unsafeBitCast(method_getImplementation(method), to: RainActivateFromIMP.self)
        method_setImplementation(method, unsafeBitCast(rainSuppressActivateFrom as RainActivateFromIMP, to: IMP.self))
    }
}

private let rainResignOnWait: CFRunLoopObserverCallBack = { _, _, _ in
    TestHostActivationGuard.resignIfFront()
}

extension NSWindow {
    @objc func rain_makeKeyAndOrderFrontWithoutActivating(_ sender: Any?) {
        if AppActivation.isSuppressed {
            WindowOrdering.orderFrontWithoutActivating(self)
            return
        }
        let pointer = (sender as AnyObject?).map { Unmanaged.passUnretained($0).toOpaque() }
        rainOriginalMakeKey?(self, #selector(NSWindow.makeKeyAndOrderFront(_:)), pointer)
    }

    @objc func rain_orderFrontRegardlessWithoutActivating() {
        if AppActivation.isSuppressed {
            WindowOrdering.orderFrontWithoutActivating(self)
            return
        }
        rainOriginalRegardless?(self, #selector(NSWindow.orderFrontRegardless))
    }

    @objc func rain_orderFrontConcealed(_ sender: Any?) {
        if AppActivation.isSuppressed {
            WindowOrdering.conceal(self)
        }
        let pointer = (sender as AnyObject?).map { Unmanaged.passUnretained($0).toOpaque() }
        rainOriginalOrderFront?(self, #selector(NSWindow.orderFront(_:)), pointer)
    }
}
#endif
