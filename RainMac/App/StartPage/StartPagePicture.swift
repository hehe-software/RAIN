// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

/// Pictures of a blank New Tab for the tab overview's cards (`mac-new-tab-style` "Overview
/// pictures follow the style"). A New Tab's web view is blank under the native page, so its
/// card shows one of these instead: the start page, or the bare page with the field resting.
@MainActor
enum StartPagePicture {
    /// What a picture shows: a New Tab belongs to a profile (or a private window), an
    /// appearance and a style, at its own size. A picture taken for another one must not be shown.
    struct Key: Equatable {
        let isPrivate: Bool
        let profileID: UUID?
        let dark: Bool
        /// The space color (the shield) and the page's shape and scale.
        let tint: String
        let size: NSSize
        let scale: CGFloat
        let style: BrowserAppearanceSettings.NewTabStyle
        /// Whether the field shows: under Address Field only the pane a card stands for has it.
        let showsField: Bool
        /// A live picture of one tab's own page (its query's dim, its player), never shown for another.
        let liveTab: UUID?
    }

    /// The start page is on screen, not a failure, protection, crash or unloaded page.
    /// A blank New Tab drawing the start page now. With the Address Field style the live page
    /// is bare (the field is the window's), so the overview draws that tab's picture off screen.
    static func showsStartPage(_ session: BrowserSession) -> Bool {
        session.showsBlankNewTab && BrowserAppearanceSettings.shared.newTabStyle == .startPage
    }

    /// Renders a blank New Tab off screen at `size`, as it shows in `style`, idle: no player,
    /// dim, focus ring or gallery, which belong to the tab on screen alone.
    static func render(_ model: StartPageModel, size: NSSize, style: BrowserAppearanceSettings.NewTabStyle,
                       showsField: Bool, appearance: NSAppearance, width: CGFloat, scale: CGFloat) -> NSImage? {
        guard size.width > 1, size.height > 1 else { return nil }
        let page: AnyView = style == .startPage && !model.isPrivate
            ? AnyView(StartPageView(model: model, idle: true))
            : AnyView(NewTabFieldPicture(isPrivate: model.isPrivate, docked: style == .startPage, showsField: showsField))
        // The hidden window is never key: render as the active window does, with accent colors.
        let host = NSHostingView(rootView: page
            .environment(\.controlActiveState, .key).environment(\.startPageIsPicture, true))
        host.appearance = appearance
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        return draw(host, width: width, scale: scale)
    }

    /// Draws `view` `width` points wide over the page ground, which the hosting view leaves transparent.
    static func draw(_ view: NSView, width: CGFloat, scale: CGFloat) -> NSImage? {
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let size = NSSize(width: min(width, bounds.width), height: (min(width, bounds.width) * bounds.height / bounds.width).rounded())
        func bitmap() -> NSBitmapImageRep? {
            NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                             colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)
        }
        guard let content = bitmap(), let output = bitmap() else { return nil }
        // The content rep's point size is the view's: AppKit scales the drawing into its pixels.
        content.size = bounds.size
        view.cacheDisplay(in: bounds, to: content)
        output.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: output) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        let rect = NSRect(origin: .zero, size: size)
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ChromeTokens.Arc.pageGround(dark: dark).setFill()
        rect.fill()
        content.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        context.flushGraphics()
        let image = NSImage(size: size)
        image.addRepresentation(output)
        return image
    }
}

/// A blank New Tab without the start page, for the overview: the bare page with the field where
/// it rests (docked in a Start Page style private window) and, in a private window, the note
/// under it, as `AddressOverlayView` draws them over the live tab.
struct NewTabFieldPicture: View {
    var isPrivate: Bool
    var docked: Bool
    var showsField: Bool

    var body: some View {
        GeometryReader { geometry in
            let field = AddressOverlayView.fieldFrame(in: CGRect(origin: .zero, size: geometry.size), docked: docked, flipped: true)
            ZStack(alignment: .topLeading) {
                AddressFieldPage(isPrivate: isPrivate)
                if showsField {
                    StartPageInertField(width: field.width)
                        .position(x: field.midX, y: field.midY)
                    if isPrivate {
                        Text(AddressOverlayView.privateNoteText)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: ChromeTokens.Arc.muted.dynamic))
                            .multilineTextAlignment(.center)
                            .frame(width: field.width)
                            .fixedSize(horizontal: false, vertical: true)
                            .offset(x: field.minX, y: field.maxY + ChromeTokens.Arc.privateNoteGap)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
