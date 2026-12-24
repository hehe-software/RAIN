// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// A floating capsule bar (`mac-controls` D3). On macOS 26 it is glass, which brings its own
/// edge and shadow and handles Reduce Transparency. On macOS 15, and wherever glass isn't
/// wanted, it is `.popover` material with a 1 pt hairline and a soft shadow. The bar's views go
/// in `contentView`.
class ChromeCapsuleBar: NSView {
    let contentView = NSView()
    private let surface: NSView

    override init(frame frameRect: NSRect) {
        surface = Self.makeSurface(glass: true, content: contentView)
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(surface)
    }

    /// `glass: false` keeps the material on macOS 26 too: over a live page, glass showed
    /// nothing behind the buttons in the test host's captures (slice 4).
    init(glass: Bool) {
        surface = Self.makeSurface(glass: glass, content: contentView)
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(surface)
    }

    private static func makeSurface(glass: Bool, content: NSView) -> NSView {
        if glass, #available(macOS 26.0, *) {
            let surface = NSGlassEffectView()
            surface.contentView = content
            return surface
        }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.masksToBounds = true
        effect.layer?.cornerCurve = .continuous
        effect.addSubview(content)
        return effect
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ChromeCapsuleBar is created in code") }

    override func layout() {
        super.layout()
        surface.frame = bounds
        contentView.frame = surface.bounds
        let radius = bounds.height / 2
        if #available(macOS 26.0, *), let glass = surface as? NSGlassEffectView {
            glass.cornerRadius = radius
            return
        }
        surface.layer?.cornerRadius = radius
        surface.layer?.borderWidth = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            surface.layer?.borderColor = ChromeTokens.Arc.hairline.color(dark: SidebarAppearance.isDark).cgColor
        }
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.14
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }
}
