// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

/// mac-sidebar-folders F2–F4: whatever happens to the outline, every tab is in it exactly
/// once, nothing is deeper than three levels, and split partners stay together.
final class TabOutlineTests: XCTestCase {
    private func assertSound(_ outline: TabOutline, flat: [UUID], splits: [[UUID]] = [], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(outline.tabIDs.sorted(by: { $0.uuidString < $1.uuidString }), flat.sorted(by: { $0.uuidString < $1.uuidString }),
                       "every tab once", file: file, line: line)
        XCTAssertTrue(outline.folders.allSatisfy { outline.depth(of: $0.id) <= TabOutline.maxDepth }, "no deeper than three", file: file, line: line)
        for members in splits {
            XCTAssertEqual(Set(members.map { outline.parent(ofTab: $0) }).count, 1, "split partners share a folder", file: file, line: line)
        }
    }

    func testFoldersNestMoveFoldAndReconcileWithoutLosingOrDoublingATab() throws {
        let tabs = (0..<8).map { _ in UUID() }
        var outline = TabOutline(nodes: tabs.map { .tab($0) })
        let split = [tabs[4], tabs[5]]

        // A folder made from a tab takes its place; its split partner comes along.
        let work = try outline.makeFolder(title: "  Work \n", at: try XCTUnwrap(outline.place(ofTab: tabs[1])), holding: [tabs[1]])
        XCTAssertEqual(work.title, "Work")
        XCTAssertEqual(outline.tabIDs, tabs, "a folder made in place keeps the flat order")
        let docs = try outline.makeFolder(title: nil, at: .inside(work.id, nil), holding: [tabs[4]], groups: [split])
        XCTAssertEqual(docs.title, TabOutline.defaultTitle)
        XCTAssertEqual(outline.tabs(in: docs.id), split, "a split moves whole")
        let deep = try outline.makeFolder(title: "Deep", at: .inside(docs.id, nil))
        XCTAssertThrowsError(try outline.makeFolder(title: "Too deep", at: .inside(deep.id, nil))) {
            XCTAssertEqual($0 as? TabOutlineError, .folderTooDeep)
        }
        XCTAssertFalse(outline.canMove(folder: work.id, to: .inside(deep.id, nil)), "never inside itself")
        let side = try outline.makeFolder(title: "Side", at: .top(nil))
        XCTAssertFalse(outline.canMove(folder: work.id, to: .inside(side.id, nil)), "Work holds three levels: no room under Side")
        try outline.moveTab(tabs[7], to: .inside(deep.id, nil))
        XCTAssertEqual(outline.depth(of: deep.id), 3)
        assertSound(outline, flat: tabs, splits: [split])

        // Folded: hidden rows, but the selected tab (and its split partner) stays in sight
        // under the outermost folded heading, one level in.
        try outline.setFolded(work.id, true)
        let lines = outline.lines(showing: Set(split))
        XCTAssertEqual(lines.filter { if case .tab = $0 { true } else { false } }.count, 4 + 2, "four loose tabs and the selected split")
        let workLine = try XCTUnwrap(lines.firstIndex { if case let .folder(folder, 0, 4) = $0 { folder.id == work.id } else { false } })
        XCTAssertEqual(lines[workLine + 1], .tab(tabs[4], depth: 1))
        XCTAssertEqual(lines[workLine + 2], .tab(tabs[5], depth: 1))
        XCTAssertFalse(lines.contains(.tab(tabs[1], depth: 1)), "the rest stay folded")

        // Deleting Work: what it held takes its place, in order.
        let held = try outline.deleteFolder(work.id)
        XCTAssertEqual(Set(held), Set([tabs[1], tabs[4], tabs[5], tabs[7]]))
        XCTAssertNil(outline.folder(work.id))
        XCTAssertNotNil(outline.folder(docs.id), "folders inside move up too")
        XCTAssertEqual(outline.depth(of: deep.id), 2)
        assertSound(outline, flat: tabs, splits: [split])

        // A stale or edited file: a tab that is gone, one named twice, one it doesn't know,
        // a split partner elsewhere, and a folder four deep.
        let newcomer = UUID()
        let level4 = TabFolder(id: UUID(), title: "Four", isFolded: false)
        var stale = TabOutline(nodes: [
            .tab(tabs[0]), .tab(UUID()), .tab(tabs[0]),
            .folder(TabFolder(id: UUID(), title: "A", isFolded: true), [
                .tab(tabs[1]),
                .folder(TabFolder(id: UUID(), title: "B", isFolded: false), [
                    .folder(TabFolder(id: UUID(), title: "C", isFolded: false), [.folder(level4, [.tab(tabs[2])])]),
                    .tab(tabs[4]),
                ]),
            ]),
            .tab(tabs[5]), .tab(tabs[3]),
        ])
        let flat = [tabs[0], tabs[1], tabs[2], tabs[4], tabs[5], tabs[3], newcomer]
        stale.reconcile(with: flat, splits: [split])
        assertSound(stale, flat: flat, splits: [split])
        XCTAssertNil(stale.folder(level4.id), "a fourth level gives its contents to the third")
        XCTAssertEqual(stale.parent(ofTab: tabs[2]), stale.folders.first { $0.title == "C" }?.id)
        XCTAssertEqual(stale.parent(ofTab: tabs[5]), stale.parent(ofTab: tabs[4]), "the partner joined the first member")
        XCTAssertEqual(stale.tabIDs.last, newcomer, "an unknown tab is loose after its flat predecessor's row")
        XCTAssertNil(stale.parent(ofTab: newcomer))

        // Past the folder count, the rest flatten in place.
        var many = TabOutline(nodes: (0..<(TabOutline.maxFolders + 2)).map { index in
            .folder(TabFolder(id: UUID(), title: "F\(index)", isFolded: false), [.tab(tabs[index % tabs.count])])
        })
        many.reconcile(with: tabs, splits: [])
        XCTAssertEqual(many.folders.count, TabOutline.maxFolders)
        assertSound(many, flat: tabs)
    }

    /// F9: where a drag lands, line by line, and the move it makes.
    func testDropsLandBesideIntoAndOutOfFoldersAndNeverInsideThemselves() throws {
        let t = (0..<8).map { _ in UUID() }
        let split = [t[2], t[3]]
        let deep = TabFolder(id: UUID(), title: "Deep", isFolded: false)
        let docs = TabFolder(id: UUID(), title: "Docs", isFolded: false)
        let work = TabFolder(id: UUID(), title: "Work", isFolded: false)
        let side = TabFolder(id: UUID(), title: "Side", isFolded: true)
        var outline = TabOutline(nodes: [
            .tab(t[0]),
            .folder(work, [.tab(t[1]), .folder(docs, [.folder(deep, []), .tab(t[2]), .tab(t[3])])]),
            .tab(t[4]),
            .folder(side, [.tab(t[5]), .tab(t[6])]),
            .tab(t[7]),
        ])
        // Drawn 28 pt high, 2 pt apart; t5 is selected, so it shows under folded Side.
        let lines = outline.lines(showing: [t[5]])
        XCTAssertEqual(lines.count, 11)
        let drawn = lines.enumerated().map { TabOutline.DrawnLine(line: $1, minY: Double($0 * 30), maxY: Double($0 * 30 + 28)) }
        func drop(_ item: TabOutline.Ref, y: Double, level: Int = 9) -> TabOutline.Drop? {
            outline.drop(carrying: item, y: y, level: level, lines: drawn, groups: [split])
        }

        // Beside a tab, by its halves, the mark midway in the gap; at the top's start and end
        // beyond the lines.
        XCTAssertEqual(drop(.tab(t[0]), y: 215), .init(spot: .before(.tab(t[4])), mark: .gap(y: 209, depth: 0)))
        XCTAssertEqual(drop(.tab(t[0]), y: -5)?.spot, .top(last: false))
        XCTAssertEqual(drop(.tab(t[0]), y: 400), .init(spot: .top(last: true), mark: .gap(y: 328, depth: 0)))
        // An open folder's heading: before it in the upper third, else first inside.
        XCTAssertEqual(drop(.tab(t[0]), y: 32)?.spot, .before(.folder(work.id)))
        XCTAssertEqual(drop(.tab(t[0]), y: 50), .init(spot: .into(work.id, first: true), mark: .gap(y: 59, depth: 1)))
        // A folded heading, with the selected tab shown under it, and an empty one: last
        // inside, the heading lit.
        XCTAssertEqual(drop(.tab(t[0]), y: 262), .init(spot: .into(side.id, first: false), mark: .heading(side.id)))
        XCTAssertEqual(drop(.tab(t[0]), y: 280)?.spot, .into(side.id, first: false))
        XCTAssertEqual(drop(.tab(t[0]), y: 140), .init(spot: .into(deep.id, first: false), mark: .heading(deep.id)))
        // A split is one block. Under a folder's last line, the pointer's level picks how far out.
        XCTAssertEqual(drop(.tab(t[0]), y: 200, level: 0), .init(spot: .after(.folder(work.id)), mark: .gap(y: 209, depth: 0)))
        XCTAssertEqual(drop(.tab(t[0]), y: 200, level: 1), .init(spot: .after(.folder(docs.id)), mark: .gap(y: 209, depth: 1)))
        XCTAssertEqual(drop(.tab(t[0]), y: 200), .init(spot: .after(.tab(t[3])), mark: .gap(y: 209, depth: 2)))
        XCTAssertEqual(drop(.tab(t[0]), y: 155)?.spot, .before(.tab(t[2])))
        // Never over itself, its split, or inside a dragged folder; never too deep. The
        // selected tab under folded Side stays put on its own line.
        XCTAssertNil(drop(.tab(t[2]), y: 200))
        XCTAssertNil(drop(.tab(t[5]), y: 285))
        // Over its own line, moving left takes a folder's last tab out a level, and the
        // dragged rows don't hide the folder's end from the row above them.
        XCTAssertEqual(drop(.tab(t[3]), y: 200, level: 1)?.spot, .after(.folder(docs.id)))
        XCTAssertEqual(drop(.tab(t[5]), y: 285, level: 0)?.spot, .after(.folder(side.id)))
        XCTAssertEqual(drop(.tab(t[2]), y: 140, level: 0), .init(spot: .after(.folder(work.id)), mark: .gap(y: 149, depth: 0)))
        XCTAssertNil(drop(.folder(work.id), y: 65))
        XCTAssertNil(drop(.folder(work.id), y: 95))
        XCTAssertNil(drop(.folder(work.id), y: 262), "Work holds three levels: none fit under Side")
        XCTAssertEqual(drop(.folder(docs.id), y: 262)?.spot, .into(side.id, first: false))

        // The moves: a split goes whole, a folder takes what it holds, a no-op stays one.
        try outline.move(.tab(t[3]), to: .after(.folder(work.id)), groups: [split])
        XCTAssertNil(outline.parent(ofTab: t[2]))
        XCTAssertEqual(outline.tabIDs, [t[0], t[1], t[2], t[3], t[4], t[5], t[6], t[7]])
        try outline.move(.tab(t[0]), to: .into(side.id, first: false))
        XCTAssertEqual(outline.tabs(in: side.id), [t[5], t[6], t[0]])
        try outline.move(.folder(docs.id), to: .into(side.id, first: true))
        XCTAssertEqual(outline.depth(of: deep.id), 3)
        XCTAssertThrowsError(try outline.move(.folder(side.id), to: .into(deep.id, first: false))) {
            XCTAssertEqual($0 as? TabOutlineError, .folderTooDeep)
        }
        let before = outline
        try outline.move(.tab(t[1]), to: .before(.tab(t[1])))
        XCTAssertEqual(outline, before)
        try outline.move(.tab(t[7]), to: .before(.folder(work.id)))
        XCTAssertEqual(outline.tabIDs.prefix(2), [t[7], t[1]])
        assertSound(outline, flat: t, splits: [split])

        // A session without folders reorders through a loose outline.
        var flat = TabOutline(nodes: t.prefix(3).map { .tab($0) })
        try flat.move(.tab(t[2]), to: .top(last: false))
        XCTAssertEqual(flat.tabIDs, [t[2], t[0], t[1]])

        // Picked tabs dragged together (slice 4): another picked line counts as the dragged
        // item's own, and they land in their order; beside one of them nothing moves.
        var picked = TabOutline(nodes: t.prefix(5).map { .tab($0) })
        let pickedLines = picked.lines().enumerated().map { TabOutline.DrawnLine(line: $1, minY: Double($0 * 30), maxY: Double($0 * 30 + 28)) }
        XCTAssertNil(picked.drop(carrying: .tab(t[3]), with: [t[1]], y: 35, level: 0, lines: pickedLines))
        XCTAssertEqual(picked.drop(carrying: .tab(t[3]), with: [t[1]], y: 5, level: 0, lines: pickedLines)?.spot, .before(.tab(t[0])))
        try picked.move(tabs: [t[1], t[3]], to: .before(.tab(t[0])))
        XCTAssertEqual(picked.tabIDs, [t[1], t[3], t[0], t[2], t[4]])
        let settled = picked
        try picked.move(tabs: [t[1], t[3]], to: .after(.tab(t[1])))
        XCTAssertEqual(picked, settled)
    }
}
