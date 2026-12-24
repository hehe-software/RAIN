// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A side of a pane, for focus by direction.
enum PaneDirection: CaseIterable, Sendable {
    case left, right, up, down
}

/// Where a tab dragged onto the page would land: the pane under the pointer and the half of
/// it the tab would take (`mac-sidebar-drag-split` D1). `.up` is the top half.
struct SplitDropZone: Hashable, Sendable {
    let pane: UUID
    let edge: PaneDirection

    /// Left and right halves, as opposed to top and bottom.
    var isAcross: Bool { edge == .left || edge == .right }
    /// The tab lands before the pane (left or top).
    var isBefore: Bool { edge == .left || edge == .up }
}

/// A draggable boundary between panes of a split. The pane views translate a divider and
/// a drag coordinate into `Session2Split.resizing(divider:to:)`; all math runs on
/// fractions so the stored schema (area shares summing to 1) never changes.
enum SplitDivider: Equatable, Sendable {
    /// The boundary after pane `index` in a side-by-side, stacked, or two-pane grid
    /// layout. `index` ranges over `0 ..< paneCount - 1`.
    case panes(after: Int)
    /// The boundary between the two columns of a three- or four-pane grid.
    case gridColumns
    /// The boundary between the two rows of one column of a three- or four-pane grid.
    /// A three-pane grid has only column 1 (panes 1 over 2); a four-pane grid has
    /// column 0 (pane 0 over 2) and column 1 (pane 1 over 3).
    case gridRows(column: Int)
}

extension Session2Split {
    // MARK: Geometry

    /// The dividers this split offers for dragging, in a stable order.
    var dividers: [SplitDivider] {
        switch layout {
        case .sideBySide, .stacked:
            return (0 ..< tabIDs.count - 1).map { .panes(after: $0) }
        case .grid:
            switch tabIDs.count {
            case 2:
                return [.panes(after: 0)]
            case 3:
                return [.gridColumns, .gridRows(column: 1)]
            default:
                return [.gridColumns, .gridRows(column: 0), .gridRows(column: 1)]
            }
        }
    }

    /// The frame of each pane, keyed by tab ID. Pane order runs left to right, then top
    /// to bottom: the first pane sits at `rect.minX` / `rect.minY` (the top in a flipped
    /// view). The gap separates panes only; nothing is inset at the outer edges.
    /// Fractions are shares of `rect` with the gaps already removed.
    func frames(in rect: CGRect, gap: CGFloat) -> [UUID: CGRect] {
        switch layout {
        case .sideBySide:
            return Dictionary(uniqueKeysWithValues: zip(tabIDs, strip(in: rect, gap: gap, fractions: fractions, horizontal: true)))
        case .stacked:
            return Dictionary(uniqueKeysWithValues: zip(tabIDs, strip(in: rect, gap: gap, fractions: fractions, horizontal: false)))
        case .grid:
            switch tabIDs.count {
            case 2:
                // A grid of two lays out side by side.
                return Dictionary(uniqueKeysWithValues: zip(tabIDs, strip(in: rect, gap: gap, fractions: fractions, horizontal: true)))
            case 3:
                return gridOfThree(in: rect, gap: gap)
            default:
                return gridOfFour(in: rect, gap: gap)
            }
        }
    }

    // MARK: Layout and fraction edits

    /// Narrowest side-by-side pane and shortest stacked pane before New Pane forms a grid.
    static let bestFitMinimumWidth: CGFloat = 420
    static let bestFitMinimumHeight: CGFloat = 300

    /// The layout New Pane uses for `paneCount` panes in `size` (mac-panes D1): two panes
    /// side by side in an area at least as wide as tall and stacked otherwise; three or four
    /// keep a strip while every pane stays readable, else a grid.
    static func bestFit(paneCount: Int, current: Layout?, in size: CGSize) -> Layout {
        let wide = size.width >= size.height
        guard paneCount > 2 else { return wide ? .sideBySide : .stacked }
        if current == .grid { return .grid }
        let count = CGFloat(paneCount)
        let strip: Layout = current == .stacked || (current == nil && !wide) ? .stacked : .sideBySide
        switch strip {
        case .stacked where size.height / count >= bestFitMinimumHeight: return .stacked
        case .sideBySide where size.width / count >= bestFitMinimumWidth: return .sideBySide
        default: return .grid
        }
    }

    /// The same tabs in another layout, with equal fractions. If the result ever failed
    /// schema validation, the split would keep its current layout instead of trapping.
    func withLayout(_ layout: Layout) -> Session2Split {
        Self.validated(id: id, tabIDs: tabIDs, layout: layout, fractions: Self.equalFractions(count: tabIDs.count)) ?? self
    }

    /// Moves a divider. `position` is the boundary's intended coordinate as a fraction of
    /// the split's extent along the divider's axis (width for columns, height for rows,
    /// 0…1), taken as the share due to the panes before the boundary.
    /// Panes ahead of the boundary scale together and panes behind it scale together, so
    /// the other panes keep their ratios and the sum stays 1. Every pane is clamped to at
    /// least `minimumPaneFraction`; a divider that does not exist in this layout (or a
    /// non-finite position) returns the split unchanged.
    func resizing(divider: SplitDivider, to position: Double) -> Session2Split {
        guard position.isFinite else { return self }
        switch divider {
        case let .panes(after: index):
            guard layout != .grid || tabIDs.count == 2,
                  (0 ..< tabIDs.count - 1).contains(index)
            else { return self }
            let head = Array(0 ... index)
            let tail = Array((index + 1) ..< tabIDs.count)
            return Self.validated(id: id, tabIDs: tabIDs, layout: layout, fractions: Self.scaling(fractions, head: head, tail: tail, headTo: position)) ?? self
        case .gridColumns:
            guard layout == .grid, tabIDs.count >= 3 else { return self }
            // Grid of three: the left column is pane 0 alone. Grid of four: panes 0 and 2.
            let head = tabIDs.count == 3 ? [0] : [0, 2]
            let tail = tabIDs.count == 3 ? [1, 2] : [1, 3]
            return Self.validated(id: id, tabIDs: tabIDs, layout: layout, fractions: Self.scaling(fractions, head: head, tail: tail, headTo: position)) ?? self
        case let .gridRows(column: column):
            guard layout == .grid else { return self }
            let pair: (top: Int, bottom: Int)?
            switch tabIDs.count {
            case 3:
                pair = column == 1 ? (1, 2) : nil
            case 4:
                pair = column == 0 ? (0, 2) : column == 1 ? (1, 3) : nil
            default:
                // A two-pane grid has no row dividers; this divider doesn't exist here.
                pair = nil
            }
            guard let (top, bottom) = pair else { return self }
            let sum = fractions[top] + fractions[bottom]
            let minimum = SessionSnapshot2.minimumPaneFraction
            // The position spans the rows' column, so the top pane's share of the column
            // maps to a fraction of the whole split proportionally.
            let movedTop = Swift.min(Swift.max(position * sum, minimum), sum - minimum)
            var next = fractions
            next[top] = movedTop
            next[bottom] = sum - movedTop
            return Self.validated(id: id, tabIDs: tabIDs, layout: layout, fractions: next) ?? self
        }
    }

    // MARK: Neighbours

    /// The panes sharing `tabID`'s edge on the `direction` side, with overlap along that edge,
    /// nearest centre on the other axis first, ties to the top, then the left
    /// (mac-pane-controls D2). Measured on unit frames, so gaps never matter.
    func neighbors(of tabID: UUID, toward direction: PaneDirection) -> [UUID] {
        let frames = frames(in: CGRect(x: 0, y: 0, width: 1, height: 1), gap: 0)
        guard let origin = frames[tabID] else { return [] }
        let epsilon: CGFloat = 1e-9
        let candidates = tabIDs.compactMap { id -> (UUID, CGRect)? in
            guard id != tabID, let frame = frames[id] else { return nil }
            let overlapsRows = min(frame.maxY, origin.maxY) - max(frame.minY, origin.minY) > epsilon
            let overlapsColumns = min(frame.maxX, origin.maxX) - max(frame.minX, origin.minX) > epsilon
            switch direction {
            case .left: return abs(frame.maxX - origin.minX) < epsilon && overlapsRows ? (id, frame) : nil
            case .right: return abs(frame.minX - origin.maxX) < epsilon && overlapsRows ? (id, frame) : nil
            case .up: return abs(frame.maxY - origin.minY) < epsilon && overlapsColumns ? (id, frame) : nil
            case .down: return abs(frame.minY - origin.maxY) < epsilon && overlapsColumns ? (id, frame) : nil
            }
        }
        let horizontal = direction == .left || direction == .right
        func distance(_ frame: CGRect) -> CGFloat {
            horizontal ? abs(frame.midY - origin.midY) : abs(frame.midX - origin.midX)
        }
        return candidates.sorted { a, b in
            let (da, db) = (distance(a.1), distance(b.1))
            if abs(da - db) > epsilon { return da < db }
            if abs(a.1.minY - b.1.minY) > epsilon { return a.1.minY < b.1.minY }
            return a.1.minX < b.1.minX
        }.map(\.0)
    }

    // MARK: Membership

    /// The split with `tabID` appended and every pane back at an equal fraction, or nil
    /// when the split already holds four tabs or already contains the tab.
    func adding(tab tabID: UUID) -> Session2Split? {
        guard tabIDs.count < SessionSnapshot2.maximumSplitTabCount, !tabIDs.contains(tabID) else { return nil }
        return Self.validated(
            id: id,
            tabIDs: tabIDs + [tabID],
            layout: layout,
            fractions: Self.equalFractions(count: tabIDs.count + 1)
        )
    }

    /// The split without `tabID`: the survivors keep their ratios, rescaled to sum to 1.
    /// A split that drops below two panes dissolves (nil). Removing a tab that is not a
    /// member returns the split unchanged.
    func removing(tab tabID: UUID) -> Session2Split? {
        guard let index = tabIDs.firstIndex(of: tabID) else { return self }
        var keptTabs = tabIDs
        var keptFractions = fractions
        keptTabs.remove(at: index)
        keptFractions.remove(at: index)
        guard keptTabs.count >= SessionSnapshot2.minimumSplitTabCount else { return nil }
        let keptSum = keptFractions.reduce(0, +)
        // Validation failure keeps the split as it is rather than dissolving by accident.
        return Self.validated(
            id: id,
            tabIDs: keptTabs,
            layout: layout,
            fractions: keptFractions.map { $0 / keptSum }
        ) ?? self
    }

    /// Context-menu removal gives area to edge neighbors in the old geometry, then
    /// fits the survivors to the smaller grid's topology. Ordinary tab closing keeps
    /// using `removing(tab:)`, which rescales all survivors.
    func removingPane(tab tabID: UUID) -> Session2Split? {
        guard let removed = tabIDs.firstIndex(of: tabID) else { return self }
        guard tabIDs.count > 2 else { return nil }
        let ids = tabIDs.filter { $0 != tabID }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let oldFrames = frames(in: unit, gap: 0)
        // Edge neighbours on any side: the same rule as focus by direction.
        let touching = Set(PaneDirection.allCases.flatMap { neighbors(of: tabID, toward: $0) })
        let neighbors = tabIDs.indices.filter { touching.contains(tabIDs[$0]) }
        var shares = fractions
        let total = neighbors.reduce(0.0) { $0 + fractions[$1] }
        for index in neighbors { shares[index] += fractions[removed] * fractions[index] / total }
        shares.remove(at: removed)
        let nextLayout: Layout = layout == .grid && ids.count == 2 ? .sideBySide : layout
        guard layout == .grid else {
            return Self.validated(id: id, tabIDs: ids, layout: nextLayout, fractions: shares) ?? self
        }

        // Fractions change meaning across grid cardinalities. Preserve the untouched
        // column exactly whenever the schema can express the collapsed column: the
        // left pair in 4→3, or the right pair in 3→2. This projects the distributed
        // areas back onto those column widths instead of moving an unrelated pane.
        if tabIDs.count == 4, removed == 0 || removed == 2 {
            let left = removed == 0 ? 2 : 0
            return Self.validated(id: id, tabIDs: [tabIDs[left], tabIDs[1], tabIDs[3]], layout: .grid,
                fractions: [fractions[0] + fractions[2], fractions[1], fractions[3]]) ?? self
        }
        if tabIDs.count == 3, removed != 0 {
            return Self.validated(id: id, tabIDs: ids, layout: nextLayout,
                fractions: [fractions[0], fractions[1] + fractions[2]]) ?? self
        }

        // A three-pane grid cannot put its full-height pane on the right. Among
        // representable pane orders, choose the least frame movement, prioritizing
        // panes that did not share the removed edge; their area share stays intact.
        var orders = [ids]
        if ids.count == 3 {
            orders = ids.indices.flatMap { first in
                ids.indices.filter { $0 != first }.map { second in
                    [ids[first], ids[second], ids[3 - first - second]]
                }
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: zip(ids, shares))
        let nonneighbors = Set(tabIDs.indices.filter { $0 != removed && !neighbors.contains($0) }.map { tabIDs[$0] })
        var best: Session2Split?
        var bestScore = (unaffected: Double.infinity, all: Double.infinity)
        for order in orders {
            guard let candidate = Self.validated(id: id, tabIDs: order, layout: nextLayout,
                fractions: order.map { byID[$0]! }) else { continue }
            let newFrames = candidate.frames(in: unit, gap: 0)
            var score = (unaffected: 0.0, all: 0.0)
            for pane in ids {
                let before = oldFrames[pane]!, after = newFrames[pane]!
                let deltas = [before.minX - after.minX, before.minY - after.minY,
                              before.width - after.width, before.height - after.height]
                let distance = Double(deltas.reduce(0) { $0 + $1 * $1 })
                score.all += distance
                if nonneighbors.contains(pane) { score.unaffected += distance }
            }
            if score.unaffected < bestScore.unaffected - 1e-9
                || (abs(score.unaffected - bestScore.unaffected) < 1e-9 && score.all < bestScore.all) {
                best = candidate
                bestScore = score
            }
        }
        return best ?? self
    }

    // MARK: Dropping a tab on the page (mac-sidebar-drag-split)

    /// A half narrower or shorter than this along the split's axis takes no drop (D2).
    static let minimumDropExtent: CGFloat = 160
    /// The side shown holds until the pointer is this far past the pane's middle (D1).
    static let dropHysteresis: CGFloat = 8

    /// How `pane` splits when a tab drops on it: true across (left and right halves), false
    /// along (top and bottom), nil when it takes no drop. `split` nil is a single page (D1).
    static func dropsAcross(_ pane: UUID, in split: Session2Split?) -> Bool? {
        guard let split else { return true }
        guard split.tabIDs.count < SessionSnapshot2.maximumSplitTabCount, let index = split.tabIDs.firstIndex(of: pane) else { return nil }
        switch split.layout {
        case .sideBySide: return true
        case .stacked: return false
        case .grid:
            // A grid of two lays out side by side; in a grid of three only the tall pane splits.
            if split.tabIDs.count == 2 { return true }
            return index == 0 ? false : nil
        }
    }

    /// The pane and half under `point`, among `frames` (the laid-out panes, or the one page).
    /// The gap between panes keeps `current`; a drag first arriving in a gap takes the nearest
    /// pane. The half follows the pointer against the pane's middle, holding the side shown for
    /// `dropHysteresis` while the pointer stays on that pane. Frames are flipped (y down).
    static func dropZone(at point: CGPoint, split: Session2Split?, frames: [UUID: CGRect],
                         current: SplitDropZone?) -> SplitDropZone? {
        let pane: UUID
        if let hit = frames.first(where: { $0.value.contains(point) })?.key {
            pane = hit
        } else if let current, frames[current.pane] != nil {
            return current
        } else if let nearest = frames.min(by: { distance(from: point, to: $0.value) < distance(from: point, to: $1.value) })?.key {
            pane = nearest
        } else {
            return nil
        }
        guard let frame = frames[pane], let across = dropsAcross(pane, in: split) else { return nil }
        let coordinate = across ? point.x : point.y
        let middle = across ? frame.midX : frame.midY
        var before = coordinate < middle
        if let current, current.pane == pane {
            before = current.isBefore ? coordinate < middle + dropHysteresis : coordinate < middle - dropHysteresis
        }
        return SplitDropZone(pane: pane, edge: across ? (before ? .left : .right) : (before ? .up : .down))
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
    }

    /// The split a drop of `tab` on `zone` stores, or nil (D2). `split` nil: a single page
    /// showing `zone.pane`, which becomes a side-by-side pair at equal shares. Otherwise the
    /// tab goes beside the pane on the zone's side and the two share the pane's fraction; every
    /// other fraction stays. A grid of three's tall pane makes a 2 × 2 grid whose right column
    /// keeps its frames. A half under the floor is refused, so no repair moves another pane.
    static func dropping(_ tab: UUID, on zone: SplitDropZone, into split: Session2Split?) -> Session2Split? {
        guard tab != zone.pane else { return nil }
        let before = zone.isBefore
        guard let split else {
            guard zone.isAcross else { return nil }
            return validated(id: UUID(), tabIDs: before ? [tab, zone.pane] : [zone.pane, tab],
                             layout: .sideBySide, fractions: [0.5, 0.5])
        }
        guard !split.tabIDs.contains(tab), let index = split.tabIDs.firstIndex(of: zone.pane),
              dropsAcross(zone.pane, in: split) == zone.isAcross else { return nil }
        let half = split.fractions[index] / 2
        guard half >= SessionSnapshot2.minimumPaneFraction else { return nil }
        if split.layout == .grid, split.tabIDs.count == 3 {
            // `gridOfFour`: the left column is f0 + f2 (the tall pane's share), the right
            // column's rows keep f1 : f2 (tall pane 0, right panes 1 and 2 before).
            let (tall, top, bottom) = (split.tabIDs[0], split.tabIDs[1], split.tabIDs[2])
            return validated(id: split.id, tabIDs: before ? [tab, top, tall, bottom] : [tall, top, tab, bottom],
                             layout: .grid, fractions: [half, split.fractions[1], half, split.fractions[2]])
        }
        var ids = split.tabIDs
        var fractions = split.fractions
        fractions[index] = half
        ids.insert(tab, at: before ? index : index + 1)
        fractions.insert(half, at: before ? index : index + 1)
        return validated(id: split.id, tabIDs: ids, layout: split.layout == .grid ? .sideBySide : split.layout,
                         fractions: fractions)
    }

    /// Whether both halves of `tab` dropped on `zone` are at least `minimumDropExtent` along
    /// the zone's axis when this split is laid out in `rect` (D2).
    func dropFits(_ tab: UUID, on zone: SplitDropZone, in rect: CGRect, gap: CGFloat) -> Bool {
        let laidOut = frames(in: rect, gap: gap)
        return [tab, zone.pane].allSatisfy { id in
            guard let frame = laidOut[id] else { return false }
            return (zone.isAcross ? frame.width : frame.height) >= Self.minimumDropExtent
        }
    }

    // MARK: Fraction helpers

    /// `count` equal fractions that always satisfy the schema (each 1/n ≥ the floor).
    static func equalFractions(count: Int) -> [Double] {
        repaired([Double](repeating: 1.0 / Double(count), count: count))
    }

    /// Builds a split from edited fractions: repairs rounding dust at the floor, then
    /// validates through the schema initializer. Nil means the candidate can't be stored;
    /// each caller falls back to its unchanged form and nothing can trap.
    private static func validated(id: UUID, tabIDs: [UUID], layout: Layout, fractions: [Double]) -> Session2Split? {
        try? Session2Split(id: id, tabIDs: tabIDs, layout: layout, fractions: repaired(fractions))
    }

    /// Scales the `head` panes to a combined `share` and the `tail` panes to the rest,
    /// each side keeping its internal ratios. The share clamps at the point where the
    /// smallest pane of a side would reach the floor; `repaired` later absorbs the
    /// double-rounding dust that clamp arithmetic leaves behind.
    private static func scaling(
        _ fractions: [Double],
        head: [Int],
        tail: [Int],
        headTo share: Double
    ) -> [Double] {
        let minimum = SessionSnapshot2.minimumPaneFraction
        let headSum = head.reduce(0.0) { $0 + fractions[$1] }
        let tailSum = tail.reduce(0.0) { $0 + fractions[$1] }
        // The tightest clamp keeps the smallest pane of each side at the floor.
        let lower = headSum * minimum / head.map { fractions[$0] }.min()!
        let upper = 1.0 - tailSum * minimum / tail.map { fractions[$0] }.min()!
        let moved = Swift.min(Swift.max(share, lower), upper)
        let headScale = moved / headSum
        let tailScale = (1.0 - moved) / tailSum
        var next = fractions
        for index in head { next[index] *= headScale }
        for index in tail { next[index] *= tailScale }
        return next
    }

    /// Repairs an edited fraction set before validation:
    /// 1. Any pane that slipped below the floor is clamped to exactly the floor, and the
    ///    deficit is paid by the panes above it, proportional to their headroom — as
    ///    `floor + non-negative product`, so a recipient can't round below the floor the
    ///    way a bare subtraction can. (The sum is 1, at most 4 panes, floor 0.07: some
    ///    pane always has headroom.)
    /// 2. The last pane is then set by subtraction (`1 - sum(others)`), which lands the
    ///    sum on exactly 1 in binary arithmetic — unless that would break the floor, in
    ///    which case the clamped value stands inside the schema's 1e-9 tolerance.
    private static func repaired(_ fractions: [Double]) -> [Double] {
        let floor = SessionSnapshot2.minimumPaneFraction
        var out = fractions
        var deficit = 0.0
        for index in out.indices where out[index] < floor {
            deficit += floor - out[index]
            out[index] = floor
        }
        if deficit > 0 {
            let headroom = out.reduce(0.0) { $0 + Swift.max(0, $1 - floor) }
            if headroom > 0 {
                let keep = 1.0 - deficit / headroom
                for index in out.indices where out[index] > floor {
                    out[index] = floor + (out[index] - floor) * keep
                }
            }
        }
        let others = out.dropLast().reduce(0.0, +)
        let candidate = 1.0 - others
        if candidate >= floor {
            out[out.count - 1] = candidate
        }
        return out
    }

    // MARK: Frame helpers

    /// A row or column strip: one frame per fraction along the axis, gap-separated, with
    /// the last pane filling to the far edge so accumulated rounding never shows a seam.
    private func strip(in rect: CGRect, gap: CGFloat, fractions: [Double], horizontal: Bool) -> [CGRect] {
        let extent = horizontal ? rect.width : rect.height
        // In a tiny rect the requested gaps may not fit at all. Clamp the effective gap
        // so origins never advance past the far edge; panes become zero-size frames
        // instead of negative ones.
        let effectiveGap = fractions.count > 1
            ? Swift.min(gap, extent / CGFloat(fractions.count - 1))
            : 0
        let usable = Swift.max(0, extent - effectiveGap * CGFloat(fractions.count - 1))
        var frames: [CGRect] = []
        frames.reserveCapacity(fractions.count)
        var origin = horizontal ? rect.minX : rect.minY
        for (index, fraction) in fractions.enumerated() {
            let isLast = index == fractions.count - 1
            let paneExtent = isLast
                ? Swift.max(0, (horizontal ? rect.maxX : rect.maxY) - origin)
                : usable * CGFloat(fraction)
            frames.append(horizontal
                ? CGRect(x: origin, y: rect.minY, width: paneExtent, height: rect.height)
                : CGRect(x: rect.minX, y: origin, width: rect.width, height: paneExtent))
            origin += paneExtent + effectiveGap
        }
        return frames
    }

    /// Pane 0 as the left column at width `f0`; panes 1 and 2 stacked in the right
    /// column in the ratio `f1 : f2`.
    private func gridOfThree(in rect: CGRect, gap: CGFloat) -> [UUID: CGRect] {
        let columnGap = Swift.min(gap, rect.width)
        let left = CGRect(x: rect.minX, y: rect.minY, width: max(0, rect.width - columnGap) * CGFloat(fractions[0]), height: rect.height)
        let rightRect = CGRect(
            x: left.maxX + columnGap,
            y: rect.minY,
            width: max(0, rect.maxX - (left.maxX + columnGap)),
            height: rect.height
        )
        let rows = strip(
            in: rightRect,
            gap: gap,
            fractions: [fractions[1], fractions[2]].map { $0 / (fractions[1] + fractions[2]) },
            horizontal: false
        )
        return [tabIDs[0]: left, tabIDs[1]: rows[0], tabIDs[2]: rows[1]]
    }

    /// A 2 × 2 grid. The columns split at `c = f0 + f2`; the left column's rows split
    /// `f0 : f2`, the right column's split `f1 : f3`.
    private func gridOfFour(in rect: CGRect, gap: CGFloat) -> [UUID: CGRect] {
        let columns = strip(in: rect, gap: gap, fractions: [fractions[0] + fractions[2], fractions[1] + fractions[3]], horizontal: true)
        let leftRows = strip(
            in: columns[0],
            gap: gap,
            fractions: [fractions[0], fractions[2]].map { $0 / (fractions[0] + fractions[2]) },
            horizontal: false
        )
        let rightRows = strip(
            in: columns[1],
            gap: gap,
            fractions: [fractions[1], fractions[3]].map { $0 / (fractions[1] + fractions[3]) },
            horizontal: false
        )
        return [tabIDs[0]: leftRows[0], tabIDs[2]: leftRows[1], tabIDs[1]: rightRows[0], tabIDs[3]: rightRows[1]]
    }
}
