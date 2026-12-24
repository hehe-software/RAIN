// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// The edge rules in `pointerMoved` (band, overshoot after crossing, dwell,
// grace, full-screen corner) are adapted from Search's `Fold.swift`:
// Search's licence follows.
//
// MIT License
//
// Copyright (c) 2026 Office Commun
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import CoreGraphics
import Foundation
import Observation

/// A scheduled callback that can be cancelled before it runs. Cancel is
/// idempotent; cancelling after the callback fired is a no-op.
@MainActor
protocol Cancellable {
    func cancel()
}

/// Injected time source for the peek's dwell and grace timers. Tests advance a fake
/// manually; the steady states schedule nothing at all (no timer while idle).
@MainActor
protocol CompactClock {
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any Cancellable
}

/// The real clock: the main run loop via `DispatchQueue.asyncAfter`.
@MainActor
final class SystemCompactClock: CompactClock {
    private final class Work: Cancellable {
        private var item: DispatchWorkItem?

        init(_ item: DispatchWorkItem) { self.item = item }

        func cancel() {
            item?.cancel()
            item = nil
        }
    }

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any Cancellable {
        let item = DispatchWorkItem {
            MainActor.assumeIsolated { action() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return Work(item)
    }
}

/// The hidden sidebar's state machine (`mac-card-chrome` D5). Pure model: no
/// AppKit, no event monitors, no animation. The window layer feeds it commands,
/// pointer and hold events and reads `state`; it never writes back.
///
/// Two ways to be hidden share one edge:
/// - ⌘S (`setSidebarHidden`) hides the sidebar; it peeks the moment the pointer
///   touches the window's sidebar edge.
/// - Compact mode (⌃⌘S, `toggleCompact`) hides it for good; it peeks only after
///   the pointer rests on the edge for `dwell`.
/// Both disarm on entry: no peek until the pointer has left the edge and come
/// back. The edge is a band `edge` wide inside the window; past the window's
/// edge, up to `overshoot`, counts only after the pointer crossed from inside
/// (and always after the dwell, restarting with each move). In full screen the
/// top `fullScreenCorner` is left to the system's titlebar. A peek leaves
/// `grace` after the pointer leaves the sidebar, counted from when it left, unless
/// a hold (menu, drag, drop, popover, command bar) is active.
@MainActor
@Observable
final class CompactModeController {
    enum State {
        /// The sidebar is docked beside the page.
        case docked
        /// Hidden by ⌘S or compact mode.
        case hidden
        /// Out over the page from the edge.
        case peeking
    }

    /// The window edge the sidebar sits on.
    enum SidebarSide {
        case leading
        case trailing
    }

    enum HoldReason {
        case menu
        case tabDrag
        case commandBar
        /// A drag from anywhere (a link, a favorite) is over the sidebar.
        case drop
        /// A popover anchored in the sidebar (the servers popover) is open.
        case popover
    }

    /// How near the window's sidebar edge the pointer has to be.
    static let edge: CGFloat = 6
    /// How far past the window's edge, beside it, the pointer still counts.
    static let overshoot: CGFloat = 48
    /// The wait before a peeking sidebar goes back in.
    static let grace: TimeInterval = 0.065
    /// How long the pointer rests on the edge before a compact sidebar peeks.
    static let dwell: TimeInterval = 0.15
    /// In full screen the edge leaves the top alone (menu bar and titlebar).
    static let fullScreenCorner: CGFloat = 60

    var onStateChange: (() -> Void)?
    private(set) var state: State = .docked { didSet { if oldValue != state { onStateChange?() } } }
    /// Compact mode (⌃⌘S) is on. Persisted per window by the caller.
    private(set) var isCompact = false

    @ObservationIgnored private let clock: any CompactClock
    /// ⌘S's hidden policy, kept while compact mode is on so leaving compact
    /// returns to it.
    @ObservationIgnored private var sidebarHidden = false
    /// Non-nil only while a leave or an arrival is pending; steady states hold no timer.
    @ObservationIgnored private var leaving: (any Cancellable)?
    @ObservationIgnored private var arriving: (any Cancellable)?
    /// Live count per reason; nested holds of one reason each count.
    @ObservationIgnored private var holdCounts: [HoldReason: Int] = [:]
    /// False after an explicit hide until the pointer is seen away from the edge.
    @ObservationIgnored private var armed = false
    /// The pointer was last inside the window, or overshooting from it.
    @ObservationIgnored private var crossing = false
    /// The pointer was last over the peeking sidebar (or its overshoot).
    @ObservationIgnored private var pointerOver = false

    init(clock: any CompactClock) {
        self.clock = clock
    }

    // MARK: Commands

    /// ⌃⌘S. Into compact: hides the sidebar and disarms the edge. Out of compact:
    /// back to ⌘S's policy (docked unless ⌘S had hidden it), timers cancelled.
    func toggleCompact() {
        cancelTimers()
        armed = false
        pointerOver = false
        isCompact.toggle()
        state = isCompact || sidebarHidden ? .hidden : .docked
    }

    /// ⌘S's policy. Hiding disarms the edge; showing docks. While compact mode is
    /// on the policy is only remembered.
    func setSidebarHidden(_ hidden: Bool) {
        guard hidden != sidebarHidden else { return }
        sidebarHidden = hidden
        guard !isCompact else { return }
        cancelTimers()
        armed = false
        pointerOver = false
        state = hidden ? .hidden : .docked
    }

    // MARK: Pointer

    /// Pointer movement in screen coordinates against the window's content frame.
    /// `onScreen` is false off every screen's visible frame (the Dock, the menu
    /// bar), where an overshoot never counts. `pageDrag` is true while a drag that began
    /// on the page (a text selection) is in progress: it never reveals a hidden sidebar.
    func pointerMoved(to point: CGPoint, windowFrame frame: CGRect, sidebarSide side: SidebarSide,
                      sidebarWidth: CGFloat, fullScreen: Bool = false, onScreen: Bool = true,
                      pageDrag: Bool = false) {
        let inWindow = point.x >= frame.minX && point.x < frame.maxX && point.y >= frame.minY && point.y < frame.maxY
        let distance = side == .leading ? point.x - frame.minX : frame.maxX - point.x
        let past = side == .leading ? frame.minX - point.x : point.x - frame.maxX
        let beside = past > 0 && past < Self.overshoot && point.y >= frame.minY && point.y < frame.maxY
        let overshot = beside && crossing && onScreen
        crossing = inWindow || overshot
        switch state {
        case .docked:
            return
        case .peeking:
            cancelArrival()
            pointerOver = overshot || (inWindow && distance < sidebarWidth)
            if pointerOver { cancelLeave() } else { scheduleLeaveIfNeeded() }
        case .hidden:
            if pageDrag {
                cancelArrival()
                return
            }
            let onEdge = inWindow && distance < Self.edge
                && !(fullScreen && frame.maxY - point.y < Self.fullScreenCorner)
            guard onEdge || overshot else {
                armed = true
                cancelArrival()
                return
            }
            guard armed else { return }
            if overshot {
                // Off the window: the wait restarts with every move.
                cancelArrival()
                scheduleArrival()
            } else if !isCompact {
                peek()
            } else if arriving == nil {
                scheduleArrival()
            }
        }
    }

    // MARK: Holds

    /// A hold blocks the leave. Nested holds of one reason count each.
    func holdBegan(_ reason: HoldReason) {
        holdCounts[reason, default: 0] += 1
        cancelLeave()
    }

    func holdEnded(_ reason: HoldReason) {
        let remaining = (holdCounts[reason] ?? 0) - 1
        if remaining > 0 {
            holdCounts[reason] = remaining
        } else {
            holdCounts[reason] = nil
        }
        if holdCounts.isEmpty {
            scheduleLeaveIfNeeded()
        }
    }

    // MARK: Timers

    private func peek() {
        cancelArrival()
        pointerOver = true
        state = .peeking
    }

    private func scheduleArrival() {
        arriving = clock.schedule(after: Self.dwell) { [weak self] in
            guard let self else { return }
            self.arriving = nil
            guard self.state == .hidden else { return }
            self.peek()
        }
    }

    /// Schedules the leave once, counted from when the pointer left: repeated
    /// outside reports do not extend it.
    private func scheduleLeaveIfNeeded() {
        guard leaving == nil, state == .peeking, holdCounts.isEmpty, !pointerOver else { return }
        leaving = clock.schedule(after: Self.grace) { [weak self] in
            guard let self else { return }
            self.leaving = nil
            // Anything blocking the leave cancelled this already; re-check anyway.
            guard self.state == .peeking, self.holdCounts.isEmpty, !self.pointerOver else { return }
            self.state = .hidden
        }
    }

    private func cancelArrival() {
        arriving?.cancel()
        arriving = nil
    }

    private func cancelLeave() {
        leaving?.cancel()
        leaving = nil
    }

    private func cancelTimers() {
        cancelArrival()
        cancelLeave()
    }
}
