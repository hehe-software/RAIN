// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

final class Session2SnapshotTests: XCTestCase {
    private let personal = SessionSnapshot2.personalProfileID

    func testSchema2RejectsHostileDocumentsAndKeepsCompatibleOnes() throws {
        let rows: [(String, Session2Error, () throws -> Void)] = [
            ("unsupported version 1", .unsupportedVersion(1), {
                let json = #"{"schemaVersion":1,"windows":[],"spaces":[],"essentials":[]}"#
                _ = try SessionSnapshot2.decoded(from: Data(json.utf8))
            }),
            ("unsupported version 3", .unsupportedVersion(3), {
                let json = #"{"schemaVersion":3,"windows":[],"spaces":[],"essentials":[]}"#
                _ = try SessionSnapshot2.decoded(from: Data(json.utf8))
            }),
            ("malformed root key", .malformed, {
                let json = #"{"schemaVersion":2,"windows":[],"spaces":[],"essentials":[],"bogus":1}"#
                _ = try SessionSnapshot2.decoded(from: Data(json.utf8))
            }),
            ("malformed nested key", .malformed, {
                let json = """
                {"schemaVersion":2,"windows":[{"id":"\(UUID().uuidString)","space":{"kind":"default","profileID":"\(self.personal.uuidString)"},"bogus":true}],"spaces":[],"essentials":[]}
                """
                _ = try SessionSnapshot2.decoded(from: Data(json.utf8))
            }),
            ("malformed frame key", .malformed, {
                _ = try SessionSnapshot2.decoded(from: self.frameDocument(#"{"x":1,"y":2,"width":800,"height":600,"bogus":0}"#))
            }),
            ("duplicate tab", .invalidSnapshot(.duplicateIdentifier), {
                let shared = UUID()
                let first = try self.spaceState(profileID: self.personal, tabIDs: [shared])
                let second = try self.spaceState(profileID: UUID(), tabIDs: [shared])
                _ = try SessionSnapshot2(windows: [], spaces: [first, second], essentials: [])
            }),
            ("window id equals essential id", .invalidSnapshot(.duplicateIdentifier), {
                let lone = try self.tab()
                let windowID = UUID()
                let window = Session2Window(id: windowID, frame: nil, space: .default(profileID: self.personal))
                let space = try Session2SpaceState(
                    space: .default(profileID: self.personal),
                    tabs: [lone],
                    pinnedTabs: [],
                    selectedTabID: lone.id,
                    splits: []
                )
                let essential = try Session2Essential(
                    id: windowID,
                    pinnedURL: URL(string: "https://example.com/")!,
                    url: URL(string: "https://example.com/")!
                )
                let essentials = try Session2ProfileEssentials(profileID: self.personal, essentials: [essential])
                _ = try SessionSnapshot2(windows: [window], spaces: [space], essentials: [essentials])
            }),
            ("window id equals its group id", .invalidSnapshot(.duplicateIdentifier), {
                let groupID = UUID()
                let colliding = Session2Window(id: groupID, frame: nil, space: .named(profileID: self.personal, groupID: groupID))
                _ = try SessionSnapshot2(windows: [colliding], spaces: [], essentials: [])
            }),
            ("group claimed by two profiles", .invalidSnapshot(.duplicateIdentifier), {
                let sharedGroup = UUID()
                let first = Session2Window(id: UUID(), frame: nil, space: .named(profileID: self.personal, groupID: sharedGroup))
                let second = Session2Window(id: UUID(), frame: nil, space: .named(profileID: UUID(), groupID: sharedGroup))
                _ = try SessionSnapshot2(windows: [first, second], spaces: [], essentials: [])
            }),
            ("ftp url", .invalidSnapshot(.invalidURL), {
                _ = try Session2Tab(id: UUID(), url: URL(string: "ftp://example.com/")!)
            }),
            ("userinfo password", .invalidSnapshot(.invalidURL), {
                _ = try Session2Tab(id: UUID(), url: URL(string: "https://user:pass@example.com/")!)
            }),
            ("userinfo user", .invalidSnapshot(.invalidURL), {
                _ = try Session2Tab(id: UUID(), url: URL(string: "https://user@example.com/")!)
            }),
            ("unparseable url from disk", .invalidSnapshot(.invalidURL), {
                let tabID = UUID()
                let json = """
                {"schemaVersion":2,"windows":[],"spaces":[{"space":{"kind":"default","profileID":"\(self.personal.uuidString)"},"tabs":[{"id":"\(tabID.uuidString)","url":"ht tp://bad host"}],"pinnedTabs":[],"selectedTabID":"\(tabID.uuidString)","splits":[]}],"essentials":[]}
                """
                _ = try SessionSnapshot2.decoded(from: Data(json.utf8))
            }),
            ("selected tab missing", .invalidSnapshot(.selectedTabNotInSpace), {
                let present = try self.tab()
                _ = try Session2SpaceState(
                    space: .default(profileID: self.personal),
                    tabs: [present],
                    pinnedTabs: [],
                    selectedTabID: UUID(),
                    splits: []
                )
            }),
            ("split tab missing", .invalidSnapshot(.splitTabNotInSpace), {
                let a = try self.tab()
                let b = try self.tab()
                let split = try Session2Split(id: UUID(), tabIDs: [a.id, UUID()], layout: .grid, fractions: [0.5, 0.5])
                _ = try Session2SpaceState(
                    space: .default(profileID: self.personal),
                    tabs: [a, b],
                    pinnedTabs: [],
                    selectedTabID: a.id,
                    splits: [split]
                )
            }),
            ("split tab in two splits", .invalidSnapshot(.splitTabInMultipleSplits), {
                let a = try self.tab()
                let b = try self.tab()
                let c = try self.tab()
                let first = try Session2Split(id: UUID(), tabIDs: [a.id, b.id], layout: .grid, fractions: [0.5, 0.5])
                let second = try Session2Split(id: UUID(), tabIDs: [b.id, c.id], layout: .stacked, fractions: [0.5, 0.5])
                _ = try Session2SpaceState(
                    space: .default(profileID: self.personal),
                    tabs: [a, b, c],
                    pinnedTabs: [],
                    selectedTabID: a.id,
                    splits: [first, second]
                )
            }),
            ("forty-nine pinned tiles", .invalidSnapshot(.tooManyEssentials), {
                let essentials = try (0..<49).map { index in
                    try Session2Essential(
                        id: UUID(),
                        pinnedURL: URL(string: "https://\(index).example.com/")!,
                        url: URL(string: "https://\(index).example.com/")!
                    )
                }
                _ = try Session2ProfileEssentials(profileID: self.personal, essentials: essentials)
            }),
            ("two windows one space", .invalidSnapshot(.duplicateSpaceWindow), {
                let space = Session2SpaceRef.default(profileID: self.personal)
                _ = try SessionSnapshot2(
                    windows: [
                        Session2Window(id: UUID(), frame: nil, space: space),
                        Session2Window(id: UUID(), frame: nil, space: space),
                    ],
                    spaces: [],
                    essentials: []
                )
            }),
            ("too many windows", .invalidSnapshot(.tooManyWindows), {
                let windows = (0..<SessionSnapshot2.maximumWindowCount + 1).map { _ in
                    Session2Window(id: UUID(), frame: nil, space: .default(profileID: UUID()))
                }
                _ = try SessionSnapshot2(windows: windows, spaces: [], essentials: [])
            }),
            ("too many tabs", .invalidSnapshot(.tooManyTabs), {
                let tabs = try (0..<SessionSnapshot2.maximumTabCount + 1).map { _ in try self.tab() }
                let space = try Session2SpaceState(
                    space: .default(profileID: self.personal),
                    tabs: tabs,
                    pinnedTabs: [],
                    selectedTabID: tabs[0].id,
                    splits: []
                )
                _ = try SessionSnapshot2(windows: [], spaces: [space], essentials: [])
            }),
            ("one split tab", .invalidSnapshot(.invalidSplitTabCount), {
                let a = try self.tab()
                _ = try Session2Split(id: UUID(), tabIDs: [a.id], layout: .grid, fractions: [1.0])
            }),
            ("five split tabs", .invalidSnapshot(.invalidSplitTabCount), {
                let five = try (0..<5).map { _ in try self.tab() }
                _ = try Session2Split(
                    id: UUID(),
                    tabIDs: five.map(\.id),
                    layout: .grid,
                    fractions: [0.2, 0.2, 0.2, 0.2, 0.2]
                )
            }),
            ("fractions sum under one", .invalidSnapshot(.invalidSplitFractions), {
                let a = try self.tab()
                let b = try self.tab()
                _ = try Session2Split(id: UUID(), tabIDs: [a.id, b.id], layout: .grid, fractions: [0.5, 0.4])
            }),
            ("pane under seven percent", .invalidSnapshot(.invalidSplitFractions), {
                let a = try self.tab()
                let b = try self.tab()
                _ = try Session2Split(id: UUID(), tabIDs: [a.id, b.id], layout: .grid, fractions: [0.05, 0.95])
            }),
            ("fraction count mismatch", .invalidSnapshot(.invalidSplitFractions), {
                let a = try self.tab()
                let b = try self.tab()
                _ = try Session2Split(id: UUID(), tabIDs: [a.id, b.id], layout: .grid, fractions: [1.0])
            }),
            ("duplicate space state", .invalidSnapshot(.duplicateSpaceState), {
                let space = try self.spaceState(profileID: self.personal, tabIDs: [UUID()])
                _ = try SessionSnapshot2(windows: [], spaces: [space, space], essentials: [])
            }),
            ("essential from another profile", .invalidSnapshot(.selectedEssentialNotInProfile), {
                let essential = try Session2Essential(
                    id: UUID(),
                    pinnedURL: URL(string: "https://example.com/")!,
                    url: URL(string: "https://example.com/")!
                )
                let essentials = try Session2ProfileEssentials(profileID: UUID(), essentials: [essential])
                let window = Session2Window(
                    id: UUID(),
                    frame: nil,
                    space: .default(profileID: self.personal),
                    selectedEssentialID: essential.id
                )
                _ = try SessionSnapshot2(windows: [window], spaces: [], essentials: [essentials])
            }),
            ("unknown essential id", .invalidSnapshot(.selectedEssentialNotInProfile), {
                let essential = try Session2Essential(
                    id: UUID(),
                    pinnedURL: URL(string: "https://example.com/")!,
                    url: URL(string: "https://example.com/")!
                )
                let essentials = try Session2ProfileEssentials(profileID: UUID(), essentials: [essential])
                let window = Session2Window(
                    id: UUID(),
                    frame: nil,
                    space: .default(profileID: self.personal),
                    selectedEssentialID: UUID()
                )
                _ = try SessionSnapshot2(windows: [window], spaces: [], essentials: [essentials])
            }),
            ("invalid frame", .invalidSnapshot(.invalidFrame), {
                _ = try SessionSnapshot2.decoded(from: self.frameDocument(#"{"x":1,"y":2,"width":0.5,"height":600}"#))
            }),
            ("empty space", .invalidSnapshot(.emptySpace), {
                _ = try Session2SpaceState(
                    space: .default(profileID: self.personal),
                    tabs: [],
                    pinnedTabs: [],
                    selectedTabID: UUID(),
                    splits: []
                )
            }),
        ]
        for (name, expected, body) in rows {
            XCTAssertThrowsError(try body(), name) { error in
                XCTAssertEqual(error as? Session2Error, expected, name)
            }
        }

        let pinID = UUID()
        let windowID = UUID()
        let pinURL = "https://only.example/"
        let omitted = """
        {"schemaVersion":2,"windows":[{"id":"\(windowID.uuidString)","space":{"kind":"default","profileID":"\(personal.uuidString)"}}],"spaces":[{"space":{"kind":"default","profileID":"\(personal.uuidString)"},"tabs":[],"pinnedTabs":[{"id":"\(pinID.uuidString)","pinnedURL":"\(pinURL)"}],"splits":[]}],"essentials":[]}
        """
        let cleared = try SessionSnapshot2.decoded(from: Data(omitted.utf8))
        XCTAssertNil(cleared.spaces.first?.selectedTabID)
        let encoded = try cleared.encodedData()
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("selectedTabID"))
        let roundTrip = try SessionSnapshot2.decoded(from: encoded)
        XCTAssertNil(roundTrip.spaces.first?.selectedTabID)
        XCTAssertEqual(roundTrip.spaces.first?.pinnedTabs.first?.pinnedURL, URL(string: pinURL))

        let storedJSON = """
        {"schemaVersion":2,"windows":[{"id":"\(windowID.uuidString)","space":{"kind":"default","profileID":"\(personal.uuidString)"}}],"spaces":[{"space":{"kind":"default","profileID":"\(personal.uuidString)"},"tabs":[],"pinnedTabs":[{"id":"\(pinID.uuidString)","pinnedURL":"\(pinURL)"}],"selectedTabID":"\(pinID.uuidString)","splits":[]}],"essentials":[]}
        """
        let stored = try SessionSnapshot2.decoded(from: Data(storedJSON.utf8))
        XCTAssertEqual(stored.spaces.first?.selectedTabID, pinID)

        let consistent = UUID()
        let stateWindow = Session2Window(id: UUID(), frame: nil, space: .named(profileID: personal, groupID: consistent))
        let kept = try tab()
        let state = try Session2SpaceState(
            space: .named(profileID: personal, groupID: consistent),
            tabs: [kept],
            pinnedTabs: [],
            selectedTabID: kept.id,
            splits: []
        )
        XCTAssertNoThrow(try SessionSnapshot2(windows: [stateWindow], spaces: [state], essentials: []))
    }

    func testSlashHeavyURLsReencodeWithinTheEncodedLimit() throws {
        // Raw compact JSON, not encoder output. Escaping each "/" as "\/" would push this
        // document over the limit, which the old 10_000-slash encoder fixture could not see.
        let tabID = UUID()
        let slashRun = String(repeating: "/", count: 1_100_000)
        let url = "https://example.com" + slashRun
        let json = #"{"essentials":[],"schemaVersion":2,"spaces":[{"pinnedTabs":[],"selectedTabID":""#
            + tabID.uuidString
            + #"","space":{"kind":"default","profileID":""#
            + personal.uuidString
            + #""},"splits":[],"tabs":[{"id":""#
            + tabID.uuidString
            + #"","url":""#
            + url
            + #""}]}],"windows":[]}"#
        let data = Data(json.utf8)
        XCTAssertLessThan(data.count, SessionSnapshot2.maximumEncodedBytes)
        XCTAssertGreaterThan(data.count, 1_000_000)
        XCTAssertGreaterThanOrEqual(data.filter { $0 == UInt8(ascii: "/") }.count, 1_100_000)
        XCTAssertFalse(data.contains(UInt8(ascii: "\\")))
        XCTAssertFalse(data.contains(UInt8(ascii: " ")))
        XCTAssertFalse(data.contains(UInt8(ascii: "\n")))

        let decoded: SessionSnapshot2
        do {
            decoded = try SessionSnapshot2.decoded(from: data)
        } catch let error as Session2Error {
            XCTAssertEqual(error, .oversize)
            return
        }
        let reencoded = try decoded.encodedData()
        XCTAssertLessThanOrEqual(reencoded.count, SessionSnapshot2.maximumEncodedBytes)
        XCTAssertGreaterThanOrEqual(reencoded.filter { $0 == UInt8(ascii: "/") }.count, 1_100_000)
    }

    private func tab() throws -> Session2Tab {
        try Session2Tab(id: UUID(), url: URL(string: "https://\(UUID().uuidString.lowercased()).example.com/")!)
    }

    private func spaceState(profileID: UUID, tabIDs: [UUID]) throws -> Session2SpaceState {
        let tabs = try tabIDs.map { try Session2Tab(id: $0, url: URL(string: "https://example.com/")!) }
        return try Session2SpaceState(
            space: .default(profileID: profileID),
            tabs: tabs,
            pinnedTabs: [],
            selectedTabID: tabIDs[0],
            splits: []
        )
    }

    private func frameDocument(_ frame: String) -> Data {
        let windowID = UUID()
        return Data("""
        {"schemaVersion":2,"windows":[{"id":"\(windowID.uuidString)","frame":\(frame),"space":{"kind":"default","profileID":"\(personal.uuidString)"}}],"spaces":[],"essentials":[]}
        """.utf8)
    }
}
