// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Rain's icon button (`mac-controls` slice 2): the sidebar band's doors, the footer, the
/// session header, the Now Playing card, the address field's controls and Find's arrows.
/// Square, radius 9, clear at rest; the hover wash comes at once and leaves over 0.15 s; a
/// press darkens it and gives to 0.97; the system focus ring takes its shape. An `NSButton`,
/// so VoiceOver, Full Keyboard Access and `performClick` stay native.
@MainActor
class ChromeButton: NSButton {
    /// Where the button sits, which picks its washes: the sidebar column's opaque greys, or
    /// ink at an alpha on a material or the card.
    enum Zone { case column, surface }

    var zone: Zone = .surface { didSet { applyWash() } }
    /// Shown as chosen (the Library while it's open): the pressed wash stays.
    var marksSelected = false {
        didSet {
            guard marksSelected != oldValue else { return }
            showWash(washShown)
            needsDisplay = true
        }
    }
    /// In a capsule bar the wash nests in the bar's ends: round, not radius 9 (`mac-controls` D6f).
    var nestsInCapsule = false { didSet { if nestsInCapsule != oldValue { needsLayout = true } } }
    var onFocusChange: (() -> Void)?
    private(set) var hasKeyboardFocus = false

    /// The tooltip's name. With `shortcutAction`, the tooltip also names the menu command's
    /// key as the main menu has it now: "Reload Page (⌘R)".
    var toolTipTitle: String? { didSet { if toolTipTitle != oldValue { refreshToolTip() } } }
    var shortcutAction: Selector? { didSet { if shortcutAction != oldValue { refreshToolTip() } } }

    private let wash = CALayer()
    /// The tooltip came from `toolTipTitle`, so clearing the title clears it. A tooltip set
    /// directly (`toolTip = …`) is the site's own and stays.
    private var managesToolTip = false
    private var hovering = false
    private var pressing = false
    /// A click is being tracked: the give comes from `mouseDown`, not again from `highlight`.
    private var tracking = false
    private var hoverArea: NSTrackingArea?
    /// The wash shows (hover, press or selection); tests read it.
    var isWashShown: Bool { wash.opacity > 0 }

    static func symbol(_ name: String, label: String, pointSize: CGFloat = 15, weight: NSFont.Weight = .regular) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isBordered = false
        setButtonType(.momentaryPushIn)
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        focusRingType = .default
        wash.opacity = 0
    }

    /// Both parts of the tooltip at once, so it is set a single time.
    func setToolTip(title: String, shortcutAction action: Selector?) {
        guard title != toolTipTitle || action != shortcutAction else { return }
        shortcutAction = action
        toolTipTitle = title
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    private var washColor: NSColor {
        let dark = SidebarAppearance.isDark
        let strong = pressing || marksSelected
        switch zone {
        case .column: return (strong ? ChromeTokens.Arc.rowWash : ChromeTokens.Arc.rowHoverWash).color(dark: dark)
        case .surface: return ChromeTokens.Control.wash(strong ? .pressed : .hover, dark: dark)
        }
    }

    /// 1 pt in; a button not yet laid out (zero size) gets an empty rect, never a null one.
    private var washRect: NSRect { Motion.inset(bounds, dx: 1, dy: 1) }

    private var washRadius: CGFloat {
        nestsInCapsule ? min(washRect.width, washRect.height) / 2 : ChromeTokens.Control.radius
    }

    override func layout() {
        super.layout()
        if wash.superlayer == nil, let layer {
            wash.zPosition = -1
            wash.cornerCurve = .continuous
            layer.addSublayer(wash)
        }
        Motion.setFrame(wash, washRect)
        wash.cornerRadius = washRadius
        applyWash()
    }

    private func applyWash() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance { wash.backgroundColor = washColor.cgColor }
        CATransaction.commit()
    }

    /// The wash shows at once and leaves from what is on screen.
    private func showWash(_ shown: Bool) {
        applyWash()
        let opacity: Float = shown ? 1 : 0
        guard abs(wash.opacity - opacity) > 0.001 else { return }
        let animated = !shown && (Motion.animates(self) || Motion.crossFades(self))
        Motion.fade(wash, to: opacity, duration: animated ? 0.15 : 0)
    }

    private var washShown: Bool { isEnabled && (hovering || pressing) || marksSelected }

    override var isEnabled: Bool { didSet { showWash(washShown) } }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        refreshToolTip()
        showWash(washShown)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        showWash(washShown)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return super.mouseDown(with: event) }
        pressing = true
        tracking = true
        showWash(true)
        give(true)
        defer {
            pressing = false
            tracking = false
            showWash(washShown)
            give(false)
        }
        super.mouseDown(with: event)
    }

    /// `performClick` (Space or Return with keyboard focus) highlights without a mouse.
    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        if !tracking { give(flag) }
    }

    /// A one-off swell that draws the eye (a download starting, `mac-download-feedback`): the glyph
    /// grows to `peak` over `up` and settles back over `down`, while the wash keeps its size. It
    /// starts from the scale on screen, so a held button doesn't jump, and a press during it takes
    /// over from where it is.
    func pulse(peak: CGFloat, up: TimeInterval, down: TimeInterval) {
        guard let layer, Motion.animates(self), up + down > 0 else { return }
        ChromeTokens.centerScalePivot(self)
        let base = (layer.presentation()?.value(forKeyPath: "transform.scale") as? NSNumber)
            .map { CGFloat($0.doubleValue) } ?? 1
        func swell(_ values: [CGFloat]) -> CAKeyframeAnimation {
            let swell = CAKeyframeAnimation(keyPath: "transform.scale")
            swell.values = values
            swell.keyTimes = [0, NSNumber(value: up / (up + down)), 1]
            swell.duration = up + down
            swell.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
            swell.preferredFrameRateRange = Motion.frameRate
            return swell
        }
        let model = (layer.value(forKeyPath: "transform.scale") as? NSNumber).map { CGFloat($0.doubleValue) } ?? 1
        layer.add(swell([base, model * peak, model]), forKey: "rain.pulse")
        wash.add(swell([1, 1 / peak, 1]), forKey: "rain.pulse")
    }

    /// Search's give: down to 0.97 quickly, back on the settle spring.
    private func give(_ pressed: Bool) {
        guard let layer, Motion.animates(self) else { return }
        ChromeTokens.centerScalePivot(self)
        Motion.move(layer, "transform.scale", to: pressed ? ChromeTokens.Control.pressScale : 1,
                    pressed ? Motion.Spring(duration: Motion.feedback, bounce: 0) : .settle, key: "rain.press")
    }

    /// Only its own area changes; AppKit's (tooltips) stay.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovering = false
        pressing = false
        showWash(washShown)
        refreshToolTip()
        needsLayout = true
    }

    /// Hidden under the pointer, it never hears the pointer leave.
    override func viewDidHide() {
        super.viewDidHide()
        hovering = false
        showWash(washShown)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyWash()
    }

    override var focusRingMaskBounds: NSRect { washRect }

    override func drawFocusRingMask() {
        let radius = washRadius
        NSBezierPath(roundedRect: washRect, xRadius: radius, yRadius: radius).fill()
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        hasKeyboardFocus = true
        onFocusChange?()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        hasKeyboardFocus = false
        onFocusChange?()
        return true
    }

    private func refreshToolTip() {
        guard let toolTipTitle else {
            if managesToolTip {
                toolTip = nil
                managesToolTip = false
            }
            return
        }
        let keys = shortcutAction.flatMap { MenuShortcut.glyphs(action: $0) }
        let text = keys.map { "\(toolTipTitle) (\($0))" } ?? toolTipTitle
        managesToolTip = true
        // Setting a tooltip registers it again, which would restart one already showing.
        if toolTip != text { toolTip = text }
    }
}
