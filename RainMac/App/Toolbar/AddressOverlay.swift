// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// The resting field's breath follows Search's `Omnibox.swift` `Breath`
// (https://github.com/driceroland/Search at 24f0d6ec), rebuilt here:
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

import AppKit
import QuartzCore

/// Where the window's one address field is (`mac-card-chrome` D4): away, raised over the
/// active pane (with a cover over a loaded page), or resting on a blank New Tab. It lives in
/// the page host above the panes, so the tab overview, the Library and a fold all treat it
/// as part of the page.
@MainActor
final class AddressOverlayView: NSView {
    enum Presentation: Equatable {
        case away
        case raised(cover: Bool)
        case resting
        /// At the head of a blank New Tab in the Start Page style (`mac-new-tab-page` D2).
        case docked

        /// The field sits on a blank New Tab instead of rising over a page.
        var isRestingOnNewTab: Bool { self == .resting || self == .docked }
    }

    let address: ToolbarAddressView
    private let cover = AddressCoverView()
    private let breath = AddressBreathView()
    static let privateNoteText = "Tabs and browsing data aren't kept after all private windows close."
    private let privateNote = NSTextField(wrappingLabelWithString: AddressOverlayView.privateNoteText)
    private(set) var presentation: Presentation = .away
    private var transition = MotionGeneration()
    /// The active pane in this view's coordinates; the field centres on it and the cover fills it.
    var paneFrame: NSRect = .zero { didSet { if paneFrame != oldValue { needsLayout = true } } }
    var coverColor: NSColor = .textBackgroundColor { didSet { cover.color = coverColor } }
    var showsPrivateNote = false { didSet { if showsPrivateNote != oldValue { updateDecorations() } } }
    var onCoverClick: (() -> Void)? {
        get { cover.onClick }
        set { cover.onClick = newValue }
    }

    init(address: ToolbarAddressView) {
        self.address = address
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        privateNote.font = .systemFont(ofSize: 12)
        privateNote.alignment = .center
        privateNote.textColor = ChromeTokens.Arc.muted.dynamic
        privateNote.setAccessibilityIdentifier("addressField.privateNote")
        for view in [cover, breath, address, privateNote] as [NSView] {
            view.wantsLayer = true
            addSubview(view)
        }
        cover.isHidden = true
        breath.isHidden = true
        privateNote.isHidden = true
        setAccessibilityChildren([address])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("AddressOverlayView is created in code") }

    /// Centred on the active pane, a little above its middle, never wider than the pane allows.
    /// Docked, its top edge sits a fixed distance below the pane's top.
    var fieldFrame: NSRect {
        let pane = paneFrame.isEmpty ? bounds : paneFrame
        let rect = Self.fieldFrame(in: pane, docked: presentation == .docked, flipped: isFlipped)
        return backingAlignedRect(rect, options: .alignAllEdgesNearest)
    }

    /// The field's rect in `pane`, shared with the overview's picture of a New Tab.
    static func fieldFrame(in pane: NSRect, docked: Bool, flipped: Bool) -> NSRect {
        let width = min(ChromeTokens.Arc.fieldWidth, max(0, pane.width - 2 * ChromeTokens.Arc.fieldMargin))
        let height = ChromeTokens.Arc.fieldHeight
        let y = docked
            ? (flipped ? pane.minY + NewTabTokens.fieldTop : pane.maxY - NewTabTokens.fieldTop - height)
            : (flipped ? pane.midY - ChromeTokens.Arc.fieldLift - height / 2 : pane.midY + ChromeTokens.Arc.fieldLift - height / 2)
        return NSRect(x: pane.midX - width / 2, y: y, width: width, height: height)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let field = fieldFrame
        if address.frame != field { address.frame = field }
        breath.frame = field
        cover.frame = paneFrame.isEmpty ? bounds : paneFrame
        privateNote.preferredMaxLayoutWidth = field.width
        let noteHeight = ceil(privateNote.intrinsicContentSize.height)
        privateNote.frame = NSRect(x: field.minX, y: field.minY - ChromeTokens.Arc.privateNoteGap - noteHeight,
                                   width: field.width, height: noteHeight)
        CATransaction.commit()
    }

    /// Only the field, and the cover while it shows, take clicks; beside them the page does.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard presentation != .away, let hit = super.hitTest(point) else { return nil }
        if hit === self || hit === breath || hit === privateNote { return nil }
        return hit
    }

    func setPresentation(_ new: Presentation, animated: Bool) {
        let old = presentation
        guard new != old else { return }
        presentation = new
        let token = transition.next()
        let motion = animated && (Motion.animates(self) || Motion.crossFades(self))
        updateDecorations()
        guard let layer else {
            isHidden = new == .away
            return
        }
        if new == .away {
            guard motion, !isHidden else {
                layer.removeAllAnimations()
                layer.opacity = 1
                isHidden = true
                return
            }
            let duration = Motion.crossFades(self) ? Motion.reduced : Motion.overlayOut
            Motion.fade(layer, to: 0, duration: duration) { [weak self] in
                guard let self, self.transition.isCurrent(token) else { return }
                self.isHidden = true
                self.layer?.opacity = 1
            }
            return
        }
        let arriving = old == .away || isHidden
        isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        guard motion, arriving else {
            layer.removeAnimation(forKey: "opacity")
            layer.opacity = 1
            return
        }
        // Enter: the overlay fades in and the field grows from 0.97 on the settle spring;
        // under Reduce Motion only the fade.
        layer.opacity = 0
        Motion.fade(layer, to: 1, duration: Motion.crossFades(self) ? Motion.reduced : Motion.overlayIn)
        if Motion.animates(self), let fieldLayer = address.layer {
            let bounds = fieldLayer.bounds
            let scale = ChromeTokens.Arc.breathScale.lowerBound
            var from = CATransform3DMakeScale(scale, scale, 1)
            from.m41 = (1 - scale) * bounds.width * (0.5 - fieldLayer.anchorPoint.x)
            from.m42 = (1 - scale) * bounds.height * (0.5 - fieldLayer.anchorPoint.y)
            let spring = CASpringAnimation(perceptualDuration: Motion.Spring.settle.duration,
                                           bounce: Motion.Spring.settle.bounce)
            spring.keyPath = "transform"
            spring.fromValue = NSValue(caTransform3D: from)
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            spring.duration = spring.settlingDuration
            spring.preferredFrameRateRange = Motion.frameRate
            fieldLayer.add(spring, forKey: "address.enter")
        }
    }

    private func updateDecorations() {
        let covered: Bool
        if case .raised(cover: true) = presentation { covered = true } else { covered = false }
        let resting = presentation == .resting
        cover.isHidden = !covered
        breath.isHidden = !resting
        privateNote.isHidden = !(presentation.isRestingOnNewTab && showsPrivateNote)
        setAccessibilityChildren(privateNote.isHidden ? [address] : [address, privateNote])
        breath.breathes = resting
    }
}

/// Dims the active pane while the field is raised; a click on it puts the field away.
@MainActor
private final class AddressCoverView: NSView {
    var onClick: (() -> Void)?
    var color: NSColor = .textBackgroundColor { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("AddressCoverView is created in code") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        var cg = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cg = color.withAlphaComponent(ChromeTokens.Arc.fieldCoverAlpha).cgColor
        }
        layer?.backgroundColor = cg
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func scrollWheel(with event: NSEvent) {}
}

/// A slow, faint breath under the resting field: an ink shadow scaled and faded by Core
/// Animation in the render server, so an idle New Tab costs the app nothing. It holds still
/// under Reduce Motion and while the window isn't key.
@MainActor
private final class AddressBreathView: NSView {
    private let glow = CALayer()
    private var displayObserver: NSObjectProtocol?
    private var windowObservers: [NSObjectProtocol] = []
    var breathes = false { didSet { if breathes != oldValue { refreshBreath() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        glow.shadowOpacity = ChromeTokens.Arc.breathOpacity
        glow.shadowOffset = .zero
        glow.shadowRadius = ChromeTokens.Arc.breathRadius
        layer?.addSublayer(glow)
        setAccessibilityElement(false)
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshBreath() } }
    }
    required init?(coder: NSCoder) { fatalError("AddressBreathView is created in code") }
    deinit {
        if let displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayObserver) }
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        windowObservers.forEach { center.removeObserver($0) }
        windowObservers = []
        if let window {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                windowObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshBreath() }
                })
            }
        }
        refreshBreath()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.bounds = bounds
        glow.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let corner = ChromeTokens.Arc.breathCorner
        glow.shadowPath = CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glow.shadowColor = ChromeTokens.Arc.ink.color(dark: SidebarAppearance.isDark).cgColor
        }
        CATransaction.commit()
        refreshBreath()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    /// Breathes only while shown in a key window with motion allowed; otherwise holds at full.
    func refreshBreath() {
        let moving = breathes && window?.isKeyWindow == true && Motion.animates(self)
        if !moving {
            glow.removeAnimation(forKey: "breath")
            return
        }
        guard glow.animation(forKey: "breath") == nil else { return }
        let scale = ChromeTokens.Arc.breathScale
        let size = CABasicAnimation(keyPath: "transform.scale")
        size.fromValue = scale.lowerBound
        size.toValue = scale.upperBound
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = ChromeTokens.Arc.breathFadeFrom
        fade.toValue = 1.0
        let both = CAAnimationGroup()
        both.animations = [size, fade]
        both.duration = ChromeTokens.Arc.breathPeriod
        both.autoreverses = true
        both.repeatCount = .infinity
        both.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // A slow breath needs few frames.
        both.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 20)
        glow.add(both, forKey: "breath")
    }
}
