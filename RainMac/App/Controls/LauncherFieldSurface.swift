// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The launcher field's surface (`mac-controls`), shared by the address field and the palettes:
/// card ground, a hairline and a soft shadow (Search's `Omnibox`), radius 14.
final class LauncherFieldSurface: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("LauncherFieldSurface is created in code") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        let dark = SidebarAppearance.isDark
        let radius = ChromeTokens.Arc.fieldRadius
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.cornerRadius = radius
        layer.backgroundColor = ChromeTokens.Arc.cardGround.color(dark: dark).cgColor
        layer.borderWidth = 1
        layer.borderColor = ChromeTokens.Arc.hairline.color(dark: dark).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = SidebarAppearance.reduceTransparency ? 0 : ChromeTokens.Arc.fieldShadowOpacity
        layer.shadowRadius = ChromeTokens.Arc.fieldShadowRadius
        layer.shadowOffset = CGSize(width: 0, height: -ChromeTokens.Arc.fieldShadowY)
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }
    override func layout() { super.layout(); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// The launcher field's editor settings, shared by the address field and the palettes: a query
/// is never rewritten (no spelling fixes, replacements, smart quotes or dashes, predictions or
/// Writing Tools).
enum LauncherFieldEditor {
    static func configure(_ editor: NSTextView) {
        editor.isFieldEditor = true
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.enabledTextCheckingTypes = 0
        editor.isAutomaticTextCompletionEnabled = false
        editor.smartInsertDeleteEnabled = false
        if #available(macOS 14.0, *) { editor.inlinePredictionType = .no }
        if #available(macOS 15.0, *) { editor.writingToolsBehavior = .none }
    }
}
