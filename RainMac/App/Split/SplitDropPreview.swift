// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore

/// The neutral outline that marks where a dragged tab will land (`mac-sidebar-drag-split` D6, D8):
/// a faint grey fill that darkens a white page and lifts a dark one, and a two-tone rim, one tone
/// of which always contrasts with the page. No session or accent colour.
@MainActor
enum DropOutline {
    struct Style {
        let fill: NSColor
        let outer: NSColor
        let inner: NSColor
        let width: CGFloat
    }

    /// The rim carries it; the fill only hints at the area. Increase Contrast and Reduce
    /// Transparency strengthen the rim and the fill, which stays translucent so the page shows.
    static var style: Style {
        let workspace = NSWorkspace.shared
        let strong = workspace.accessibilityDisplayShouldIncreaseContrast || workspace.accessibilityDisplayShouldReduceTransparency
        return Style(fill: NSColor(white: 0.5, alpha: strong ? 0.24 : 0.07),
                     outer: NSColor(white: 0, alpha: strong ? 0.6 : 0.30),
                     inner: NSColor(white: 1, alpha: strong ? 1 : 0.55),
                     width: strong ? 1.5 : 1)
    }
}

/// The page's landing outline. Its frame is the frame the dropped page will take; the plate sits
/// `inset` inside it, its corners concentric with the page card's. Built from plain layer-backed
/// views so a frame change inside `Motion.animate` glides every rim with it.
final class SplitDropPreview: NSView {
    static let inset: CGFloat = 3
    private let plate = OutlineLayerView()
    private let rim = OutlineLayerView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
        addSubview(plate)
        plate.addSubview(rim)
        placeLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let style = DropOutline.style
        effectiveAppearance.performAsCurrentDrawingAppearance {
            plate.paint(fill: style.fill, border: style.outer, width: style.width)
            rim.paint(fill: nil, border: style.inner, width: style.width)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Picks up accessibility display changes made since the last drag.
    func refreshStyle() {
        placeLayers()
        needsDisplay = true
    }

    /// Inside `Motion.animate` (implicit animation on) these frames glide with the preview's.
    private func placeLayers() {
        let inset = Self.inset
        let width = DropOutline.style.width
        plate.frame = CGRect(x: inset, y: inset, width: max(0, bounds.width - 2 * inset),
                             height: max(0, bounds.height - 2 * inset))
        plate.radius = max(0, ChromeTokens.radiusCard - inset)
        rim.frame = CGRect(x: width, y: width, width: max(0, plate.bounds.width - 2 * width),
                           height: max(0, plate.bounds.height - 2 * width))
        rim.radius = max(0, plate.radius - width)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeLayers()
    }
}

/// A view whose own layer is a rounded plate, so its corners and border follow animated bounds.
private final class OutlineLayerView: NSView {
    var radius: CGFloat = 0 { didSet { layer?.cornerRadius = radius } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func paint(fill: NSColor?, border: NSColor, width: CGFloat) {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = fill?.cgColor
        layer.borderColor = border.cgColor
        layer.borderWidth = width
        layer.cornerRadius = radius
        CATransaction.commit()
    }
}

/// A small capsule at the bottom of the page under the pointer, saying why a tab that could
/// otherwise drop can't land there (`mac-sidebar-drag-split` D7).
final class SplitDropNote: NSView {
    enum Kind: String {
        case full = "Up to four pages in a split"
        case noRoom = "No room to split this page"
    }
    static let height: CGFloat = 24
    static let bottomInset: CGFloat = 16
    private static let padding: CGFloat = 12
    private let label = NSTextField(labelWithString: Kind.full.rawValue)
    private(set) var kind = Kind.full

    func show(_ kind: Kind) {
        self.kind = kind
        label.stringValue = kind.rawValue
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Self.height / 2
        layer?.cornerCurve = .continuous
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor(white: 0, alpha: 0.72).cgColor
    }

    /// Its frame centred at the bottom of `pane` (a flipped canvas), kept inside `bounds`.
    func frame(under pane: CGRect, in bounds: CGRect) -> CGRect {
        // The label's cell draws 2 pt inside its frame on each side.
        let text = ceil(label.intrinsicContentSize.width) + 4
        let width = max(0, min(bounds.width - 2 * Self.padding, text + 2 * Self.padding))
        let x = min(max(pane.midX - width / 2, bounds.minX + Self.padding), bounds.maxX - Self.padding - width)
        return CGRect(x: x, y: pane.maxY - Self.bottomInset - Self.height, width: width, height: Self.height).integral
    }

    /// A frame change resizes no subview by itself (no constraints here): place the label now.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(x: Self.padding, y: (bounds.height - height) / 2,
                             width: max(0, bounds.width - 2 * Self.padding), height: height)
    }
}
