// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The divider is undrawn and still draggable. Collapsed zeroes the hit rect.
final class ChromeSplitView: NSSplitView {
    var onBeginTracking: (() -> Void)?
    var onEndTracking: (() -> Void)?
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndTracking?()
    }
    override func mouseDown(with event: NSEvent) {
        // A fold in flight settles before the divider is tracked from model geometry.
        onBeginTracking?()
        // NSSplitView's synchronous divider tracking can end without a final resize.
        super.mouseDown(with: event)
        onEndTracking?()
    }
    override var dividerThickness: CGFloat { 0 }
    override func drawDivider(in rect: NSRect) {}
}

/// The split's sidebar item: an empty room the page leaves beside the docked sidebar.
/// The sidebar itself lives in `SidebarFoldHost`'s overlay, above the split.
final class SidebarReservationController: NSViewController {
    override func loadView() {
        let room = NSView()
        room.setAccessibilityElement(false)
        view = room
    }
}

/// Split that can hide its divider and refuse a drag outside the sidebar's thickness.
/// `NSSplitView.autosaveName` is left unset so the width does not land in `UserDefaults.standard`.
@MainActor
final class BrowserSplitViewController: NSSplitViewController {
    var sidebarTrailing = false
    var hidesDivider = false
    var thicknessLimits: ClosedRange<CGFloat> = SidebarWidthPolicy.minimumExpanded...SidebarWidthPolicy.maximumExpanded
    var onDidLayout: (() -> Void)?

    private let surface = WindowSurfaceView()
    private var surfaceTint = NSColor.systemBlue

    override func loadView() {
        let split = ChromeSplitView()
        split.isVertical = true
        split.wantsLayer = true
        split.dividerStyle = .thin
        splitView = split
        super.loadView()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        installSurface()
        onDidLayout?()
    }

    func setSurfaceTint(_ color: NSColor, tracking: Bool = false) {
        surfaceTint = color
        surface.setTint(color, tracking: tracking)
    }

    private func installSurface() {
        guard let content = view.window?.contentView else { return }
        if surface.superview == nil {
            surface.translatesAutoresizingMaskIntoConstraints = false
            surface.tintColor = surfaceTint
            content.addSubview(surface, positioned: .below, relativeTo: view)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                surface.topAnchor.constraint(equalTo: content.topAnchor),
                surface.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }
        guard let pane = sidebarPane(), pane.bounds.width > 1 else { return }
        surface.setSidebarColumn(pane.convert(pane.bounds, to: surface))
    }

    /// The sidebar's reservation in the split (never the sidebar itself).
    var reservationView: NSView? { sidebarPane() }

    private func sidebarPane() -> NSView? {
        splitViewItems.first { $0.viewController is SidebarReservationController }?.viewController.view
    }

    override func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool {
        let hidden = super.splitView(splitView, shouldHideDividerAt: dividerIndex)
        return hidesDivider || hidden
    }

    override func splitView(
        _ splitView: NSSplitView,
        effectiveRect proposedEffectiveRect: NSRect,
        forDrawnRect drawnRect: NSRect,
        ofDividerAt dividerIndex: Int
    ) -> NSRect {
        let rect = super.splitView(
            splitView,
            effectiveRect: proposedEffectiveRect,
            forDrawnRect: drawnRect,
            ofDividerAt: dividerIndex
        )
        return hidesDivider ? .zero : rect
    }

    override func splitView(
        _ splitView: NSSplitView,
        additionalEffectiveRectOfDividerAt dividerIndex: Int
    ) -> NSRect {
        _ = super.splitView(splitView, additionalEffectiveRectOfDividerAt: dividerIndex)
        if hidesDivider { return .zero }
        guard let pane = sidebarPane(), pane.bounds.width > 1 else { return .zero }
        let frame = pane.convert(pane.bounds, to: splitView)
        let reach = ChromeTokens.space8
        if frame.midX > splitView.bounds.midX {
            return NSRect(x: frame.minX - reach, y: 0, width: reach, height: splitView.bounds.height)
        }
        return NSRect(
            x: frame.maxX + splitView.dividerThickness,
            y: 0,
            width: reach,
            height: splitView.bounds.height
        )
    }

    override func splitView(
        _ splitView: NSSplitView,
        constrainSplitPosition proposedPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        // NSSplitViewController does not implement this optional delegate method.
        // Messaging super raises unrecognized selector when setPosition consults it.
        let width = splitView.bounds.width - splitView.dividerThickness
        let thickness = sidebarTrailing ? width - proposedPosition : proposedPosition
        let maximum = SidebarWidthPolicy.clamp(thicknessLimits.upperBound, windowWidth: width)
        let minimum = min(thicknessLimits.lowerBound, maximum)
        let clamped = min(maximum, max(minimum, thickness))
        return sidebarTrailing ? width - clamped : clamped
    }
}
