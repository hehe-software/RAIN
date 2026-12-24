// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// A stock text field made as tall as the bar's buttons (`mac-controls` D4): its text stays
/// in the middle of the 28 pt capsule, both drawn and while editing. The pick bar's name, the
/// sidebar's renames and the New Session page's name use it (D6h).
final class ChromeBarField: NSTextField {
    override class var cellClass: AnyClass? {
        get { CenteredFieldCell.self }
        set { _ = newValue }
    }

    /// The small field: the rounded bezel, a capsule on macOS 26, and the system focus ring.
    /// `font` is the field's own (13) or, for a rename, the label's, so the name keeps its size.
    func useSmallFieldLook(font: NSFont = .systemFont(ofSize: ChromeTokens.Control.fontLabel)) {
        self.font = font
        controlSize = .large
        isBezeled = true
        bezelStyle = .roundedBezel
        if #available(macOS 26.1, *) { borderShape = .capsule }
        focusRingType = .default
        // One line that scrolls, never wrapping out of the capsule.
        usesSingleLineMode = true
        cell?.wraps = false
        cell?.isScrollable = true
    }

    /// The x for this field's frame that puts its text's drawing rect at `x`, so a rename's
    /// text stays where a label's was and the bezel grows around it. A label's drawing rect
    /// starts at its text; a button's title has no inset, so pass its x less 2.
    func frameX(forDrawingRectAt x: CGFloat, height: CGFloat) -> CGFloat {
        x - (cell?.drawingRect(forBounds: NSRect(x: 0, y: 0, width: 200, height: height)).minX ?? 0)
    }
}

private final class CenteredFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let base = super.drawingRect(forBounds: rect)
        guard let font else { return base }
        let line = ceil(font.ascender - font.descender + font.leading)
        guard base.height > line else { return base }
        return NSRect(x: base.minX, y: base.minY + floor((base.height - line) / 2), width: base.width, height: line)
    }
}
