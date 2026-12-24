// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The quiet keycap (`mac-controls` D5): "⌥S", "esc", "↩" in a small rounded cap after a
/// button's title or in a footer.
enum Keycap {
    static func size(_ text: String) -> NSSize {
        let width = ceil((text as NSString).size(withAttributes: [.font: ChromeTokens.Control.keyFont]).width)
        return NSSize(width: max(ChromeTokens.Control.keyHeight, width + 2 * ChromeTokens.Control.keyPadding),
                      height: ChromeTokens.Control.keyHeight)
    }

    /// Draws the cap in the current context; the view's appearance must be the drawing one.
    /// `ink` replaces the secondary label colour where a surface has its own contrast-checked one.
    @MainActor static func draw(_ text: String, in rect: NSRect, dark: Bool, alpha: CGFloat = 1, ink: NSColor? = nil) {
        let radius = ChromeTokens.Control.radiusKey
        ChromeTokens.Control.keyFill(dark: dark).withAlphaComponent(ChromeTokens.Control.keyFill(dark: dark).alphaComponent * alpha)
            .setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: ChromeTokens.Control.keyFont,
            .foregroundColor: (ink ?? NSColor.secondaryLabelColor).withAlphaComponent(alpha),
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                withAttributes: attributes)
    }
}

/// A text button on a capsule bar or a chrome form such as the New Session page (`mac-controls`
/// D4, D6h): a 28 pt capsule with its title and, after it, a keycap for its key. An `NSButton`, so VoiceOver, Full Keyboard Access,
/// `performClick` and the system focus ring stay native; only the drawing is Rain's.
final class ChromeBarButton: NSButton {
    /// The key shown after the title ("⌥S", "esc", "↩").
    var key: String? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    /// The bar's one primary action has the rest wash; the others are clear until hovered.
    var isPrimary = false { didSet { needsDisplay = true } }
    /// A hint rather than an action: the title in the secondary ink.
    var isQuiet = false { didSet { needsDisplay = true } }
    /// Takes keyboard focus with Full Keyboard Access off too, for a form's Tab loop (the New
    /// Session page), as `SpaceKeyboardButton` does.
    var takesKeyboardFocus = false
    /// Drops the cap and sizes to the title alone; the tooltip still names the key. A pair
    /// sets it together where there's no room for both caps, so neither title is cut.
    var hidesKey = false { didSet { if hidesKey != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    private(set) var isHovering = false
    /// A click is being tracked: the give comes from `mouseDown`, not again from `highlight`.
    private var tracking = false
    private let titleFont = NSFont.systemFont(ofSize: ChromeTokens.Control.fontLabel)

    init(title: String, key: String?) {
        self.key = key
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        focusRingType = .default
        font = titleFont
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ChromeBarButton is created in code") }

    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    override var acceptsFirstResponder: Bool {
        takesKeyboardFocus ? isEnabled && !refusesFirstResponder : super.acceptsFirstResponder
    }

    /// The width with the title and the cap.
    var widthWithKey: CGFloat {
        let titleWidth = ceil((title as NSString).size(withAttributes: [.font: titleFont]).width)
        guard let key else { return 2 * ChromeTokens.Control.titlePadding + titleWidth }
        return ChromeTokens.Control.titlePadding + titleWidth + ChromeTokens.Control.gap + Keycap.size(key).width
            + ChromeTokens.Control.keyInset
    }

    /// The cap shows: the button has one, isn't told to hide it, and isn't squeezed below its
    /// title and cap (then it drops the cap rather than draw it over the title). Tests read it.
    var isShowingKey: Bool { key != nil && !hidesKey && bounds.width >= widthWithKey - 0.5 }

    override var isEnabled: Bool { didSet { needsDisplay = true } }

    /// Redrawn on resize: the cap comes and goes with the width.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let titleWidth = ceil((title as NSString).size(withAttributes: [.font: titleFont]).width)
        let width = key != nil && !hidesKey ? widthWithKey : 2 * ChromeTokens.Control.titlePadding + titleWidth
        return NSSize(width: width, height: ChromeTokens.Control.regular)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = SidebarAppearance.isDark
        let radius = bounds.height / 2
        let step: ChromeTokens.Control.Wash? = if isEnabled && isHighlighted { .pressed }
            else if isEnabled && isHovering { .hover }
            else if isPrimary { .rest }
            else { nil }
        if let step {
            ChromeTokens.Control.wash(step, dark: dark).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        let alpha = isEnabled ? 1 : ChromeTokens.Control.disabledAlpha
        let attributes: [NSAttributedString.Key: Any] = [
            .font: titleFont,
            .foregroundColor: (isQuiet ? NSColor.secondaryLabelColor : NSColor.labelColor).withAlphaComponent(alpha),
        ]
        let size = (title as NSString).size(withAttributes: attributes)
        if key != nil, !isShowingKey {
            // Without its cap the title is centred, and truncated if it still doesn't fit.
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = .center
            var truncated = attributes
            truncated[.paragraphStyle] = paragraph
            let padding = min(ChromeTokens.Control.gap, bounds.width / 4)
            (title as NSString).draw(in: NSRect(x: padding, y: (bounds.height - size.height) / 2,
                                                width: max(0, bounds.width - 2 * padding), height: size.height),
                                     withAttributes: truncated)
            return
        }
        (title as NSString).draw(at: NSPoint(x: ChromeTokens.Control.titlePadding, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
        if let key {
            let cap = Keycap.size(key)
            let rect = NSRect(x: bounds.width - ChromeTokens.Control.keyInset - cap.width,
                              y: (bounds.height - cap.height) / 2, width: cap.width, height: cap.height)
            Keycap.draw(key, in: rect, dark: dark, alpha: alpha)
        }
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }

    /// A click tracks through the cell, so the give starts here; `highlight(_:)` covers
    /// `performClick` (Space or Return with keyboard focus).
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return super.mouseDown(with: event) }
        tracking = true
        give(true)
        super.mouseDown(with: event)
        tracking = false
        give(false)
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
        if !tracking { give(flag) }
    }

    /// Search's give: down to 0.97 quickly, back on the settle spring.
    private func give(_ pressed: Bool) {
        guard let layer, Motion.animates(self) else { return }
        ChromeTokens.centerScalePivot(self)
        Motion.move(layer, "transform.scale", to: pressed ? ChromeTokens.Control.pressScale : 1,
                    pressed ? Motion.Spring(duration: Motion.feedback, bounce: 0) : .settle, key: "rain.press")
    }

    /// Hidden under the pointer (New Session… swaps the bar's contents), it never hears the
    /// pointer leave.
    override func viewDidHide() {
        super.viewDidHide()
        isHovering = false
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        // The wash leaves over 0.15 s, as the sidebar's buttons' does.
        if Motion.animates(self) || Motion.crossFades(self) { Motion.crossFadeContents(of: self, duration: 0.15) }
        needsDisplay = true
    }
}
