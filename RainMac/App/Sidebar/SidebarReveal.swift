// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Where the sidebar's list scrolls to bring the current row into view (`mac-tab-selection` D2).
enum SidebarReveal {
    /// One row pitch of context kept around a revealed row.
    static let margin: CGFloat = ChromeTokens.Arc.rowHeight + ChromeTokens.Arc.rowGap

    /// The clip's new y origin in a flipped document, or nil when `row` is already in view with
    /// `margin` around it. A row within a viewport of the visible rect moves the least that
    /// leaves the margin; one farther away is centred. The result is clamped to the content.
    static func origin(row: CGRect, visible: CGRect, content: CGFloat, margin: CGFloat = margin) -> CGFloat? {
        guard visible.height > 1, row.height > 0 else { return nil }
        let room = max(0, (visible.height - row.height) / 2)
        let margin = min(margin, room)
        if row.minY >= visible.minY + margin - 0.5, row.maxY <= visible.maxY - margin + 0.5 { return nil }
        let far = row.maxY < visible.minY - visible.height || row.minY > visible.maxY + visible.height
        var y: CGFloat
        if far { y = row.midY - visible.height / 2 }
        else if row.minY < visible.minY + margin { y = row.minY - margin }
        else { y = row.maxY + margin - visible.height }
        y = min(max(0, y), max(0, content - visible.height))
        return abs(y - visible.minY) < 0.5 ? nil : y
    }
}

/// The sidebar's tab list. It notes the person's own scrolling, so a reveal never fights it:
/// a reveal waits while they scroll, and one already moving stops.
final class SidebarListScrollView: NSScrollView {
    private(set) var lastWheel: CFTimeInterval = 0
    private(set) var liveScrolling = false
    var onPersonScrolled: (() -> Void)?
    private var observers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.liveScrolling = true
                self?.onPersonScrolled?()
            }
        })
        observers.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.liveScrolling = false
                self?.lastWheel = CACurrentMediaTime()
            }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    /// Overriding `scrollWheel` would otherwise opt the list out of responsive scrolling.
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    override func scrollWheel(with event: NSEvent) {
        lastWheel = CACurrentMediaTime()
        onPersonScrolled?()
        super.scrollWheel(with: event)
    }

    /// The person is scrolling, or did within the last 0.6 s.
    var personIsScrolling: Bool { liveScrolling || CACurrentMediaTime() - lastWheel < 0.6 }
}
