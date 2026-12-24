// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CoreGraphics
import Foundation

/// Two-finger horizontal swipe on the sidebar. The view feeds scroll phases; this value
/// decides whether the gesture is a space change. A vertical scroll, including one whose
/// first samples are a few points sideways, stays a scroll. A release past 25% of the
/// sidebar width commits. A quick flick commits on finger-down velocity. Momentum after
/// the finger lifts does not add to the distance. The view rubber-bands a direction that
/// has no neighbor.
struct SpaceSwipeGesture: Equatable {
    static let commitFraction: CGFloat = 0.25
    /// How far a blocked edge follows the finger. The rest springs back.
    static let edgeResistance: CGFloat = 0.3
    /// Horizontal lead required before a mixed sample is a space swipe.
    /// A pure vertical lead locks as a scroll as soon as it reaches this.
    static let axisSlop: CGFloat = 8
    /// Points per second. Needs several finger-down samples, so one synthetic
    /// delta in a test cannot commit a short swipe.
    static let flickSpeed: CGFloat = 900
    static let minimumFlickSamples = 3

    enum Source { case sidebar, window }

    enum Phase: Equatable {
        case began
        case changed
        case ended
        case cancelled
        case momentum
    }

    /// Negative translation is toward the next space (the finger moved left).
    enum Direction: Equatable {
        case next
        case previous

        var delta: Int { self == .next ? 1 : -1 }
    }

    enum Result: Equatable {
        /// Not a horizontal swipe. The sidebar should let the scroll pass through.
        case ignore
        /// The finger is down. `offset` is the accumulated horizontal translation.
        case tracking(CGFloat)
        /// `velocity` is points per second, signed like `deltaX` (negative moves toward the next space).
        case commit(Direction, velocity: CGFloat)
        case springBack(velocity: CGFloat)

        /// The commit-or-cancel choice, without the release speed tests do not pin down.
        enum Decision: Equatable {
            case ignore
            case tracking(CGFloat)
            case commit(Direction)
            case springBack
        }

        var decision: Decision {
            switch self {
            case .ignore: .ignore
            case .tracking(let offset): .tracking(offset)
            case .commit(let direction, _): .commit(direction)
            case .springBack: .springBack
            }
        }

        var releaseVelocity: CGFloat {
            switch self {
            case .commit(_, let velocity), .springBack(let velocity): velocity
            case .ignore, .tracking: 0
            }
        }
    }

    private enum Mode: Equatable {
        case undecided
        case horizontal
        case vertical
        case settled
    }

    private var mode: Mode = .undecided
    private var translation: CGFloat = 0
    private var pendingX: CGFloat = 0
    private var pendingY: CGFloat = 0
    private var velocityX: CGFloat = 0
    private var velocitySamples = 0
    private var lastSampleTime: TimeInterval = 0

    var trackingTranslation: CGFloat? { mode == .horizontal ? translation : nil }

    /// The space a release at `translation` would commit to by distance alone, or nil.
    static func committingDirection(translation: CGFloat, width: CGFloat) -> Direction? {
        guard Motion.finite(translation, width), abs(translation) >= commitFraction * max(width, 1) else { return nil }
        return translation < 0 ? .next : .previous
    }

    func intercepts(deltaX: CGFloat, deltaY: CGFloat) -> Bool {
        switch mode {
        case .horizontal: return true
        case .undecided: return abs(deltaX) > abs(deltaY)
        case .vertical, .settled: return false
        }
    }

    mutating func reset() {
        mode = .undecided
        translation = 0
        pendingX = 0
        pendingY = 0
        velocityX = 0
        velocitySamples = 0
        lastSampleTime = 0
    }

    /// `deltaX` and `deltaY` are the scroll event's deltas, added while the finger is down.
    /// `sidebarWidth` is read at release. A began event may already carry the first delta.
    mutating func send(
        phase: Phase,
        deltaX: CGFloat,
        deltaY: CGFloat,
        sidebarWidth: CGFloat,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Result {
        guard Motion.finite(deltaX, deltaY, sidebarWidth, CGFloat(timestamp), site: "SpaceSwipeGesture.send") else {
            reset()
            return .ignore
        }
        switch phase {
        case .began:
            reset()
            lastSampleTime = timestamp
            if deltaX != 0 || deltaY != 0 {
                return changed(deltaX: deltaX, deltaY: deltaY, timestamp: timestamp)
            }
            return .ignore
        case .changed:
            return changed(deltaX: deltaX, deltaY: deltaY, timestamp: timestamp)
        case .ended:
            return finish(sidebarWidth: sidebarWidth, cancelled: false, timestamp: timestamp)
        case .cancelled:
            return finish(sidebarWidth: sidebarWidth, cancelled: true, timestamp: timestamp)
        case .momentum:
            // Inertia must not add distance. If the finger already lifted without an
            // ended phase, decide from the translation and velocity already gathered.
            guard mode == .horizontal else { return .ignore }
            return finish(sidebarWidth: sidebarWidth, cancelled: false, timestamp: timestamp)
        }
    }

    static func integrate(origin: CGFloat, delta: CGFloat, min minBound: CGFloat?, max maxBound: CGFloat?) -> CGFloat {
        guard Motion.finite(origin, delta) else { return 0 }
        let resistance = SpaceSwipeGesture.edgeResistance
        var position = origin
        var remaining = delta
        if let minBound, position < minBound {
            if remaining < 0 { return position + remaining * resistance }
            let gap = minBound - position
            if remaining <= gap { return position + remaining }
            position = minBound
            remaining -= gap
        } else if let maxBound, position > maxBound {
            if remaining > 0 { return position + remaining * resistance }
            let gap = position - maxBound
            if -remaining <= gap { return position + remaining }
            position = maxBound
            remaining += gap
        }
        let target = position + remaining
        guard Motion.finite(target) else { return origin }
        if let minBound, target < minBound { return minBound + (target - minBound) * resistance }
        if let maxBound, target > maxBound { return maxBound + (target - maxBound) * resistance }
        return target
    }

    private mutating func changed(deltaX: CGFloat, deltaY: CGFloat, timestamp: TimeInterval) -> Result {
        guard Motion.finite(translation + deltaX, pendingX + deltaX, pendingY + deltaY,
                            site: "SpaceSwipeGesture.changed") else {
            reset()
            return .ignore
        }
        switch mode {
        case .settled, .vertical:
            return .ignore
        case .horizontal:
            noteVelocity(deltaX, timestamp: timestamp)
            translation += deltaX
            return .tracking(translation)
        case .undecided:
            pendingX += deltaX
            pendingY += deltaY
            let ax = abs(pendingX)
            let ay = abs(pendingY)
            if ay >= Self.axisSlop, ay >= ax {
                mode = .vertical
                return .ignore
            }
            if ax >= Self.axisSlop, ax > ay {
                mode = .horizontal
                translation = pendingX
                noteVelocity(deltaX, timestamp: timestamp)
                return .tracking(translation)
            }
            return .ignore
        }
    }

    /// Samples closer than 8 ms are one burst (a test that sends every phase in
    /// the same turn). They do not become a flick.
    private mutating func noteVelocity(_ deltaX: CGFloat, timestamp: TimeInterval) {
        let now = timestamp
        let dt = now - lastSampleTime
        if dt >= 0.25 || dt < 0 {
            velocityX = 0
            velocitySamples = 0
        }
        if lastSampleTime > 0, dt >= 0.008, dt < 0.25 {
            let sample = deltaX / CGFloat(dt)
            velocityX = velocitySamples == 0 ? sample : velocityX * 0.45 + sample * 0.55
            velocitySamples += 1
        }
        lastSampleTime = now
    }

    private mutating func finish(sidebarWidth: CGFloat, cancelled: Bool, timestamp: TimeInterval) -> Result {
        let wasHorizontal = mode == .horizontal
        let distance = translation
        let sampleAge = timestamp - lastSampleTime
        let velocity = sampleAge >= 0 && sampleAge <= 0.05 ? velocityX : 0
        let samples = velocitySamples
        mode = .settled
        translation = 0
        velocityX = 0
        velocitySamples = 0
        guard wasHorizontal else { return .ignore }
        if cancelled { return .springBack(velocity: velocity) }
        let distanceCommits = Self.committingDirection(translation: distance, width: sidebarWidth) != nil
        let flickCommits = sampleAge >= 0 && sampleAge < 0.1
            && samples >= Self.minimumFlickSamples && abs(velocity) >= Self.flickSpeed
        guard distanceCommits || flickCommits else { return .springBack(velocity: velocity) }
        let goingNext: Bool
        if flickCommits, !distanceCommits || (velocity < 0) != (distance < 0) {
            goingNext = velocity < 0
        } else {
            goingNext = distance < 0
        }
        return .commit(goingNext ? .next : .previous, velocity: velocity)
    }
}
