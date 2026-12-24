// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels
import XCTest
@testable import RaindropImport

/// The planner's rules on one made-up profile: favorites first into tiles, pinned tabs of
/// every space before any unpinned ones, splits whole or not at all, overflow and unpinned
/// tabs to the Reading List, names made unique, colours and symbols mapped, skipped spaces,
/// and identifiers chosen up front.
final class ImportPlannerTests: XCTestCase {
    private static let palette = ImportPalette(
        colors: [
            .init(name: "blue", red: 0.0, green: 0.48, blue: 1.0),
            .init(name: "red", red: 1.0, green: 0.23, blue: 0.19),
            .init(name: "green", red: 0.2, green: 0.78, blue: 0.35),
            .init(name: "gray", red: 0.56, green: 0.56, blue: 0.58, isNeutral: true),
        ],
        symbols: ["square.grid.2x2", "briefcase.fill", "lightbulb.fill", "house.fill"],
        fallbackSymbol: "square.grid.2x2"
    )

    func testBudgetOrderNamesAppearanceAndSkips() {
        let profile = ImportedProfile(
            id: "Default", name: "Main", isDefault: true,
            spaces: [
                space("s1", "Work", emoji: "💼", color: ImportedColor(red: 0.9, green: 0.1, blue: 0.1),
                      pinned: [tab("p1"), .folder(.init(id: "f", title: "Docs", children: [tab("p2", custom: "Mine")])), split("sv", ["p3", "p4"])],
                      unpinned: [tab("u1"), tab("u2")]),
                space("s2", "work", icon: "bulb", pinned: [tab("p5"), split("sv2", ["p6", "p7", "p8", "p9", "p10"])], unpinned: [tab("u3")]),
                space("s3", "", pinned: [], unpinned: []),
                space("s4", "Gone", pinned: [tab("p11")], unpinned: []),
                space("s5", "Done", pinned: [tab("p12")], unpinned: []),
                space("s6", "Home life", color: ImportedColor(red: 0.5, green: 0.5, blue: 0.52), pinned: [tab("p13")], unpinned: []),
            ],
            favorites: [plain("fav1"), plain("fav2"), plain("fav3")],
            library: nil
        )
        var counter = 0
        let makeID = { () -> UUID in
            counter += 1
            return UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", counter))!
        }
        let target = ImportTarget(
            tabAllowance: 12,
            tileRoom: 1,
            existingTileURLs: [url("fav2")],
            existingSessionNames: ["WORK", "Work (imported)"],
            alreadyImportedSpaceIDs: ["s5"],
            leftOutSpaceIDs: ["s4"],
            unpinnedAsTabs: true,
            palette: Self.palette
        )

        let plan = ImportPlanner.plan(profile, target: target, makeID: makeID)

        // Favorites: fav1 tiled, fav2 already tiled, fav3 over the tile room → Reading List.
        XCTAssertEqual(plan.tiles.map(\.url), [url("fav1")])
        // Allowance 12 − 1 tile = 11. Pinned first, in space order: p1 p2 p3 p4 (s1), p5, the
        // 5-tab split trimmed to 4 (p6–p9) plus p10 after it, p13 (s6) = 11. Then unpinned: none fit.
        XCTAssertEqual(plan.sessions.map(\.sourceID), ["s1", "s2", "s3", "s6"])
        XCTAssertEqual(plan.sessions[0].tabs.map(\.url), ["p1", "p2", "p3", "p4"].map(url))
        XCTAssertEqual(plan.sessions[0].tabs[1].folderPath, ["Docs"])
        XCTAssertEqual(plan.sessions[1].tabs.map(\.url), ["p5", "p6", "p7", "p8", "p9", "p10"].map(url))
        XCTAssertEqual(plan.sessions[3].tabs.map(\.url), [url("p13")])
        XCTAssertTrue(plan.sessions.flatMap(\.tabs).allSatisfy(\.wasPinned))
        XCTAssertEqual(plan.addedCount, 12)
        XCTAssertEqual(plan.readingList.map(\.url), ["fav3", "u1", "u2", "u3"].map(url))
        // Splits carry the planned tab IDs.
        XCTAssertEqual(plan.sessions[0].splits.first?.tabIDs, Array(plan.sessions[0].tabs[2...3].map(\.id)))
        XCTAssertEqual(plan.sessions[1].splits.first?.tabIDs.count, 4)

        // Names: case-insensitive clashes get a suffix; an empty name gets "Space 1".
        XCTAssertEqual(plan.sessions.map(\.name), ["Work (imported 2)", "work (imported 3)", "Space 1", "Home life"])
        // Colours: red maps to red, a gray to gray, the colourless ones cycle the hues.
        XCTAssertEqual(plan.sessions.map(\.color), ["red", "blue", "red", "gray"])
        // Symbols: the emoji, Arc's icon, the fallback, a word in the name.
        XCTAssertEqual(plan.sessions.map(\.symbol), ["briefcase.fill", "lightbulb.fill", "square.grid.2x2", "house.fill"])
        XCTAssertEqual(plan.sessions[0].emoji, "💼")

        // IDs are the generator's, in planning order, and unique.
        let ids = plan.tiles.map(\.id) + plan.sessions.flatMap { [$0.id] + $0.tabs.map(\.id) + $0.splits.map(\.id) }
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(plan.tiles.first?.id.uuidString, "00000000-0000-0000-0000-000000000001")

        let notes = Dictionary(plan.notes.map { ("\($0.kind.rawValue)/\($0.detail ?? "")", $0.count) }, uniquingKeysWith: +)
        XCTAssertEqual(notes["favoriteAlreadyTiled/"], 1)
        XCTAssertEqual(notes["favoriteOverTileLimit/"], 1)
        XCTAssertEqual(notes["movedToReadingList/overflow"], 3)
        XCTAssertEqual(notes["movedToReadingList/favorites"], 1)
        XCTAssertEqual(notes["splitTrimmed/"], 1)
        XCTAssertEqual(notes["folderFlattened/"], 1)
        XCTAssertEqual(notes["customTitleDropped/"], 1)
        XCTAssertEqual(notes["spaceLeftOut/"], 1)
        XCTAssertEqual(notes["spaceAlreadyImported/"], 1)
        XCTAssertEqual(notes["colorAssigned/"], 2)
    }

    /// Folders come as a tree within the destination's limits; past each one a folder's
    /// contents take its place, counted: a fourth level, a session's count, the room in all
    /// (shared by every space). A folder comes even when its tabs overflow to the Reading List.
    func testFoldersComeWithinDepthCountAndRoom() {
        func folder(_ id: String, folded: Bool = false, _ children: [ImportedNode]) -> ImportedNode {
            .folder(ImportedFolder(id: id, title: id, isFolded: folded, children: children))
        }
        let profile = ImportedProfile(
            id: "Default", name: "Main", isDefault: true,
            spaces: [
                space("s1", "One", pinned: [
                    tab("p1"),
                    folder("A", [tab("p2"), folder("B", folded: true, [folder("C", [folder("D", [tab("p3")])])]), split("sv", ["p4", "p5"])]),
                    folder("E", [tab("p6")]),
                ], unpinned: []),
                space("s2", "Two", pinned: [folder("F", [tab("p7")]), folder("G", [])], unpinned: []),
            ],
            favorites: [], library: nil
        )
        let target = ImportTarget(tabAllowance: 6, tileRoom: 0, folderRoom: 4, folderDepth: 3, foldersPerSession: 3, palette: Self.palette)

        let plan = ImportPlanner.plan(profile, target: target)

        func render(_ nodes: [ImportPlan.Node], _ session: ImportPlan.Session) -> String {
            nodes.map { node in
                switch node {
                case let .tab(id): session.tabs.first { $0.id == id }.map { String($0.sourceID.dropFirst(2)) } ?? "?"
                case let .folder(folder): "\(folder.title)\(folder.isFolded ? "*" : "")[\(render(folder.children, session))]"
                }
            }.joined(separator: " ")
        }
        XCTAssertEqual(plan.sessions.map { render($0.nodes, $0) }, ["p1 A[p2 B*[C[p3]] p4 p5] p6", "F[]"],
                       "D (fourth level) goes into C; E is past the session's 3; G is past the room of 4; p7 doesn't fit")
        for session in plan.sessions {
            func tabs(_ nodes: [ImportPlan.Node]) -> [UUID] {
                nodes.flatMap { node -> [UUID] in
                    switch node {
                    case let .tab(id): [id]
                    case let .folder(folder): tabs(folder.children)
                    }
                }
            }
            XCTAssertEqual(tabs(session.nodes), session.tabs.map(\.id), "every tab once, in the tabs' order")
        }
        XCTAssertEqual(plan.sessions[0].splits.first?.tabIDs, Array(plan.sessions[0].tabs.map(\.id)[3...4]), "a split in a folder")
        XCTAssertEqual(plan.sessions[0].tabs[2].folderPath, ["A", "B", "C", "D"], "the source's path, flattened ones included")
        XCTAssertEqual(plan.sessions[0].folders.map(\.path), [["A"], ["A", "B"], ["A", "B", "C"]])
        XCTAssertEqual(plan.readingList.map(\.url), [url("p7")])
        XCTAssertEqual(plan.notes.first { $0.kind == .folderFlattened }?.count, 3)
    }

    func testUnpinnedGoToReadingListByDefaultAndEmptySpacesCanBeSkipped() {
        let profile = ImportedProfile(
            id: "Default", name: "Main", isDefault: true,
            spaces: [
                space("s1", "Today", pinned: [split("sv", ["p1", "p2"])], unpinned: [tab("u1"), split("sv2", ["u2", "u3"])]),
                space("s2", "Empty", pinned: [], unpinned: []),
            ],
            favorites: [], library: nil
        )
        let target = ImportTarget(tabAllowance: 1, tileRoom: 48, keepsEmptySessions: false, palette: Self.palette)

        let plan = ImportPlanner.plan(profile, target: target)

        // The pinned split needs 2 and only 1 is allowed: it goes whole to the Reading List.
        XCTAssertEqual(plan.sessions.map(\.name), [])
        XCTAssertEqual(plan.readingList.map(\.url), ["p1", "p2", "u1", "u2", "u3"].map(url))
        let kinds = Set(plan.notes.map(\.kind))
        XCTAssertTrue(kinds.isSuperset(of: [.splitDropped, .emptySpaceSkipped, .movedToReadingList]))
        XCTAssertEqual(plan.addedCount, 0)
    }

    // MARK: - Helpers

    private func url(_ name: String) -> URL { URL(string: "https://\(name).test/")! }
    private func plain(_ name: String) -> ImportedTab { ImportedTab(id: "t-\(name)", url: url(name), title: name.uppercased(), customTitle: nil) }
    private func tab(_ name: String, custom: String? = nil) -> ImportedNode {
        .tab(ImportedTab(id: "t-\(name)", url: url(name), title: name.uppercased(), customTitle: custom))
    }
    private func split(_ id: String, _ names: [String]) -> ImportedNode {
        .split(ImportedSplit(id: id, sideBySide: true, tabs: names.map(plain)))
    }
    private func space(
        _ id: String, _ name: String, emoji: String? = nil, icon: String? = nil, color: ImportedColor? = nil,
        pinned: [ImportedNode], unpinned: [ImportedNode]
    ) -> ImportedSpace {
        ImportedSpace(id: id, kind: .space, name: name, emoji: emoji, iconName: icon, color: color, pinned: pinned, unpinned: unpinned)
    }
}
