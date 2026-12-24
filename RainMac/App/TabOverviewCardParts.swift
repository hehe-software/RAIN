// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore

/// Glass on macOS 26, the popover material before it. Both turn opaque under Reduce
/// Transparency on their own (`mac-tab-overview`: the card's close and the drop's side glyph).
@MainActor
enum OverviewGlass {
    static func make() -> NSView {
        if #available(macOS 26.0, *) { return NSGlassEffectView() }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.masksToBounds = true
        effect.layer?.cornerCurve = .continuous
        return effect
    }

    static func setContent(_ content: NSView, of surface: NSView) {
        if #available(macOS 26.0, *), let glass = surface as? NSGlassEffectView {
            glass.contentView = content
            return
        }
        surface.addSubview(content)
    }

    static func round(_ surface: NSView, radius: CGFloat) {
        if #available(macOS 26.0, *), let glass = surface as? NSGlassEffectView {
            glass.cornerRadius = radius
            return
        }
        surface.layer?.cornerRadius = radius
    }
}

/// The picture's shadow: a small pre-rendered image, stretched by its centre (nine-slice) to
/// the picture's size and shared by every card. CA layer shadows didn't draw inside the
/// overview's grid at all, and an image also costs no offscreen pass per card while scrolling.
@MainActor
final class OverviewShadowView: NSView {
    struct Style: Hashable {
        let blur: CGFloat
        let offsetY: CGFloat
        let alpha: CGFloat
    }

    /// Room around the picture for the blur and the offset.
    static let margin: CGFloat = 40
    var style = Style(blur: 3, offsetY: 1, alpha: 0.12) { didSet { if style != oldValue { needsDisplay = true } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsDisplay = true }

    override func updateLayer() {
        guard let layer else { return }
        let scale = window?.backingScaleFactor ?? 2
        let slice = Self.image(style, scale: scale)
        layer.contents = slice.image
        layer.contentsScale = scale
        layer.contentsGravity = .resize
        layer.contentsCenter = slice.center
    }

    private static var cache: [Style: [CGFloat: (image: CGImage, center: CGRect)]] = [:]

    /// A rounded rect's shadow alone (the shape is drawn off the canvas), with a 2 pt stretchable
    /// middle between its corners.
    private static func image(_ style: Style, scale: CGFloat) -> (image: CGImage?, center: CGRect) {
        if let cached = cache[style]?[scale] { return cached }
        let radius = ChromeTokens.radiusCard
        let side = margin * 2 + radius * 2 + 2
        let pixels = Int(ceil(side * scale))
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (nil, .zero) }
        context.scaleBy(x: scale, y: scale)
        let shape = CGRect(x: margin, y: margin, width: radius * 2 + 2, height: radius * 2 + 2)
        let away: CGFloat = 4_000
        // Offsets and blur are in device pixels, and down is −y in this unflipped bitmap.
        context.setShadow(offset: CGSize(width: away * scale, height: -style.offsetY * scale), blur: style.blur * scale,
                          color: NSColor.black.withAlphaComponent(style.alpha).cgColor)
        context.addPath(CGPath(roundedRect: shape.offsetBy(dx: -away, dy: 0), cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.setFillColor(NSColor.black.cgColor)
        context.fillPath()
        let center = CGRect(x: (margin + radius) / side, y: (margin + radius) / side, width: 2 / side, height: 2 / side)
        let result = (context.makeImage(), center)
        if let image = result.0 { cache[style, default: [:]][scale] = (image, center) }
        return result
    }
}

/// Dark glass with a white ×, whatever the window's appearance, so it reads on a white page as
/// on a dark one (Safari's tab overview, Mission Control). The glass is made on first hover.
@MainActor
final class OverviewCloseButton: NSButton {
    static let circle: CGFloat = 20
    static let hitSize: CGFloat = 28
    private var surface: NSView?
    private let glyph = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        glyph.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        glyph.contentTintColor = .white
        glyph.imageScaling = .scaleNone
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    func prepareSurface() {
        guard surface == nil else { return }
        let glass = OverviewGlass.make()
        glass.setAccessibilityElement(false)
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
            glass.tintColor = NSColor.black.withAlphaComponent(0.3)
        }
        glyph.removeFromSuperview()
        addSubview(glass)
        OverviewGlass.setContent(glyph, of: glass)
        surface = glass
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let side = Self.circle
        let circle = NSRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        if let surface {
            surface.frame = circle
            OverviewGlass.round(surface, radius: side / 2)
            glyph.frame = surface.bounds
        } else {
            glyph.frame = circle
        }
    }

    override func highlight(_ flag: Bool) {
        glyph.alphaValue = flag ? 0.55 : 1
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }
}

/// A rounded stroke that never takes the pointer: the current tab's inner ring and the
/// keyboard focus ring outside the picture.
@MainActor
final class OverviewRingView: NSView {
    var color: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    var lineWidth: CGFloat = 2 { didSet { if lineWidth != oldValue { needsLayout = true; needsDisplay = true } } }
    var radius: CGFloat = 10 { didSet { if radius != oldValue { needsLayout = true } } }
    private let shape = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(shape)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            shape.strokeColor = color.cgColor
        }
        shape.fillColor = nil
        shape.lineWidth = lineWidth
        CATransaction.commit()
        layoutShape()
    }

    override func layout() { super.layout(); layoutShape() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    /// The stroke lies inside the bounds; `radius` is the outer edge's.
    private func layoutShape() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        let inner = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        let corner = max(0, min(radius - lineWidth / 2, inner.width / 2, inner.height / 2))
        shape.path = inner.width > 0 && inner.height > 0
            ? CGPath(roundedRect: inner, cornerWidth: corner, cornerHeight: corner, transform: nil) : nil
        CATransaction.commit()
    }
}

/// Where a dragged tab lands on a card: the page's own drop wash (accent fill and stroke,
/// radius 9) over one half, with a glass side glyph in its middle.
@MainActor
final class OverviewDropWash: NSView {
    var leading = true { didSet { if leading != oldValue { updateSymbol() } } }
    /// The page's landing outline (`mac-sidebar-drag-split` D8): a faint grey fill and a two-tone rim.
    private let shape = CAShapeLayer()
    private let innerRim = CAShapeLayer()
    private let badge = OverviewGlass.make()
    private let symbol = NSImageView()
    static let badgeSide: CGFloat = 32

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(shape)
        layer?.addSublayer(innerRim)
        symbol.contentTintColor = .labelColor
        symbol.imageScaling = .scaleNone
        addSubview(badge)
        OverviewGlass.setContent(symbol, of: badge)
        setAccessibilityElement(false)
        updateSymbol()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateSymbol() {
        let name = leading ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled"
        symbol.image = (NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil))?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
    }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let style = DropOutline.style
        effectiveAppearance.performAsCurrentDrawingAppearance {
            shape.fillColor = style.fill.cgColor
            shape.strokeColor = style.outer.cgColor
            innerRim.fillColor = nil
            innerRim.strokeColor = style.inner.cgColor
        }
        shape.lineWidth = style.width
        innerRim.lineWidth = style.width
        CATransaction.commit()
        layoutShape()
    }

    override func layout() {
        super.layout()
        layoutShape()
        let side = Self.badgeSide
        badge.frame = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        OverviewGlass.round(badge, radius: side / 2)
        symbol.frame = badge.bounds
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    private func layoutShape() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        innerRim.frame = bounds
        // Each stroke sits wholly inside the last: the dark rim outside, the light one within.
        let width = DropOutline.style.width
        let outer = bounds.insetBy(dx: width / 2, dy: width / 2)
        let inner = bounds.insetBy(dx: width * 1.5, dy: width * 1.5)
        shape.path = outer.width > 0 && outer.height > 0
            ? CGPath(roundedRect: outer, cornerWidth: 9 - width / 2, cornerHeight: 9 - width / 2, transform: nil) : nil
        innerRim.path = inner.width > 0 && inner.height > 0
            ? CGPath(roundedRect: inner, cornerWidth: 9 - width * 1.5, cornerHeight: 9 - width * 1.5, transform: nil) : nil
        CATransaction.commit()
    }
}

/// The selected mark: a disc in the selection colour with a white check (`mac-tab-selection` D8).
@MainActor
final class OverviewCheckBadge: NSView {
    /// The view: the 24 pt disc with room for its shadow (`mac-tab-selection` D8).
    static let side: CGFloat = 28
    static let disc: CGFloat = 24
    /// From the picture's bottom-trailing corner to the disc.
    static let inset: CGFloat = 8

    private var observers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(false)
        // Drawn in `draw(_:)`: an accent or Increase Contrast change redraws it.
        let redraw: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        observers = [
            NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main, using: redraw),
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                              object: nil, queue: .main, using: redraw),
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// One solid disc in the selection colour with a white check and a soft shadow, so it reads
    /// on white and dark pictures with every accent. Nothing is drawn behind it: the white disc
    /// that used to sit under the symbol showed as a ring.
    override func draw(_ dirtyRect: NSRect) {
        let side = Self.disc
        let disc = NSRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2 + 0.5, width: side, height: side)
        let circle = NSBezierPath(ovalIn: disc)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        NSColor.selectedContentBackgroundColor.setFill()
        circle.fill()
        NSGraphicsContext.restoreGraphicsState()
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            let edge = NSBezierPath(ovalIn: disc.insetBy(dx: 0.5, dy: 0.5))
            edge.lineWidth = 1
            NSColor.labelColor.withAlphaComponent(0.5).setStroke()
            edge.stroke()
        }
        guard let check = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                .applying(.init(paletteColors: [.white]))) else { return }
        let size = check.size
        check.draw(in: NSRect(x: disc.midX - size.width / 2, y: disc.midY - size.height / 2,
                              width: size.width, height: size.height))
    }
}

/// One page's picture in a card: its snapshot, or a quiet placeholder with the favicon on a
/// tile and the host under it. A split's card holds one per pane.
@MainActor
final class OverviewPaneView: NSView {
    let id: UUID
    private(set) var image: NSImage?
    private var planes: [OverviewImagePlane] = []
    private let fill = NSView()
    private let tile = NSView()
    let icon = PageSiteIcon()
    private let hostLabel = NSTextField(labelWithString: "")
    /// A split's pane: a smaller tile and no host.
    var compact = false { didSet { if compact != oldValue { needsLayout = true } } }
    private var background: NSColor?

    init(id: UUID) {
        self.id = id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        for child in [fill, tile, icon, hostLabel] as [NSView] {
            child.wantsLayer = true
            child.setAccessibilityElement(false)
            addSubview(child)
        }
        tile.layer?.cornerCurve = .continuous
        hostLabel.alignment = .center
        hostLabel.lineBreakMode = .byTruncatingMiddle
        hostLabel.textColor = .secondaryLabelColor
        hostLabel.font = .systemFont(ofSize: 11)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var isFlipped: Bool { true }

    func set(host: String, isStartPage: Bool, favicon: NSImage?) {
        icon.host = host
        icon.isStartPage = isStartPage
        icon.image = isStartPage ? nil : favicon
        hostLabel.stringValue = isStartPage ? "" : host
    }

    func set(image: NSImage?, background: NSColor?, duration: TimeInterval) {
        self.background = background
        if self.image !== image {
            self.image = image
            let outgoing = planes
            if let image {
                let incoming = OverviewImagePlane(image: image)
                incoming.frame = OverviewImageFill.frame(for: image.size, in: bounds.size, flipped: true)
                incoming.setAccessibilityElement(false)
                addSubview(incoming)
                planes.append(incoming)
                incoming.layer?.opacity = 0
                if let layer = incoming.layer { Motion.fade(layer, to: 1, duration: duration) }
            }
            for old in outgoing {
                guard let layer = old.layer else { continue }
                Motion.fade(layer, to: 0, duration: duration) { [weak self, weak old] in
                    guard let old else { return }
                    old.removeFromSuperview()
                    self?.planes.removeAll { $0 === old }
                }
            }
        }
        let placeholder: Float = image == nil ? 1 : 0
        for child in [fill, tile, icon, hostLabel] as [NSView] {
            guard let layer = child.layer, layer.opacity != placeholder else { continue }
            Motion.fade(layer, to: placeholder, duration: duration)
        }
        applyColors()
    }

    func discard() {
        image = nil
        for plane in planes { plane.removeFromSuperview() }
        planes.removeAll()
        for child in [fill, tile, icon, hostLabel] as [NSView] { child.layer?.opacity = 1 }
    }

    func applyColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (image == nil ? NSColor.windowBackgroundColor : (background ?? .windowBackgroundColor)).cgColor
            fill.layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
            tile.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        }
    }

    override func layout() {
        super.layout()
        fill.frame = bounds
        for plane in planes { plane.frame = OverviewImageFill.frame(for: plane.image.size, in: bounds.size, flipped: true) }
        let side: CGFloat = compact ? 40 : 56
        let glyph: CGFloat = compact ? 24 : 32
        let hostHeight: CGFloat = compact || hostLabel.stringValue.isEmpty ? 0 : 14
        let group = side + (hostHeight > 0 ? 10 + hostHeight : 0)
        let top = (bounds.height - group) / 2
        tile.frame = NSRect(x: bounds.midX - side / 2, y: top, width: side, height: side)
        tile.layer?.cornerRadius = compact ? 10 : 13
        icon.frame = NSRect(x: tile.frame.midX - glyph / 2, y: tile.frame.midY - glyph / 2, width: glyph, height: glyph)
        hostLabel.isHidden = hostHeight == 0
        hostLabel.frame = NSRect(x: 12, y: tile.frame.maxY + 10, width: max(0, bounds.width - 24), height: hostHeight)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyColors() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyColors() }
}

/// The caption under a card's picture: the favicon (two, overlapped, for a split) and the title,
/// centred as a group; a selected card's title sits in the selection capsule (Finder).
@MainActor
final class OverviewCaption: NSView {
    let icons = [PageSiteIcon(), PageSiteIcon()]
    let title = NSTextField(labelWithString: "")
    private let capsule = NSView()
    var showsSecondIcon = false { didSet { if showsSecondIcon != oldValue { needsLayout = true } } }
    var showsIcons = true { didSet { if showsIcons != oldValue { needsLayout = true } } }
    var selected = false { didSet { if selected != oldValue { applyStyle() } } }
    var current = false { didSet { if current != oldValue { applyStyle() } } }
    /// The "+" card: a quieter title.
    var quiet = false { didSet { if quiet != oldValue { applyStyle() } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        capsule.wantsLayer = true
        capsule.layer?.cornerCurve = .continuous
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.cell?.truncatesLastVisibleLine = true
        for child in [capsule, icons[1], icons[0], title] as [NSView] {
            child.setAccessibilityElement(false)
            addSubview(child)
        }
        setAccessibilityElement(false)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyStyle() {
        title.font = .systemFont(ofSize: 13, weight: current ? .semibold : .regular)
        title.textColor = selected ? .alternateSelectedControlTextColor : (quiet ? .tertiaryLabelColor : .labelColor)
        capsule.isHidden = !selected
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            capsule.layer?.backgroundColor = NSColor.selectedContentBackgroundColor.cgColor
        }
        CATransaction.commit()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyStyle() }

    override func layout() {
        super.layout()
        let inset: CGFloat = 8
        let iconSide: CGFloat = showsSecondIcon ? 14 : 16
        let iconsWidth: CGFloat = showsIcons ? (showsSecondIcon ? iconSide * 2 - 4 : iconSide) : 0
        let gap: CGFloat = showsIcons ? 6 : 0
        let pad: CGFloat = selected ? 8 : 0
        let available = max(0, bounds.width - inset * 2 - iconsWidth - gap - pad * 2)
        let natural = ceil(title.attributedStringValue.size().width) + 4
        let titleWidth = min(natural, available)
        let group = iconsWidth + gap + pad * 2 + titleWidth
        var x = max(inset, (bounds.width - group) / 2)
        let midY = bounds.midY
        icons[0].isHidden = !showsIcons
        icons[1].isHidden = !showsIcons || !showsSecondIcon
        if showsIcons {
            icons[0].frame = NSRect(x: x, y: midY - iconSide / 2, width: iconSide, height: iconSide)
            icons[1].frame = NSRect(x: x + iconSide - 4, y: midY - iconSide / 2, width: iconSide, height: iconSide)
            x += iconsWidth + gap
        }
        let height = ceil(title.attributedStringValue.size().height)
        title.frame = NSRect(x: x + pad, y: midY - height / 2, width: titleWidth, height: height)
        capsule.frame = NSRect(x: x, y: midY - 10, width: titleWidth + pad * 2, height: 20)
        capsule.layer?.cornerRadius = 10
    }
}

/// Tab Overview's selection rectangle (`mac-tab-selection` D8): a faint ink fill and a hairline
/// edge, radius 3; Increase Contrast strengthens the edge.
@MainActor
final class OverviewRectangleView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        guard let layer else { return }
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer.cornerRadius = 3
        layer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        layer.borderColor = NSColor.labelColor.withAlphaComponent(contrast ? 0.55 : 0.30).cgColor
        layer.borderWidth = contrast ? 1.5 : 1
    }
}
