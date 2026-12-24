// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CoreGraphics

/// Expanded range and the icon-strip collapse. Remembers the expanded width
/// across a collapse so expand puts the divider back where it was.
struct SidebarWidthPolicy: Equatable, Sendable {
    static let minimumExpanded: CGFloat = 163
    static let maximumExpanded: CGFloat = 500
    /// Icon strip. Native traffic lights end at 69 pt, so the strip is wider
    /// than a 60 pt custom-dot column; one favicon still fits.
    static let collapsedThickness: CGFloat = 78
    static let defaultExpanded: CGFloat = ChromeTokens.Arc.sidebarDefault

    private(set) var expandedWidth: CGFloat
    private(set) var isCollapsed: Bool

    init(expandedWidth: CGFloat = Self.defaultExpanded, isCollapsed: Bool = false) {
        self.expandedWidth = Self.clamp(expandedWidth)
        self.isCollapsed = isCollapsed
    }

    var thickness: CGFloat {
        isCollapsed ? Self.collapsedThickness : expandedWidth
    }

    /// Non-finite widths fall to the minimum. A drag cannot leave the 163–500 range.
    static func clamp(_ width: CGFloat, windowWidth: CGFloat? = nil) -> CGFloat {
        guard width.isFinite else { return minimumExpanded }
        let maximum = windowWidth.map { min(maximumExpanded, max(minimumExpanded, $0 - ChromeTokens.Arc.sidebarWindowSlack)) }
            ?? maximumExpanded
        return min(maximum, max(minimumExpanded, width))
    }

    /// A drag while collapsed is ignored: the strip has no resize handle.
    func resized(to width: CGFloat) -> SidebarWidthPolicy {
        guard !isCollapsed else { return self }
        var copy = self
        copy.expandedWidth = Self.clamp(width)
        return copy
    }

    func collapsed() -> SidebarWidthPolicy {
        var copy = self
        copy.isCollapsed = true
        return copy
    }

    func expanded() -> SidebarWidthPolicy {
        var copy = self
        copy.isCollapsed = false
        return copy
    }
}
