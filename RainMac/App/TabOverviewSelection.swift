// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Tab Overview's selection, as Finder's (`mac-tab-selection` D3): the selected cards, the
/// anchor a ⇧ range runs from, and the selection that range adds to. Cards are named by their
/// tab's id; the order passed in is the shown order. No AppKit, so every rule is plain data.
struct OverviewSelection: Equatable {
    enum RectangleMode: Equatable { case replace, add, toggle }

    private(set) var selected: Set<UUID> = []
    private(set) var anchor: UUID?
    /// The selection when the anchor was last set: ⇧ ranges add to it and replace each other.
    private var base: Set<UUID> = []

    var isEmpty: Bool { selected.isEmpty }
    var count: Int { selected.count }
    func contains(_ id: UUID) -> Bool { selected.contains(id) }

    /// The selected cards in shown order.
    func ordered(_ order: [UUID]) -> [UUID] { order.filter(selected.contains) }

    /// Opening Tab Overview: nothing selected, ranges start at `anchor` (the current card).
    mutating func reset(anchor: UUID?) {
        selected = []
        base = []
        self.anchor = anchor
    }

    /// A plain click: only this card. A card that can't be selected (a pinned tile) clears the
    /// selection and becomes the anchor.
    mutating func click(_ id: UUID, selectable: Bool) {
        selected = selectable ? [id] : []
        base = []
        anchor = id
    }

    /// ⇧-click, ⌘-click and Space: add or remove one card; it becomes the anchor.
    mutating func toggle(_ id: UUID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
        anchor = id
        base = selected
    }

    /// ⇧-arrows: the selection the anchor was set with, plus every selectable card
    /// from the anchor to `id` in shown order. Without an anchor in view it acts as a click.
    mutating func extend(to id: UUID, in order: [UUID], selectable: (UUID) -> Bool) {
        guard let anchor, let from = order.firstIndex(of: anchor), let to = order.firstIndex(of: id) else {
            click(id, selectable: selectable(id))
            return
        }
        selected = base.union(order[min(from, to)...max(from, to)].filter(selectable))
    }

    /// A selection rectangle: what it touches, against the selection it started with.
    mutating func rectangle(hits: Set<UUID>, start: Set<UUID>, mode: RectangleMode) {
        switch mode {
        case .replace: selected = hits
        case .add: selected = start.union(hits)
        case .toggle: selected = start.symmetricDifference(hits)
        }
        base = selected
    }

    /// Select All (⌘A, ⌥A, the bar): every selectable card shown.
    mutating func selectAll(_ ids: [UUID]) {
        selected = Set(ids)
        base = selected
        if anchor == nil || !ids.contains(anchor!) { anchor = ids.first }
    }

    /// A search or a rebuild: nothing stays selected that isn't shown. True when that changed it.
    @discardableResult
    mutating func trim(to shown: [UUID]) -> Bool {
        let keep = Set(shown)
        let before = selected
        selected.formIntersection(keep)
        base.formIntersection(keep)
        if let anchor, !keep.contains(anchor) { self.anchor = nil }
        return before != selected
    }

    mutating func clear() {
        selected = []
        base = []
    }
}
