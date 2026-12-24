// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore

/// The Library glyph's download badge (`mac-download-feedback`): an ink ring of the running
/// downloads' progress, a turning arc while a size is unknown, and a solid accent dot once a run
/// has saved a file. It sits on a disc of the column's grey so it reads apart from the glyph.
@MainActor
final class DownloadBadge {
    static let side: CGFloat = 10
    private static let line: CGFloat = 1.5
    private static let halo: CGFloat = 1.5
    /// The share of the circle the turning arc covers.
    private static let arc: CGFloat = 0.78
    private static let spinKey = "rain.downloadSpin"

    /// The badge's own layer; the host adds it above the glyph.
    let layer = CALayer()
    private let disc = CAShapeLayer()
    private let track = CAShapeLayer()
    private let progress = CAShapeLayer()
    private let dot = CAShapeLayer()
    private(set) var shown: DownloadList.Badge = .none
    /// One clockwise turn on screen in the host's geometry.
    private var turn: CGFloat = 2 * .pi

    init() {
        layer.opacity = 0
        for part in [disc, track, progress, dot] {
            // Nothing eases on its own: changes are set at once or animated on purpose.
            part.actions = ["path": NSNull(), "strokeEnd": NSNull(), "strokeColor": NSNull(),
                            "fillColor": NSNull(), "opacity": NSNull(), "bounds": NSNull(), "position": NSNull()]
            layer.addSublayer(part)
        }
        track.fillColor = nil
        progress.fillColor = nil
        track.lineWidth = Self.line
        progress.lineWidth = Self.line
        progress.lineCap = .round
        layer.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }

    /// Lays the badge out at the host's upper trailing corner, inset `inset` from both edges.
    /// `flipped` is the host view's geometry: a flipped `NSButton`'s sublayers run top-down.
    /// `scale` is the window's backing scale, so the strokes stay sharp on Retina.
    func place(in host: CGRect, inset: CGFloat, flipped: Bool, scale: CGFloat) {
        let center = CGPoint(x: host.maxX - inset, y: flipped ? host.minY + inset : host.maxY - inset)
        layer.contentsScale = scale
        for part in [disc, track, progress, dot] { part.contentsScale = scale }
        let outer = Self.side + Self.halo * 2
        layer.frame = CGRect(x: center.x - outer / 2, y: center.y - outer / 2, width: outer, height: outer)
        let box = CGRect(origin: .zero, size: CGSize(width: outer, height: outer))
        let ring = box.insetBy(dx: Self.halo + Self.line / 2, dy: Self.halo + Self.line / 2)
        for part in [disc, track, progress, dot] { part.frame = box }
        disc.path = CGPath(ellipseIn: box, transform: nil)
        track.path = CGPath(ellipseIn: ring, transform: nil)
        // Starts at twelve o'clock and runs clockwise on screen, in either geometry.
        let top: CGFloat = flipped ? -.pi / 2 : .pi / 2
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: box.midX, y: box.midY), radius: ring.width / 2,
                    startAngle: top, endAngle: flipped ? top + 2 * .pi : top - 2 * .pi, clockwise: !flipped)
        progress.path = path
        turn = flipped ? 2 * .pi : -2 * .pi
        dot.path = CGPath(ellipseIn: box.insetBy(dx: Self.halo, dy: Self.halo), transform: nil)
    }

    /// Colours for `appearance`; call when it changes.
    /// The ring is the column's neutral ink, as the rest of the footer; only the done dot takes
    /// the accent, as the old activity dot did.
    func paint(ground: NSColor, muted: NSColor, ink: NSColor, accent: NSColor, appearance: NSAppearance) {
        appearance.performAsCurrentDrawingAppearance {
            disc.fillColor = ground.cgColor
            track.strokeColor = muted.withAlphaComponent(0.3).cgColor
            progress.strokeColor = ink.withAlphaComponent(0.75).cgColor
            dot.fillColor = accent.cgColor
        }
    }

    /// Shows `badge`. `fraction` is the running downloads' progress, nil while a size is unknown.
    /// `live` is false off screen and in the test host: no fades, easing or turning. The arc turns
    /// under Reduce Motion too, as the system's own spinners do.
    func show(_ badge: DownloadList.Badge, fraction: Double?, live: Bool) {
        let was = shown
        shown = badge
        switch badge {
        case .none:
            stopSpinning()
            if was != .none { fade(layer, to: 0, live: live, duration: Motion.overlayOut) }
        case .running:
            fade(dot, to: 0, live: live && was == .done, duration: Motion.crossFade)
            fade(track, to: 1, live: live && was == .done, duration: Motion.crossFade)
            fade(progress, to: 1, live: live && was == .done, duration: Motion.crossFade)
            if let fraction {
                stopSpinning()
                // Updates come at most ten times a second; each eases into the next.
                setStrokeEnd(max(0.04, CGFloat(fraction)), live: live && was == .running)
            } else {
                setStrokeEnd(Self.arc, live: false)
                if live { spin() } else { stopSpinning() }
            }
            if was == .none { fade(layer, to: 1, live: live, duration: Motion.crossFade) }
        case .done:
            stopSpinning()
            fade(track, to: 0, live: live && was == .running, duration: Motion.crossFade)
            fade(progress, to: 0, live: live && was == .running, duration: Motion.crossFade)
            fade(dot, to: 1, live: live && was == .running, duration: Motion.crossFade)
            if was == .none { fade(layer, to: 1, live: live, duration: Motion.crossFade) }
        }
    }

    private func fade(_ target: CALayer, to value: Float, live: Bool, duration: TimeInterval) {
        if live {
            Motion.fade(target, to: value, duration: duration)
        } else {
            target.removeAnimation(forKey: "opacity")
            target.opacity = value
        }
    }

    private func setStrokeEnd(_ value: CGFloat, live: Bool) {
        let from = progress.presentation()?.strokeEnd ?? progress.strokeEnd
        progress.strokeEnd = value
        guard live, abs(from - value) > 0.001 else {
            progress.removeAnimation(forKey: "strokeEnd")
            return
        }
        let ease = CABasicAnimation(keyPath: "strokeEnd")
        ease.fromValue = from
        ease.toValue = value
        ease.duration = 0.2
        ease.timingFunction = CAMediaTimingFunction(name: .easeOut)
        progress.add(ease, forKey: "strokeEnd")
    }

    private func spin() {
        guard progress.animation(forKey: Self.spinKey) == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = turn
        spin.duration = 1
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        progress.add(spin, forKey: Self.spinKey)
    }

    private func stopSpinning() {
        progress.removeAnimation(forKey: Self.spinKey)
    }
}
