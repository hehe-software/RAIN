// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

/// The pure split model: pane geometry per layout and pane count, and divider drags.
/// Fractions are shares of the split and always sum to 1 with every pane at or above the
/// 7% floor — the same invariants `Session2Split` validates on store.
final class SplitLayoutTests: XCTestCase {
    /// The split area used by every case: chosen so the expected math stays readable,
    /// with a nonzero origin so frame offsets are checked, not just sizes.
    private let area = CGRect(x: 100, y: 50, width: 1000, height: 600)

    /// One table entry: a layout with pane fractions and the expected frame per pane.
    private struct GeometryCase {
        let name: String
        let layout: Session2Split.Layout
        let fractions: [Double]
        let frames: [CGRect]
    }

    // MARK: Geometry

    /// Every layout at 2, 3 and 4 panes, gap 8, frames in `tabIDs` order keyed by tab ID.
    /// A grid of two lays out side by side; a grid of three hangs the pair off the left
    /// column; a grid of four is 2 × 2 with columns split at `f0 + f2`.
    func testFramesForEachLayoutAndPaneCount() throws {
        let cases: [GeometryCase] = [
            GeometryCase(name: "side by side, two", layout: .sideBySide, fractions: [0.5, 0.5], frames: [
                CGRect(x: 100, y: 50, width: 496, height: 600),
                CGRect(x: 604, y: 50, width: 496, height: 600),
            ]),
            GeometryCase(name: "side by side, three", layout: .sideBySide, fractions: [0.5, 0.25, 0.25], frames: [
                CGRect(x: 100, y: 50, width: 492, height: 600),
                CGRect(x: 600, y: 50, width: 246, height: 600),
                CGRect(x: 854, y: 50, width: 246, height: 600),
            ]),
            GeometryCase(name: "side by side, four", layout: .sideBySide, fractions: [0.25, 0.25, 0.25, 0.25], frames: [
                CGRect(x: 100, y: 50, width: 244, height: 600),
                CGRect(x: 352, y: 50, width: 244, height: 600),
                CGRect(x: 604, y: 50, width: 244, height: 600),
                CGRect(x: 856, y: 50, width: 244, height: 600),
            ]),
            GeometryCase(name: "stacked, two", layout: .stacked, fractions: [0.5, 0.5], frames: [
                CGRect(x: 100, y: 50, width: 1000, height: 296),
                CGRect(x: 100, y: 354, width: 1000, height: 296),
            ]),
            GeometryCase(name: "stacked, three", layout: .stacked, fractions: [0.5, 0.25, 0.25], frames: [
                CGRect(x: 100, y: 50, width: 1000, height: 292),
                CGRect(x: 100, y: 350, width: 1000, height: 146),
                CGRect(x: 100, y: 504, width: 1000, height: 146),
            ]),
            GeometryCase(name: "stacked, four", layout: .stacked, fractions: [0.25, 0.25, 0.25, 0.25], frames: [
                CGRect(x: 100, y: 50, width: 1000, height: 144),
                CGRect(x: 100, y: 202, width: 1000, height: 144),
                CGRect(x: 100, y: 354, width: 1000, height: 144),
                CGRect(x: 100, y: 506, width: 1000, height: 144),
            ]),
            // The grid-of-two rule: identical frames to side by side with the same fractions.
            GeometryCase(name: "grid of two is side by side", layout: .grid, fractions: [0.4, 0.6], frames: [
                CGRect(x: 100, y: 50, width: 396.8, height: 600),
                CGRect(x: 504.8, y: 50, width: 595.2, height: 600),
            ]),
            // f0 alone is the left column's width; the right column stacks f1 over f2.
            GeometryCase(name: "grid of three", layout: .grid, fractions: [0.5, 0.25, 0.25], frames: [
                CGRect(x: 100, y: 50, width: 496, height: 600),
                CGRect(x: 604, y: 50, width: 496, height: 296),
                CGRect(x: 604, y: 354, width: 496, height: 296),
            ]),
            // Columns at c = f0 + f2 = 0.5; left rows 0.3:0.2, right rows 0.2:0.3.
            GeometryCase(name: "grid of four", layout: .grid, fractions: [0.3, 0.2, 0.2, 0.3], frames: [
                CGRect(x: 100, y: 50, width: 496, height: 355.2),
                CGRect(x: 604, y: 50, width: 496, height: 236.8),
                CGRect(x: 100, y: 413.2, width: 496, height: 236.8),
                CGRect(x: 604, y: 294.8, width: 496, height: 355.2),
            ]),
        ]

        for entry in cases {
            let tabIDs = entry.fractions.map { _ in UUID() }
            // A case whose fractions are invalid for the schema would poison every lookup.
            let split = try Session2Split(id: UUID(), tabIDs: tabIDs, layout: entry.layout, fractions: entry.fractions)
            let frames = split.frames(in: area, gap: 8)
            XCTAssertEqual(frames.count, tabIDs.count, entry.name)
            for (index, tabID) in tabIDs.enumerated() {
                let frame = try XCTUnwrap(frames[tabID], entry.name)
                assertRect(frame, equals: entry.frames[index], entry.name)
            }
        }

        // A width-1 rect can't host gap 8: the effective gap clamps, panes collapse to
        // zero-size frames, and nothing reports a negative size or steps past the edge.
        let narrowIDs = [UUID(), UUID(), UUID(), UUID()]
        let narrow = try Session2Split(
            id: UUID(),
            tabIDs: narrowIDs,
            layout: .sideBySide,
            fractions: [0.25, 0.25, 0.25, 0.25]
        )
        for tabID in narrowIDs {
            let frame = try XCTUnwrap(narrow.frames(in: CGRect(x: 0, y: 0, width: 1, height: 600), gap: 8)[tabID])
            XCTAssertGreaterThanOrEqual(frame.width, 0)
            XCTAssertGreaterThanOrEqual(frame.minX, 0)
            XCTAssertLessThanOrEqual(frame.maxX, 1)
        }
        // Grids nest strips in both axes: same guarantee in a two-column, 1×3 box.
        let narrowGrid = try Session2Split(
            id: UUID(),
            tabIDs: narrowIDs,
            layout: .grid,
            fractions: [0.25, 0.25, 0.25, 0.25]
        )
        for tabID in narrowIDs {
            let frame = try XCTUnwrap(narrowGrid.frames(in: CGRect(x: 0, y: 0, width: 1, height: 3), gap: 8)[tabID])
            XCTAssertGreaterThanOrEqual(frame.width, 0)
            XCTAssertGreaterThanOrEqual(frame.height, 0)
            XCTAssertLessThanOrEqual(frame.maxX, 1)
            XCTAssertLessThanOrEqual(frame.maxY, 3)
        }
    }

    /// Regression: list adjacency gave a removed grid pane's area to a diagonal
    /// pane, and reinterpreting area shares moved the untouched column.
    func testGridPaneRemovalPreservesFramesWhereTheSmallerGridAllowsIt() throws {
        let ids = (0..<4).map { _ in UUID() }
        for fractions in [[0.25, 0.25, 0.25, 0.25], [0.3, 0.15, 0.2, 0.35]] {
            let grid = try Session2Split(id: UUID(), tabIDs: ids, layout: .grid, fractions: fractions)
            let before = grid.frames(in: area, gap: 8)
            for removed in [0, 2] {
                let three = try XCTUnwrap(grid.removingPane(tab: ids[removed]))
                let after = three.frames(in: area, gap: 8)
                // Collapsing the left column is expressible; neither right pane moves,
                // including the pane diagonally opposite the removed one.
                for untouched in [1, 3] {
                    assertRect(try XCTUnwrap(after[ids[untouched]]), equals: try XCTUnwrap(before[ids[untouched]]),
                               "4→3 untouched right column", accuracy: 1)
                }
                let left = three.tabIDs[0]
                for right in [ids[1], ids[3]] {
                    let two = try XCTUnwrap(three.removingPane(tab: right))
                    assertRect(try XCTUnwrap(two.frames(in: area, gap: 8)[left]),
                               equals: try XCTUnwrap(after[left]), "3→2 untouched left column", accuracy: 1)
                    XCTAssertEqual(two.layout, .sideBySide)
                }
            }
        }
        // The schema cannot express a full-height right column with two left panes.
        // In this case only edge neighbors inherit B's area; diagonal C keeps its area,
        // and the closest pane order is chosen in the representable three-pane grid.
        let equal = try Session2Split(id: UUID(), tabIDs: ids, layout: .grid, fractions: [0.25, 0.25, 0.25, 0.25])
        let withoutB = try XCTUnwrap(equal.removingPane(tab: ids[1]))
        let shares = Dictionary(uniqueKeysWithValues: zip(withoutB.tabIDs, withoutB.fractions))
        XCTAssertEqual(try XCTUnwrap(shares[ids[0]]), 0.375, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(shares[ids[2]]), 0.25, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(shares[ids[3]]), 0.375, accuracy: 1e-9)
        XCTAssertEqual(withoutB.tabIDs, [ids[0], ids[3], ids[2]])
    }

    // MARK: Dropping a tab on the page

    /// `mac-sidebar-drag-split` D1, D2: a dropped tab splits the pane under it along the split's
    /// own direction and takes half its share; every other pane keeps its frame. Shapes the flat
    /// model can't hold exactly are refused rather than repaired.
    func testDroppingSplitsThePaneUnderThePointerAndMovesNothingElse() throws {
        let ids = (0 ..< 3).map { _ in UUID() }
        let tab = UUID()
        func zone(_ pane: UUID, _ edge: PaneDirection) -> SplitDropZone { SplitDropZone(pane: pane, edge: edge) }

        // Stacked: the bottom half of the top pane; the second pane keeps its frame.
        let stacked = try Session2Split(id: UUID(), tabIDs: Array(ids.prefix(2)), layout: .stacked, fractions: [0.5, 0.5])
        let rows = try XCTUnwrap(Session2Split.dropping(tab, on: zone(ids[0], .down), into: stacked))
        XCTAssertEqual(rows.tabIDs, [ids[0], tab, ids[1]])
        assertShares(rows.fractions, [0.25, 0.25, 0.5])
        XCTAssertEqual(rows.id, stacked.id)
        XCTAssertNil(Session2Split.dropping(tab, on: zone(ids[0], .left), into: stacked), "a stacked split splits along its rows")

        // A grid of two lays out side by side and becomes a strip of three.
        let pair = try Session2Split(id: UUID(), tabIDs: Array(ids.prefix(2)), layout: .grid, fractions: [0.6, 0.4])
        let strip = try XCTUnwrap(Session2Split.dropping(tab, on: zone(ids[1], .left), into: pair))
        XCTAssertEqual(strip.layout, .sideBySide)
        XCTAssertEqual(strip.tabIDs, [ids[0], tab, ids[1]])
        assertShares(strip.fractions, [0.6, 0.2, 0.2])

        // A grid of three: only the tall pane takes a drop, making a 2 × 2 whose right column stays.
        let three = try Session2Split(id: UUID(), tabIDs: ids, layout: .grid, fractions: [0.5, 0.3, 0.2])
        let before = three.frames(in: area, gap: 8)
        for edge in [PaneDirection.up, .down] {
            let four = try XCTUnwrap(Session2Split.dropping(tab, on: zone(ids[0], edge), into: three))
            XCTAssertEqual(four.tabIDs, edge == .up ? [tab, ids[1], ids[0], ids[2]] : [ids[0], ids[1], tab, ids[2]])
            let after = four.frames(in: area, gap: 8)
            for kept in [ids[1], ids[2]] {
                assertRect(try XCTUnwrap(after[kept]), equals: try XCTUnwrap(before[kept]), "grid 3→4 right column", accuracy: 0.001)
            }
            let tall = try XCTUnwrap(before[ids[0]])
            XCTAssertEqual(try XCTUnwrap(after[tab]).width, tall.width, accuracy: 0.001)
        }
        XCTAssertNil(Session2Split.dropping(tab, on: zone(ids[1], .down), into: three), "a right pane of a grid of three")
        XCTAssertNil(Session2Split.dropping(tab, on: zone(ids[0], .left), into: three))

        // Refused: a pane whose half would fall under the floor, a member, a full split.
        let thin = try Session2Split(id: UUID(), tabIDs: Array(ids.prefix(2)), layout: .sideBySide, fractions: [0.88, 0.12])
        XCTAssertNil(Session2Split.dropping(tab, on: zone(ids[1], .right), into: thin))
        XCTAssertNil(Session2Split.dropping(ids[1], on: zone(ids[0], .right), into: thin))
        let full = try XCTUnwrap(Session2Split.dropping(tab, on: zone(ids[0], .right), into: three.withLayout(.sideBySide)))
        XCTAssertNil(Session2Split.dropping(UUID(), on: zone(ids[0], .left), into: full))
    }

    // MARK: Resize

    /// Focus by direction (mac-pane-controls D2): the pane sharing the edge on that side,
    /// nearest centre first, ties to the top; nothing at the split's edge. `removingPane`
    /// uses the same rule, so grid removal (tested above) covers it on every side.
    func testDirectionalNeighbors() throws {
        let ids = (0 ..< 4).map { _ in UUID() }
        // Three: pane 0 is the full-height left column; 1 over 2 on the right.
        let three = try Session2Split(id: UUID(), tabIDs: Array(ids.prefix(3)), layout: .grid, fractions: [0.5, 0.25, 0.25])
        XCTAssertEqual(three.neighbors(of: ids[0], toward: .right), [ids[1], ids[2]], "a tie goes to the top")
        XCTAssertEqual(three.neighbors(of: ids[0], toward: .left), [])
        XCTAssertEqual(three.neighbors(of: ids[0], toward: .up), [])
        XCTAssertEqual(three.neighbors(of: ids[2], toward: .up), [ids[1]])
        XCTAssertEqual(three.neighbors(of: ids[2], toward: .left), [ids[0]])
        XCTAssertEqual(three.neighbors(of: ids[1], toward: .down), [ids[2]])
        // Four: 0 1 / 2 3. A short top-left pane still only meets the pane beside it.
        let four = try Session2Split(id: UUID(), tabIDs: ids, layout: .grid, fractions: [0.1, 0.4, 0.4, 0.1])
        XCTAssertEqual(four.neighbors(of: ids[0], toward: .right), [ids[1]])
        XCTAssertEqual(four.neighbors(of: ids[0], toward: .down), [ids[2]])
        XCTAssertEqual(four.neighbors(of: ids[3], toward: .left), [ids[2]])
        XCTAssertEqual(four.neighbors(of: ids[3], toward: .down), [])
        // Strips: only the next pane along the strip.
        let row = try Session2Split(id: UUID(), tabIDs: Array(ids.prefix(3)), layout: .sideBySide, fractions: [0.2, 0.5, 0.3])
        XCTAssertEqual(row.neighbors(of: ids[1], toward: .right), [ids[2]])
        XCTAssertEqual(row.neighbors(of: ids[1], toward: .up), [])
        let column = try Session2Split(id: UUID(), tabIDs: Array(ids.prefix(2)), layout: .stacked, fractions: [0.5, 0.5])
        XCTAssertEqual(column.neighbors(of: ids[0], toward: .down), [ids[1]])
        XCTAssertEqual(column.neighbors(of: ids[0], toward: .right), [])
    }

    /// A drag scales the two sides of the divider (ratios off the divider kept), clamps
    /// past the 7% floor, and keeps the sum at 1. Each layout resizes along each axis its
    /// dividers travel; a divider that doesn't belong to the layout changes nothing.
    func testResizingClampsAtTheFloorKeepsRatiosAndSumsToOne() throws {
        let threeIDs = [UUID(), UUID(), UUID()]
        let sideBySide = try Session2Split(
            id: UUID(),
            tabIDs: threeIDs,
            layout: .sideBySide,
            fractions: [0.5, 0.25, 0.25]
        )
        // Divider past pane 0 along the width; panes 1 and 2 keep their 1:1 ratio.
        assertFractions(sideBySide.resizing(divider: .panes(after: 0), to: 0.6), equal: [0.6, 0.2, 0.2])
        // Dragging past the far edge clamps so panes 1 and 2 sit at the 7% floor.
        assertFractions(sideBySide.resizing(divider: .panes(after: 0), to: 0.99), equal: [0.86, 0.07, 0.07])
        // Dragging the other way past the edge clamps pane 0 at the floor.
        assertFractions(sideBySide.resizing(divider: .panes(after: 0), to: 0.0), equal: [0.07, 0.465, 0.465])

        // Stacked travels along the height with the same math.
        let pair = try Session2Split(
            id: UUID(),
            tabIDs: [UUID(), UUID()],
            layout: .stacked,
            fractions: [0.5, 0.5]
        )
        assertFractions(pair.resizing(divider: .panes(after: 0), to: 0.01), equal: [0.07, 0.93])

        // A four-pane grid resizes along both axes: the column divider scales all four
        // panes (each column keeps its row ratio), the row divider moves one column's pair.
        let gridIDs = [UUID(), UUID(), UUID(), UUID()]
        let grid = try Session2Split(
            id: UUID(),
            tabIDs: gridIDs,
            layout: .grid,
            fractions: [0.25, 0.25, 0.25, 0.25]
        )
        // Two stacked panes can't both fit in 10%: the column clamps at 14%.
        assertFractions(grid.resizing(divider: .gridColumns, to: 0.1), equal: [0.07, 0.43, 0.07, 0.43])
        // Right column, pane 1 over pane 3: 90% of the height clamps pane 3 at the floor.
        assertFractions(grid.resizing(divider: .gridRows(column: 1), to: 0.9), equal: [0.25, 0.43, 0.25, 0.07])

        // A three-pane grid: pane 0 is the left column; panes 1 and 2 stack right.
        let gridOfThree = try Session2Split(
            id: UUID(),
            tabIDs: threeIDs,
            layout: .grid,
            fractions: [0.5, 0.25, 0.25]
        )
        assertFractions(gridOfThree.resizing(divider: .gridColumns, to: 0.8), equal: [0.8, 0.1, 0.1])
        assertFractions(gridOfThree.resizing(divider: .gridRows(column: 1), to: 0.75), equal: [0.5, 0.375, 0.125])

        // Four equal panes dragged hard to either edge: the tails clamp at exactly the
        // floor (scaling arithmetic alone leaves 0.06999… there; the repair absorbs it).
        let equals = try Session2Split(
            id: UUID(),
            tabIDs: gridIDs,
            layout: .sideBySide,
            fractions: [0.25, 0.25, 0.25, 0.25]
        )
        assertFractions(equals.resizing(divider: .panes(after: 0), to: 0.99), equal: [0.79, 0.07, 0.07, 0.07])
        assertFractions(equals.resizing(divider: .panes(after: 0), to: 0.01), equal: [0.07, 0.31, 0.31, 0.31])
        // …and the same drag against a three-pane grid's row divider, dragged to the end.
        let equalThree = try Session2Split(
            id: UUID(),
            tabIDs: threeIDs,
            layout: .grid,
            fractions: [1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0]
        )
        assertFractions(equalThree.resizing(divider: .gridRows(column: 1), to: 1), equal: [1.0 / 3.0, 1.0 / 3.0 + 1.0 / 3.0 - 0.07, 0.07])

        // A two-pane grid has no row dividers: a stale one mid-drag is a no-op.
        let twoGrid = try Session2Split(
            id: UUID(),
            tabIDs: [UUID(), UUID()],
            layout: .grid,
            fractions: [0.5, 0.5]
        )
        XCTAssertEqual(twoGrid.resizing(divider: .gridRows(column: 0), to: 0.5), twoGrid)
        XCTAssertEqual(twoGrid.resizing(divider: .gridRows(column: 1), to: 0.5), twoGrid)

        // Dividers that don't exist in the layout, and a non-finite drag, change nothing.
        XCTAssertEqual(gridOfThree.resizing(divider: .gridRows(column: 0), to: 0.5), gridOfThree)
        XCTAssertEqual(pair.resizing(divider: .gridRows(column: 1), to: 0.5), pair)
        XCTAssertEqual(pair.resizing(divider: .panes(after: 3), to: 0.5), pair)
        XCTAssertEqual(pair.resizing(divider: .panes(after: 0), to: .nan), pair)

        // A hundred seeded random drags across layouts and pane counts: every result is a
        // schema-valid split — pane count preserved, floor held exactly, sum at 1.
        var state: UInt64 = 0x4D33_5F37_61AA_09C1
        func nextRandom() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        let layouts: [Session2Split.Layout] = [.sideBySide, .stacked, .grid]
        for _ in 0 ..< 100 {
            let count = 2 + Int(nextRandom() * 3)
            let raw = (0 ..< count).map { _ in Swift.max(nextRandom(), 1e-6) }
            let headroom = 1.0 - Double(count) * SessionSnapshot2.minimumPaneFraction
            let rawSum = raw.reduce(0, +)
            let fractions = raw.map { SessionSnapshot2.minimumPaneFraction + $0 / rawSum * headroom }
            let ids = (0 ..< count).map { _ in UUID() }
            let layout = layouts[Int(nextRandom() * 3)]
            let split = try XCTUnwrap(try? Session2Split(id: UUID(), tabIDs: ids, layout: layout, fractions: fractions))
            let divider = split.dividers[Int(nextRandom() * Double(split.dividers.count))]
            let resized = split.resizing(divider: divider, to: nextRandom() * 1.4 - 0.2)
            XCTAssertEqual(resized.fractions.count, count)
            for fraction in resized.fractions {
                XCTAssertGreaterThanOrEqual(fraction, SessionSnapshot2.minimumPaneFraction)
            }
            XCTAssertEqual(resized.fractions.reduce(0, +), 1.0, accuracy: 1e-9)
        }
    }

    // MARK: Assertions

    private func assertFractions(
        _ split: Session2Split,
        equal expected: [Double],
        accuracy: Double = 1e-9,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(split.fractions.count, expected.count, file: file, line: line)
        for (actual, expected) in zip(split.fractions, expected) {
            XCTAssertEqual(actual, expected, accuracy: accuracy, file: file, line: line)
            // The floor is a hard schema limit: repair guarantees it exactly.
            XCTAssertGreaterThanOrEqual(actual, SessionSnapshot2.minimumPaneFraction, file: file, line: line)
        }
        XCTAssertEqual(split.fractions.reduce(0, +), 1.0, accuracy: 1e-9, file: file, line: line)
    }

    private func assertShares(_ shares: [Double], _ expected: [Double], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(shares.count, expected.count, file: file, line: line)
        for (share, value) in zip(shares, expected) { XCTAssertEqual(share, value, accuracy: 1e-9, file: file, line: line) }
    }

    private func assertRect(
        _ actual: CGRect,
        equals expected: CGRect,
        _ name: String,
        accuracy: CGFloat = 1e-9,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: accuracy, name, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: accuracy, name, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: accuracy, name, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: accuracy, name, file: file, line: line)
    }
}
