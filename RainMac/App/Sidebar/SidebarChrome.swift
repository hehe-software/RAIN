// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import QuartzCore

/// Spacing, radii, washes, symbol sizes, and motion. Every chrome surface reads these.
enum ChromeTokens {
    static let space2: CGFloat = 2
    static let space4: CGFloat = 4
    static let space8: CGFloat = 8
    static let gutter: CGFloat = 10
    static let space12: CGFloat = 12
    static let space16: CGFloat = 16
    static let space20: CGFloat = 20
    static let space24: CGFloat = 24
    static let space40: CGFloat = 40
    static let iconColumn: CGFloat = 22
    static let textX: CGFloat = 38

    @MainActor static func centerScalePivot(_ view: NSView) {
        guard let layer = view.layer, layer.anchorPoint != CGPoint(x: 0.5, y: 0.5) else { return }
        let frame = layer.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.frame = frame
        CATransaction.commit()
    }

    static let cardInset: CGFloat = 6
    static let splitGap: CGFloat = 6

    static let radiusTile: CGFloat = 10
    static let radiusCard: CGFloat = 10
    static let radiusPanel: CGFloat = 12

    // UXT: toolbar and suggestions dropdown.
    static let toolbarFieldMax: CGFloat = 720
    static let dropdownGap: CGFloat = 6
    static let dropdownPadding: CGFloat = 6

    // Fixed sRGB indigo: private windows keep their identity across appearances.
    static let privateTint = NSColor(srgbRed: 88 / 255, green: 86 / 255, blue: 214 / 255, alpha: 1)

    static var privateSurfaceColor: NSColor {
        SpaceTint.ground(privateTint, dark: SidebarAppearance.isDark)
    }

    static let wash: CGFloat = 0.10

    static var selectionWash: CGFloat { selectionWash(dark: SidebarAppearance.isDark) }

    static func selectionWash(dark: Bool) -> CGFloat { dark ? 0.24 : 0.22 }

    static let symbolInline: CGFloat = 11
    static let symbolRow: CGFloat = 13
    static let symbolHeader: CGFloat = 15
    static let faviconRow: CGFloat = 16
    static let faviconTile: CGFloat = 20
    static let monogram: CGFloat = 11
    static let rowExpanded: CGFloat = 32
    static let rowCollapsed: CGFloat = 36
    /// Single-line tab and New Tab rows.
    static let tabRow: CGFloat = 32
    /// Empty band at the top of the sidebar for the window's traffic-light row.
    static let sidebarTopReserve: CGFloat = 44
    static let progressHeight: CGFloat = 2

    static let previewStartScale: CGFloat = 0.96




    static let modalShadowRadius: CGFloat = 40
    static let modalShadowOffset = CGSize(width: 0, height: -12)
    static func modalShadowOpacity(dark: Bool) -> Float { dark ? 0.60 : 0.30 }

    /// Preview scrim: black at 0.25 light / 0.45 dark (2.5).
    static func scrimOpacity(dark: Bool) -> CGFloat { dark ? 0.45 : 0.25 }

    /// Find bar and link-preview strip metrics (3.7, 3.8).
    static let headerStrip: CGFloat = 36
    static let findFieldWidth: CGFloat = 220

    /// Start-page column and tiles (3.6).
    static let startColumn: CGFloat = 1128
    static let startTile: CGFloat = 72
    static let startTileGap: CGFloat = 24
    static let radiusStartTile: CGFloat = 16

    static let startPlaylistHeight: CGFloat = 56
    static let startSectionListHeight: CGFloat = 216
    static let startTop: CGFloat = 48
    static let startSectionGap: CGFloat = 32
    static let startTitle: CGFloat = 17
    static let startBody: CGFloat = 13
    static let startCaption: CGFloat = 12
    static let startSecondary: CGFloat = 12
    static let startFavicon: CGFloat = 36
    static let startPrivateSymbol: CGFloat = 36
    static let startStat: CGFloat = 22
    static let startPopoverWidth: CGFloat = 320
    static let startImageWidth: CGFloat = 96
    static let startImageHeight: CGFloat = 60
    static let startOpaqueMaterial: Double = 0.9

    /// Split panes (3.9), recorded for slice 7b.
    enum split {
        static let radius: CGFloat = ChromeTokens.radiusCard
        static let outlineWidth: CGFloat = 2
        static let minimumPaneFraction: Double = 0.07
    }

    // Profiles and New Space surfaces (design spec 3.15).
    static let profileRow: CGFloat = 28
    static let formLabelColumn: CGFloat = 80
    static let formSwatch: CGFloat = 28
}

/// Space colors use the same names as iOS profiles. Anything else is blue.
enum SpaceTint {
    static func color(named name: String) -> NSColor {
        switch name {
        case "green": .systemGreen
        case "orange": .systemOrange
        case "purple": .systemPurple
        case "pink": SpacePalette.rose
        case "red": .systemRed
        case "yellow": .systemYellow
        case "gray": .systemGray
        default: .systemBlue
        }
    }
}

enum SidebarSymbol {
    enum Size {
        case inline
        case row
        case header

        var pointSize: CGFloat {
            switch self {
            case .inline: ChromeTokens.symbolInline
            case .row: ChromeTokens.symbolRow
            case .header: ChromeTokens.symbolHeader
            }
        }
    }

    static func image(_ name: String, size: Size, description: String) -> NSImage {
        image(name, pointSize: size.pointSize, description: description)
    }

    static func image(_ name: String, pointSize: CGFloat, description: String) -> NSImage {
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: description)
        let fallback = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: description)
        let base = symbol ?? fallback ?? NSImage()
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        return base.withSymbolConfiguration(config) ?? base
    }
}

enum SidebarChrome {
    /// One selection wash for rows, footer icons, and essentials.
    static var selectionAlpha: CGFloat { ChromeTokens.selectionWash }
}

enum SidebarAppearance {
    static var isDark: Bool {
        NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static var reduceTransparency: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    @MainActor static var reduceMotion: Bool {
        Motion.reduceMotion
    }
}

/// Retains both accents so appearance changes can resolve each ground before blending.
struct SidebarSurfaceTint {
    let source: NSColor
    let target: NSColor
    let progress: CGFloat

    init(color: NSColor) {
        self.init(source: color, target: color, progress: 0)
    }

    init(source: NSColor, target: NSColor, progress: CGFloat) {
        self.source = source
        self.target = target
        self.progress = min(1, max(0, progress))
    }

    var accentColor: NSColor {
        if progress == 0 { return source }
        if progress == 1 { return target }
        return blend(source, target)
    }

    var groundColor: NSColor {
        NSColor(name: nil) { appearance in
            var ground = NSColor.black
            appearance.performAsCurrentDrawingAppearance {
                let dark = SidebarAppearance.isDark
                ground = blend(SpaceTint.ground(source, dark: dark), SpaceTint.ground(target, dark: dark))
            }
            return ground
        }
    }

    private func blend(_ source: NSColor, _ target: NSColor) -> NSColor {
        guard let source = source.usingColorSpace(.sRGB), let target = target.usingColorSpace(.sRGB) else { return source }
        return NSColor(srgbRed: source.redComponent + (target.redComponent - source.redComponent) * progress,
                       green: source.greenComponent + (target.greenComponent - source.greenComponent) * progress,
                       blue: source.blueComponent + (target.blueComponent - source.blueComponent) * progress,
                       alpha: 1)
    }
}

/// Neutral window ground. Accent updates retain their gesture contract without tinting the surface.
final class SidebarTintView: NSView {
    var color: NSColor = .systemBlue {
        didSet { needsDisplay = true }
    }

    /// Tracking colors are ground blends; other colors are accents resolved while painting.
    var tracksGesture = false

    func setColor(_ color: NSColor, tracking: Bool) {
        tracksGesture = tracking
        self.color = color
        if tracking { updateLayer() }
    }

    override var isOpaque: Bool { true }

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill = ChromeTokens.Arc.windowGround
            guard let layer else { return }
            let previous = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            let next = fill.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.backgroundColor = next
            if tracksGesture { layer.removeAnimation(forKey: "spaceWash") }
            if !tracksGesture, let previous, previous != next, Motion.animates(self) || Motion.crossFades(self) {
                let animation = CABasicAnimation(keyPath: "backgroundColor")
                animation.fromValue = previous
                animation.toValue = next
                animation.duration = Motion.crossFades(self) ? Motion.reduced : Motion.space.appKitDuration
                animation.timingFunction = Motion.curve
                layer.add(animation, forKey: "spaceWash")
            }
            CATransaction.commit()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Shared site fallback. Uses the bundled public suffix list; never fetches a resource.
enum SiteMonogram {
    /// The placeholder stands in for a favicon, so it keeps a favicon's rounding; it isn't a
    /// control (`mac-controls` D6j).
    static let cornerRadius: CGFloat = 6

    static func host(from source: String) -> String {
        if let url = URL(string: source), url.scheme != nil, let host = url.host { return host }
        if let host = URL(string: "https://" + source)?.host { return host }
        return source
    }

    static func usesGlobe(_ source: String) -> Bool {
        let host = host(from: source).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host == "localhost" || host.hasSuffix(".localhost") || host.contains(":") { return true }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } == true }
    }

    static func letter(for source: String) -> String {
        let host = host(from: source)
        return SiteIdentity.siteKey(host: host).first.map { String($0).uppercased() } ?? "•"
    }

    static func draw(_ source: String, in bounds: NSRect, background: Bool = true) {
        if background {
            ChromeTokens.Control.wash(.rest, dark: SidebarAppearance.isDark).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
        }
        let color = NSColor.labelColor.withAlphaComponent(0.85)
        let side = min(bounds.width, bounds.height)
        // Preserve the 11 pt fallback in rows and 36 pt pins; grow only large tiles.
        let scale = max(0, min(1, (side - 36) / 28))
        if usesGlobe(source) {
            let glyphSide = 14 + 12 * scale
            drawSymbol("globe", pointSize: 13 + 11 * scale,
                       in: NSRect(x: bounds.midX - glyphSide / 2, y: bounds.midY - glyphSide / 2, width: glyphSide, height: glyphSide))
        } else {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let font = NSFont.systemFont(ofSize: 11 + 17 * scale, weight: .semibold)
            let height = font.ascender - font.descender
            (letter(for: source) as NSString).draw(in: NSRect(x: bounds.minX, y: bounds.midY - height / 2, width: bounds.width, height: height),
                withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        }
    }

    /// Raw template drawing does not apply a view's content tint. Resolve the
    /// semantic label color in the caller's drawing appearance and tint the mask.
    static func drawSymbol(_ name: String, pointSize: CGFloat, in bounds: NSRect) {
        let symbol = SidebarSymbol.image(name, pointSize: pointSize, description: "")
        let color = NSColor.labelColor.withAlphaComponent(0.85).usingColorSpace(.deviceRGB) ?? .labelColor
        let tinted = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.draw(in: bounds)
    }
}

/// Letter shown where the page has no favicon. No network fetch.
final class MonogramView: NSView {
    var drawsBackground = true
    var monogram = "•" {
        didSet { needsDisplay = true }
    }
    var rounded = true {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        SiteMonogram.draw(monogram, in: bounds, background: drawsBackground)
    }
}

/// SwiftUI adapter for the same native fallback used by sidebar and page chrome.
struct SiteMonogramView: NSViewRepresentable {
    var host: String
    var fillsBackground = true

    func makeNSView(context: Context) -> MonogramView { MonogramView() }

    func updateNSView(_ view: MonogramView, context: Context) {
        if view.monogram != host {
            Motion.crossFadeContents(of: view, duration: Motion.crossFades(view) ? Motion.reduced : Motion.crossFade)
            view.monogram = host
        }
        view.drawsBackground = fillsBackground
        view.needsDisplay = true
    }
}

/// Hover wash appears immediately and fades out from its on-screen opacity.
final class HoverPlate: NSView {
    var pressed = false { didSet { needsDisplay = true } }
    var radius: CGFloat = ChromeTokens.Control.radius {
        didSet { needsDisplay = true }
    }

    private var generation = MotionGeneration()

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        alphaValue = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HoverPlate is created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // Pressed, it tints a whole overview card, so it takes the light rest ink (`mac-controls` D6j).
            let dark = SidebarAppearance.isDark
            layer?.backgroundColor = ChromeTokens.Control.wash(pressed ? .rest : .hover, dark: dark).cgColor
        }
        layer?.cornerRadius = radius
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func showImmediately() {
        _ = generation.next()
        needsDisplay = true
        isHidden = false
        SidebarMotion.fade(self, to: 1, duration: 0)
    }

    func hideAnimated() {
        fade(to: 0, preferred: 0.15)
    }

    private func fade(to alpha: CGFloat, preferred: TimeInterval) {
        let token = generation.next()
        needsDisplay = true
        if alpha > 0 {
            isHidden = false
        }
        let duration = pressed
            ? SidebarMotion.opacityDuration(for: self, preferred: preferred)
            : ((Motion.animates(self) || Motion.crossFades(self)) ? preferred : 0)
        SidebarMotion.fade(self, to: alpha, duration: duration) { [weak self] in
            guard let self, self.generation.isCurrent(token), alpha == 0 else { return }
            self.isHidden = true
        }
    }
}

/// The same opaque ground behind the sidebar and the card gutter.
final class ChromeSurfaceView: NSView {
    enum Role {
        case sidebar
        case gutter
    }

    let role: Role
    let tint = SidebarTintView()

    init(role: Role) {
        self.role = role
        super.init(frame: .zero)
        tint.translatesAutoresizingMaskIntoConstraints = false
        for axis: NSLayoutConstraint.Orientation in [.horizontal, .vertical] {
            tint.setContentHuggingPriority(.defaultLow, for: axis)
            tint.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        addSubview(tint)
        NSLayoutConstraint.activate([
            tint.leadingAnchor.constraint(equalTo: leadingAnchor),
            tint.trailingAnchor.constraint(equalTo: trailingAnchor),
            tint.topAnchor.constraint(equalTo: topAnchor),
            tint.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ChromeSurfaceView is created in code")
    }

    var color: NSColor {
        get { tint.color }
        set { tint.color = newValue }
    }

    func setColor(_ color: NSColor, tracking: Bool) {
        tint.setColor(color, tracking: tracking)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Paints the sidebar column and the card gutter behind the split, including the titlebar band.
final class WindowSurfaceView: NSView {
    private let gutter = ChromeSurfaceView(role: .sidebar)
    private let sidebar = ChromeSurfaceView(role: .sidebar)
    private let sidebarX: NSLayoutConstraint
    private let sidebarY: NSLayoutConstraint
    private let sidebarWidth: NSLayoutConstraint
    private let sidebarHeight: NSLayoutConstraint

    var tintColor: NSColor = .systemBlue {
        didSet {
            gutter.setColor(tintColor, tracking: tracksGesture)
            sidebar.setColor(tintColor, tracking: tracksGesture)
        }
    }

    private var tracksGesture = false

    func setTint(_ color: NSColor, tracking: Bool) {
        tracksGesture = tracking
        tintColor = color
    }

    override init(frame frameRect: NSRect) {
        gutter.translatesAutoresizingMaskIntoConstraints = false
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebarX = sidebar.leadingAnchor.constraint(equalTo: gutter.leadingAnchor)
        sidebarY = sidebar.bottomAnchor.constraint(equalTo: gutter.bottomAnchor)
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: 0)
        sidebarHeight = sidebar.heightAnchor.constraint(equalToConstant: 0)
        super.init(frame: frameRect)
        addSubview(gutter)
        addSubview(sidebar)
        NSLayoutConstraint.activate([
            gutter.leadingAnchor.constraint(equalTo: leadingAnchor),
            gutter.trailingAnchor.constraint(equalTo: trailingAnchor),
            gutter.topAnchor.constraint(equalTo: topAnchor),
            gutter.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarX,
            sidebarY,
            sidebarWidth,
            sidebarHeight,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("WindowSurfaceView is created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Stretches the sidebar pane to the window edge and to the top and bottom, so the titlebar
    /// band and the outer edge share the sidebar ground. A repeat of the same column does nothing.
    func setSidebarColumn(_ column: NSRect) {
        let extended = extended(column)
        guard abs(sidebarX.constant - extended.minX) > 0.5
            || abs(sidebarY.constant - extended.minY) > 0.5
            || abs(sidebarWidth.constant - extended.width) > 0.5
            || abs(sidebarHeight.constant - extended.height) > 0.5 else { return }
        sidebarX.constant = extended.minX
        sidebarY.constant = extended.minY
        sidebarWidth.constant = max(0, extended.width)
        sidebarHeight.constant = max(0, extended.height)
    }

    private func extended(_ column: NSRect) -> NSRect {
        guard column.width > 1, column.height > 1 else { return .zero }
        var stretched = column
        if column.midX > bounds.midX {
            stretched.size.width = bounds.maxX - column.minX
        } else {
            let maxX = column.maxX
            stretched.origin.x = bounds.minX
            stretched.size.width = max(0, maxX - bounds.minX)
        }
        stretched.origin.y = bounds.minY
        stretched.size.height = bounds.height
        return stretched
    }
}

/// The sidebar's flush column (`mac-card-chrome` D9): the window frame's grey, edge to
/// edge, with no inset, rounding, stroke or glass. Its content host holds the band and rows.
@MainActor
final class SidebarColumnSurface: NSView {
    let content = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        content.frame = bounds
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = ChromeTokens.Arc.frame.color(dark: SidebarAppearance.isDark).cgColor
            CATransaction.commit()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
