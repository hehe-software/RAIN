// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Ownership is decided before WebKit sees mayBegin, independently of axis locking.
struct SpaceSwipeRouter {
    enum Decision: Equatable {
        case sidebar, window, passThrough
    }

    private var decision: Decision?
    private var awaitingBegan = false

    mutating func route(
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        deltaX: CGFloat,
        deltaY: CGFloat,
        commandHeld: Bool,
        pointerInVisibleSidebar: Bool,
        hasPreciseDeltas: Bool,
        windowEligible: Bool
    ) -> Decision {
        // A phase-less event is independent; only explicit momentum keeps ownership.
        if phase.isEmpty, momentumPhase.isEmpty { return .passThrough }
        let mayBegin = phase.contains(.mayBegin)
        let began = phase.contains(.began)
        if momentumPhase.isEmpty, (mayBegin || began) && !awaitingBegan {
            if windowEligible && hasPreciseDeltas {
                decision = commandHeld ? .window : (pointerInVisibleSidebar ? .sidebar : .passThrough)
            } else {
                decision = .passThrough
            }
            awaitingBegan = mayBegin && !began
        } else if began {
            awaitingBegan = false
        }
        // A changed event without its start cannot claim an already-running page gesture.
        let result = decision ?? .passThrough
        if decision == nil, !phase.isEmpty || !momentumPhase.isEmpty { decision = result }
        if phase.contains(.ended) || phase.contains(.cancelled) { awaitingBegan = false }
        // Finger-up is not the end of ownership: inertia may arrive on a later event.
        if momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled) { reset() }
        return result
    }

    mutating func reset() {
        decision = nil
        awaitingBegan = false
    }
}

/// The owner supplies eligibility (including private-window policy and the test-host
/// activation seam) and sidebar hit testing. Install instead of the sidebar monitor.
@MainActor
final class SpaceSwipeMonitor {
    private weak var window: NSWindow?
    private let windowEligible: () -> Bool
    private let pointerInVisibleSidebar: (NSPoint) -> Bool
    private let onSidebar: (NSEvent) -> NSEvent?
    private let onWindow: (SpaceSwipeGesture.Phase, CGFloat, CGFloat, TimeInterval) -> Void
    private var router = SpaceSwipeRouter()
    private var scrollMonitor: Any?
    private var closeObserver: NSObjectProtocol?

    var isScrollMonitorInstalled: Bool { scrollMonitor != nil }

    init(window: NSWindow, windowEligible: @escaping () -> Bool,
         pointerInVisibleSidebar: @escaping (NSPoint) -> Bool,
         onSidebar: @escaping (NSEvent) -> NSEvent?,
         onWindow: @escaping (SpaceSwipeGesture.Phase, CGFloat, CGFloat, TimeInterval) -> Void) {
        self.window = window
        self.windowEligible = windowEligible
        self.pointerInVisibleSidebar = pointerInVisibleSidebar
        self.onSidebar = onSidebar
        self.onWindow = onWindow
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            var result: NSEvent? = event
            MainActor.assumeIsolated {
                if let self { result = self.handle(event) }
            }
            return result
        }
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                               object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
    }

    deinit {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    func shutdown() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        router.reset()
    }

    /// Synthetic input uses the monitor's routing, hit testing and window delivery.
    @discardableResult
    func route(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase,
               deltaX: CGFloat, deltaY: CGFloat, modifiers: NSEvent.ModifierFlags,
               location: NSPoint, hasPreciseDeltas: Bool,
               timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) -> SpaceSwipeRouter.Decision {
        guard isScrollMonitorInstalled else { return .passThrough }
        let decision = router.route(phase: phase, momentumPhase: momentumPhase, deltaX: deltaX, deltaY: deltaY,
                                    commandHeld: modifiers.contains(.command),
                                    pointerInVisibleSidebar: pointerInVisibleSidebar(location),
                                    hasPreciseDeltas: hasPreciseDeltas, windowEligible: windowEligible())
        if decision == .window {
            let forwarded: SpaceSwipeGesture.Phase?
            if !momentumPhase.isEmpty {
                forwarded = .momentum
            } else if phase.contains(.cancelled) {
                forwarded = .cancelled
            } else if phase.contains(.ended) {
                forwarded = .ended
            } else if phase.contains(.began) {
                forwarded = .began
            } else if phase.contains(.changed) { forwarded = .changed }
            else { forwarded = nil }
            if let forwarded { onWindow(forwarded, deltaX, deltaY, timestamp) }
        }
        return decision
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }
        switch route(phase: event.phase, momentumPhase: event.momentumPhase,
                     deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                     modifiers: event.modifierFlags, location: event.locationInWindow,
                     hasPreciseDeltas: event.hasPreciseScrollingDeltas, timestamp: event.timestamp) {
        case .passThrough: return event
        case .sidebar: return onSidebar(event)
        case .window: return nil
        }
    }
}
