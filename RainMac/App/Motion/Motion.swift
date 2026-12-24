// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import SwiftUI
#if DEBUG
import WebKit
#endif

/// Rain's motion contract, shared by every chrome surface.
///
/// - Movement is physical: critically damped springs, which keep their velocity
///   when a new target arrives mid-flight.
/// - Replacement (color, selection, glyphs, content) is a short cross-fade.
/// - Every transition starts from what is on screen now (`presentation()`), never
///   from a stored model value.
/// - Reduce Motion swaps chrome movement for a short cross-fade; page geometry changes instantly.
/// - Nothing interpolates on a timer. Core Animation and AppKit run at the
///   display's rate, 120 Hz on ProMotion.
@MainActor
enum Motion {
    // MARK: Opacity and color

    /// Hover and press washes.
    static let feedback: TimeInterval = 0.10
    /// Selection, tint, glyph and content replacement.
    static let crossFade: TimeInterval = 0.14
    /// Overlay entrance and exit opacity.
    static let overlayIn: TimeInterval = 0.20
    static let overlayOut: TimeInterval = 0.14
    /// The cross-fade that replaces movement under Reduce Motion.
    static let reduced: TimeInterval = 0.12

    /// The one non-physical curve: a quick start and a long, soft landing.
    static let curve = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)

    // MARK: Movement

    struct Spring: Sendable {
        /// Perceptual duration: how long the motion feels, not when it fully settles.
        let duration: Double
        let bounce: Double

        var animation: Animation { .spring(duration: duration, bounce: bounce) }

        // Also reachable as `.chrome` wherever a `Spring` is expected.
        static let chrome = Spring(duration: 0.28, bounce: 0)
        static let space = Spring(duration: 0.32, bounce: 0.05)
        static let zoom = Spring(duration: 0.32, bounce: 0)

        // The sidebar fold (`mac-sidebar-fold`), after the Search browser's
        // springs (MIT, Office Commun), which were timed against Arc and Dia
        // frame by frame: about 95 ms to 90 % out and 70 ms back. SwiftUI's
        // response/dampingFraction map here as duration/(1 - dampingFraction).
        /// The sidebar arriving: a touch springy.
        static let foldOut = Spring(duration: 0.14, bounce: 0.14)
        /// The sidebar leaving: critically damped, since nothing arrives to settle.
        static let foldIn = Spring(duration: 0.13, bounce: 0)
        /// A fold that moves the page (docked hide and show): the page's width follows the
        /// sidebar every frame, so it glides without overshoot.
        static let foldGlide = Spring(duration: 0.24, bounce: 0)
        /// A selection moving between rows.
        static let glide = Spring(duration: 0.34, bounce: 0.18)
        /// Rows and fields arriving or leaving.
        static let settle = Spring(duration: 0.30, bounce: 0.14)

        /// The fold spring for a sidebar arriving (`true`) or leaving.
        static func fold(arriving: Bool) -> Spring { arriving ? foldOut : foldIn }

        /// AppKit geometry (split items, constraints, frames) runs on AppKit's own
        /// animator, which lays out every display frame. A SwiftUI spring passed to
        /// `NSAnimationContext.animate` did not move the window's split at all: it
        /// held the old frame, then jumped. This curve and duration trace the
        /// critically damped spring within 0.3% (fitted numerically).
        var appKitDuration: TimeInterval { duration * 1.18 }
        var appKitCurve: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.25, 0.3, 0.15, 1) }
    }

    /// The sidebar, panels, the address field, rows and tiles.
    static let chrome = Spring.chrome
    /// Space pages. Seed it with the finger's release velocity.
    static let space = Spring.space
    /// The overview and link-preview zooms.
    static let zoom = Spring.zoom

    /// Asks for the display's full rate while an animation runs.
    static let frameRate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    // MARK: Policy

    static var reduceMotion: Bool {
        switch BrowserAppearanceSettings.shared.motion {
        case .system: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        case .full: false
        case .reduced: true
        }
    }

    #if DEBUG
    /// Hosted tests see final geometry at once unless a test measures motion.
    static var playsInTestHost = false
    private static var suppressed: Bool { TestHostIsolation.isXCTestHost && !playsInTestHost }
    #else
    private static var suppressed: Bool { false }
    #endif

    /// True when a transition should play: Reduce Motion is off and the view is on screen.
    /// Off-screen or detached views take their final state at once.
    static func animates(_ view: NSView?) -> Bool {
        !reduceMotion && !suppressed && view?.window?.isVisible == true
    }

    /// True when the Reduce Motion cross-fade should play instead of movement.
    static func crossFades(_ view: NSView?) -> Bool {
        reduceMotion && !suppressed && view?.window?.isVisible == true
    }

    // MARK: Geometry boundaries

    /// Reject non-finite geometry at the write site, before AppKit sees it.
    /// File/line defaults identify the caller in a Debug assertion.
    nonisolated static func finite(_ values: CGFloat..., site: String = #function,
                                   file: StaticString = #fileID, line: UInt = #line) -> Bool {
        guard values.allSatisfy(\.isFinite) else {
            assertionFailure("Non-finite geometry at \(file):\(line) \(site): \(values)", file: file, line: line)
            return false
        }
        return true
    }

    nonisolated static func finiteRect(_ rect: CGRect, site: String = #function,
                                       file: StaticString = #fileID, line: UInt = #line) -> Bool {
        finite(rect.origin.x, rect.origin.y, rect.width, rect.height,
               rect.origin.x + rect.width, rect.origin.y + rect.height,
               site: site, file: file, line: line)
    }

    /// CGRect.insetBy returns .null (infinite origins) when an inset consumes
    /// a dimension. Zero-height rows are normal during entrance/departure.
    /// Clamp each inset independently so those frames remain finite and empty.
    nonisolated static func inset(_ rect: CGRect, dx: CGFloat, dy: CGFloat,
                                  site: String = #function,
                                  file: StaticString = #fileID, line: UInt = #line) -> CGRect {
        guard finiteRect(rect, site: site, file: file, line: line),
              finite(dx, dy, site: site, file: file, line: line) else { return .zero }
        let x = min(max(0, dx), max(0, rect.width) / 2)
        let y = min(max(0, dy), max(0, rect.height) / 2)
        let result = CGRect(x: rect.origin.x + x, y: rect.origin.y + y,
                            width: max(0, rect.width - 2 * x), height: max(0, rect.height - 2 * y))
        guard finiteRect(result, site: site, file: file, line: line) else { return .zero }
        return result
    }

    static func setFrame(_ view: NSView?, _ rect: CGRect, site: String = #function,
                         file: StaticString = #fileID, line: UInt = #line) {
        guard finiteRect(rect, site: site, file: file, line: line) else { return }
        view?.frame = CGRect(origin: rect.origin,
                             size: CGSize(width: max(0, rect.width), height: max(0, rect.height)))
    }

    static func setFrame(_ layer: CALayer?, _ rect: CGRect, site: String = #function,
                         file: StaticString = #fileID, line: UInt = #line) {
        guard finiteRect(rect, site: site, file: file, line: line) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.frame = CGRect(origin: rect.origin,
                              size: CGSize(width: max(0, rect.width), height: max(0, rect.height)))
        CATransaction.commit()
    }

    static func setConstant(_ constraint: NSLayoutConstraint?, _ value: CGFloat, animated: Bool = false,
                            site: String = #function, file: StaticString = #fileID, line: UInt = #line) {
        guard finite(value, site: site, file: file, line: line) else { return }
        if animated { constraint?.animator().constant = value }
        else { constraint?.constant = value }
    }

    /// Lifecycle work must finish even when the compositor stops advancing.
    /// Both callers share this once gate; a newer generation invalidates both.
    static func completion<Token>(after duration: TimeInterval, token: Token,
                                  isCurrent: @escaping (Token) -> Bool,
                                  run: @escaping () -> Void) -> () -> Void {
        var work: (() -> Void)? = run
        let finish: () -> Void = {
            guard let callback = work else { return }
            guard isCurrent(token) else { work = nil; return }
            work = nil
            callback()
        }
        // The caller may still be inside an outer CA/AppKit transaction. Start
        // the watchdog after that synchronous commit, so work before the commit
        // cannot consume the animation's visible duration.
        DispatchQueue.main.async {
            guard work != nil else { return }
            guard isCurrent(token) else { work = nil; return }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, duration) + 0.15) { finish() }
        }
        return finish
    }

    // Per-property tokens also protect callers that only retire a captured visual.
    private static var layerGeneration = MotionGeneration()
    private static var layerCompletions: [ObjectIdentifier: [String: Int]] = [:]

    private static func layerCompletion(_ layer: CALayer, key: String, after duration: TimeInterval,
                                        run: (() -> Void)?) -> () -> Void {
        let identity = ObjectIdentifier(layer)
        guard let run else {
            // A visual retarget with no lifecycle work still invalidates the old owner.
            layerCompletions[identity]?[key] = nil
            if layerCompletions[identity]?.isEmpty == true { layerCompletions[identity] = nil }
            return {}
        }
        let token = layerGeneration.next()
        layerCompletions[identity, default: [:]][key] = token
        return completion(after: duration, token: token, isCurrent: { token in
            layerCompletions[identity]?[key] == token
        }, run: { [weak layer] in
            layerCompletions[identity]?[key] = nil
            if layerCompletions[identity]?.isEmpty == true { layerCompletions[identity] = nil }
            layer?.removeAnimation(forKey: key)
            run()
        })
    }

    // MARK: Core Animation

    /// A spring on `keyPath`, running until it settles. `velocity` is in the
    /// property's units per second; it is converted to the spring's normalized form.
    static func spring(_ keyPath: String, from: CGFloat, to: CGFloat, velocity: CGFloat = 0,
                       _ spring: Spring = chrome) -> CASpringAnimation {
        // Invalid input must never create a poisoned presentation tree. In Release
        // use a stationary spring; Debug reports the property that supplied it.
        let valid = finite(from, to, velocity, to - from, site: "Motion.spring(\(keyPath))")
        let from = valid ? from : 0
        let to = valid ? to : 0
        let velocity = valid ? velocity : 0
        let animation = CASpringAnimation(perceptualDuration: spring.duration, bounce: spring.bounce)
        animation.keyPath = keyPath
        animation.fromValue = from
        animation.toValue = to
        let distance = to - from
        let normalized = abs(distance) > 0.5 ? velocity / distance : 0
        animation.initialVelocity = finite(normalized, site: "Motion.spring.initialVelocity(\(keyPath))") ? normalized : 0
        let settling = animation.settlingDuration
        animation.duration = finite(CGFloat(settling), site: "Motion.spring.settlingDuration(\(keyPath))")
            ? max(0, settling) : spring.duration
        animation.preferredFrameRateRange = frameRate
        return animation
    }

    /// Moves a scalar layer property (`opacity`, `transform.translation.x`,
    /// `transform.scale`, `position.y`…) to `value`, starting from its on-screen
    /// value and replacing any animation already running under `key`.
    /// The model value is written with implicit actions off, so layout and
    /// later reads see the target at once.
    static func move(_ layer: CALayer, _ keyPath: String, to value: CGFloat, velocity: CGFloat = 0,
                     _ spring: Spring = chrome, key: String? = nil, completion: (() -> Void)? = nil) {
        guard finite(value, velocity, site: "Motion.move(\(keyPath))") else { return }
        let from = current(layer, keyPath)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let animation = Self.spring(keyPath, from: from, to: value, velocity: velocity, spring)
        CATransaction.setCompletionBlock(layerCompletion(layer, key: key ?? keyPath,
                                                        after: animation.duration, run: completion))
        layer.setValue(value, forKeyPath: keyPath)
        if abs(from - value) > 0.001 {
            layer.add(animation, forKey: key ?? keyPath)
        } else {
            layer.removeAnimation(forKey: key ?? keyPath)
        }
        CATransaction.commit()
    }

    /// Fades a layer's opacity on `curve`, starting from what is on screen.
    /// Never pass a web view's own layer; cross-fade its container and set `isHidden` instead.
    static func fade(_ layer: CALayer, to opacity: Float, duration: TimeInterval = crossFade,
                     key: String = "opacity", completion: (() -> Void)? = nil) {
        let from = Float(current(layer, "opacity"))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(layerCompletion(layer, key: key,
                                                        after: duration * Double(abs(from - opacity)), run: completion))
        layer.opacity = opacity
        if abs(from - opacity) > 0.001, duration > 0 {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = from
            animation.toValue = opacity
            animation.duration = duration * Double(abs(from - opacity))
            animation.timingFunction = curve
            animation.preferredFrameRateRange = frameRate
            layer.add(animation, forKey: key)
        } else {
            layer.removeAnimation(forKey: key)
        }
        CATransaction.commit()
    }

    /// Cross-fades whatever a view redraws or rearranges in this turn: colors,
    /// glyphs, text, sublayers. Call it just before the change.
    static func crossFadeContents(of view: NSView, duration: TimeInterval = crossFade) {
        guard !suppressed, !Self.isHidden(view), view.window?.isVisible == true, let layer = view.layer else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = duration
        transition.timingFunction = curve
        layer.add(transition, forKey: "rain.crossFade")
    }

    /// Capture before a discrete layout change, then retire the old composite over
    /// the live final layout. Only this view is rendered; no window display pass.
    /// Capturing the presentation also includes an interrupted outgoing composite.
    /// Chrome only: layer rendering cannot capture WebKit's remote content.
    static func captureLayout(of view: NSView, duration: TimeInterval? = nil) -> () -> Void {
        #if DEBUG
        var pending = [view]
        while let descendant = pending.popLast() {
            assert(!(descendant is WKWebView), "captureLayout must not render a view containing WKWebView")
            pending.append(contentsOf: descendant.subviews)
        }
        #endif
        let duration = duration ?? reduced
        guard !suppressed, view.window?.isVisible == true, !isHidden(view),
              finiteRect(view.bounds), view.bounds.width > 0, view.bounds.height > 0 else { return {} }
        view.wantsLayer = true
        guard let host = view.layer else { return {} }
        let bounds = view.bounds
        // One pixel per point, matching the space-switch snapshot. This is an
        // outgoing composite, never a continuously sampled page or backing store.
        let scale: CGFloat = 1
        guard bounds.width < CGFloat(Int.max), bounds.height < CGFloat(Int.max) else { return {} }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(bounds.width * scale)), pixelsHigh: Int(ceil(bounds.height * scale)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            crossFadeContents(of: view, duration: duration)
            return {}
        }
        context.cgContext.scaleBy(x: scale, y: scale)
        (host.presentation() ?? host).render(in: context.cgContext)
        guard let image = bitmap.cgImage else {
            crossFadeContents(of: view, duration: duration)
            return {}
        }
        // Retarget from the currently visible composite, with at most one retained
        // bitmap. A retired layer's completion only removes that layer.
        host.sublayers?.filter { $0.name == "rain.layoutSnapshot" }.forEach { $0.removeFromSuperlayer() }
        var finished = false
        return { [weak view, weak host] in
            guard !finished, let view, let host, view.layer === host else { return }
            finished = true
            view.layoutSubtreeIfNeeded()
            let snapshot = CALayer()
            snapshot.name = "rain.layoutSnapshot"
            snapshot.contents = image
            snapshot.contentsScale = scale
            snapshot.zPosition = 1000
            snapshot.frame = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            host.sublayers?.filter { $0.name == "rain.layoutSnapshot" }.forEach { $0.removeFromSuperlayer() }
            host.addSublayer(snapshot)
            CATransaction.commit()
            fade(snapshot, to: 0, duration: duration) { [weak snapshot] in snapshot?.removeFromSuperlayer() }
        }
    }

    private static var windowResizeGeneration = MotionGeneration()
    private static var windowResizeTargets: [ObjectIdentifier: (Int, CGRect)] = [:]

    /// Fade at the old size before changing a window's geometry under Reduced.
    /// New requests invalidate the old resize, including requests back to its size.
    static func isResizing(_ window: NSWindow) -> Bool {
        windowResizeTargets[ObjectIdentifier(window)] != nil
    }

    static func cancelWindowResize(_ window: NSWindow) {
        windowResizeTargets[ObjectIdentifier(window)] = nil
        if let layer = window.contentView?.layer {
            let opacity = Float(current(layer, "opacity"))
            fade(layer, to: opacity, duration: 0, key: "rain.windowResize")
        }
    }

    static func resizeWindow(_ window: NSWindow, to frame: CGRect, animated: Bool,
                             beforeResize: (() -> Void)? = nil) {
        window.contentView?.wantsLayer = true
        let id = ObjectIdentifier(window)
        if windowResizeTargets[id]?.1 == frame { return }
        let token = windowResizeGeneration.next()
        windowResizeTargets[id] = nil
        guard let view = window.contentView, let layer = view.layer,
              animated, crossFades(view) else {
            if let layer = window.contentView?.layer { fade(layer, to: 1, duration: 0, key: "rain.windowResize") }
            if animated, animates(window.contentView) {
                animate(in: window.contentView) {
                    beforeResize?()
                    window.animator().setFrame(frame, display: true)
                }
            } else { beforeResize?(); window.setFrame(frame, display: true) }
            return
        }
        windowResizeTargets[id] = (token, frame)
        fade(layer, to: 0, duration: reduced, key: "rain.windowResize") { [weak window, weak layer] in
            guard windowResizeTargets[id]?.0 == token else { return }
            windowResizeTargets[id] = nil
            guard let window else { return }
            beforeResize?()
            window.setFrame(frame, display: true)
            window.contentView?.layoutSubtreeIfNeeded()
            if let layer {
                fade(layer, to: 0, duration: 0, key: "rain.windowResize")
                fade(layer, to: 1, duration: reduced, key: "rain.windowResize")
            }
        }
    }

    /// The value on screen now: the presentation layer's, else the model's.
    static func current(_ layer: CALayer, _ keyPath: String) -> CGFloat {
        let source = layer.animationKeys()?.isEmpty == false ? (layer.presentation() ?? layer) : layer
        let value = (source.value(forKeyPath: keyPath) as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
        guard finite(value, site: "Motion.current(\(keyPath))") else {
            let model = (layer.value(forKeyPath: keyPath) as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
            return model.isFinite ? model : 0
        }
        return value
    }

    // MARK: AppKit geometry

    /// Runs AppKit changes (split items, constraint constants and frames through
    /// `animator()`, alpha) on the spring's curve. AppKit interpolates the model each
    /// display frame, so a later call starts from where things are now.
    /// Without motion the changes apply at once and `completion` runs right away.
    static func animate(_ spring: Spring = chrome, in view: NSView?, changes: () -> Void,
                        completion: (() -> Void)? = nil) {
        guard animates(view) else {
            changes()
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = spring.appKitDuration
            context.timingFunction = spring.appKitCurve
            context.allowsImplicitAnimation = true
            changes()
        }, completionHandler: completion)
    }

    private static func isHidden(_ view: NSView) -> Bool {
        view.isHiddenOrHasHiddenAncestor
    }
}

/// Ordered tokens for delayed work: only the newest transition may finish
/// (hide a view, detach a page, restore focus). A Boolean can't tell an old
/// close from a newer one.
struct MotionGeneration {
    private(set) var value = 0

    mutating func next() -> Int {
        value &+= 1
        return value
    }

    func isCurrent(_ token: Int) -> Bool { token == value }
}
