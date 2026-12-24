// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

@MainActor
final class Session2PersistenceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("session2-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testSchema1FileLoadsAsSchema2UntilARealSave() async throws {
        let firstTab = UUID()
        let secondTab = UUID()
        let thirdTab = UUID()
        let fourthTab = UUID()
        let firstGroup = UUID()
        let secondGroup = UUID()
        let frame = try SessionWindowFrame(x: 12, y: -40, width: 800, height: 600)
        let firstURL = URL(string: "https://a.example.invalid/one")!
        let thirdURL = URL(string: "https://b.example.invalid/two")!
        let fourthURL = URL(string: "http://c.example.invalid/")!
        let schema1 = try SessionSnapshot(groups: [
            try SessionGroup(
                id: firstGroup,
                frame: frame,
                tabs: [
                    try SessionTab(id: firstTab, url: firstURL),
                    try SessionTab(id: secondTab, url: nil)
                ],
                selectedTabID: secondTab
            ),
            try SessionGroup(
                id: secondGroup,
                tabs: [
                    try SessionTab(id: thirdTab, url: thirdURL),
                    try SessionTab(id: fourthTab, url: fourthURL)
                ],
                selectedTabID: fourthTab
            )
        ])
        let url = root.appendingPathComponent("session.json")
        let original = try schema1.encodedData()
        try original.write(to: url)
        let stamp = try fileStamp(url)

        let store = SessionStoreOf<SessionSnapshot2>(fileURL: url, debounceNanoseconds: 60_000_000_000)
        let loadedValue = try await store.load()
        let loaded = try XCTUnwrap(loadedValue)
        XCTAssertEqual(try fileStamp(url), stamp)
        _ = try await store.load()
        XCTAssertEqual(try fileStamp(url), stamp)

        let personal = Session2SpaceRef.default(profileID: SessionSnapshot2.personalProfileID)
        XCTAssertEqual(loaded.spaces.map(\.space), [personal])
        XCTAssertEqual(loaded.spaces[0].tabs.map(\.id), [firstTab, secondTab, thirdTab, fourthTab])
        XCTAssertEqual(loaded.spaces[0].tabs.map(\.url), [firstURL, nil, thirdURL, fourthURL])
        XCTAssertEqual(loaded.spaces[0].selectedTabID, secondTab)
        XCTAssertTrue(loaded.spaces[0].pinnedTabs.isEmpty)
        XCTAssertTrue(loaded.spaces[0].splits.isEmpty)
        XCTAssertEqual(loaded.windows.map(\.id), [firstGroup])
        XCTAssertEqual(loaded.windows.map(\.frame), [frame])
        XCTAssertEqual(loaded.windows.map(\.space), [personal])
        XCTAssertTrue(loaded.essentials.isEmpty)
        let upgraded = try SessionSnapshot2.upgraded(from: schema1)
        XCTAssertEqual(loaded, upgraded)
        XCTAssertEqual(try SessionSnapshot2.upgraded(from: schema1), upgraded)
        XCTAssertEqual(try SessionSnapshot2.decoded(from: upgraded.encodedData()), upgraded)
        if case .named = loaded.windows[0].space {
            XCTFail("reader must not invent named spaces")
        }
        let emptyUpgrade = try SessionSnapshot2.upgraded(from: SessionSnapshot(groups: []))
        XCTAssertTrue(emptyUpgrade.windows.isEmpty)
        XCTAssertTrue(emptyUpgrade.spaces.isEmpty)
        XCTAssertTrue(emptyUpgrade.essentials.isEmpty)
        XCTAssertEqual(try SessionSnapshot2.decoded(from: emptyUpgrade.encodedData()), emptyUpgrade)

        let editedURL = URL(string: "https://edited.example.invalid/after")!
        var tabs = loaded.spaces[0].tabs
        tabs[2] = try Session2Tab(id: thirdTab, url: editedURL)
        let edited = try SessionSnapshot2(
            windows: loaded.windows,
            spaces: [
                try Session2SpaceState(
                    space: personal,
                    tabs: tabs,
                    pinnedTabs: [],
                    selectedTabID: secondTab,
                    splits: []
                )
            ],
            essentials: []
        )
        try await store.schedule(edited)
        try await store.flush()
        let saved = try Data(contentsOf: url)
        XCTAssertNotEqual(saved, original)
        XCTAssertEqual(try SessionSnapshot2.decoded(from: saved), edited)
        XCTAssertThrowsError(try SessionSnapshot.decoded(from: saved)) { error in
            XCTAssertEqual(error as? SessionStoreError, .unsupportedVersion(2))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".rain-session-") })
    }

    func testSchema2StoreKeepsCorruptAndUnknownFilesByteIdentical() async throws {
        let cases: [(SessionStoreError, Data)] = [
            (.unsupportedVersion(3), try mutateSchema2 { $0["schemaVersion"] = 3 }),
            (.invalidSnapshot2(.duplicateIdentifier), try mutateSchema2 { root in
                var spaces = root["spaces"] as! [[String: Any]]
                var tabs = spaces[0]["tabs"] as! [[String: Any]]
                tabs.append(tabs[0])
                spaces[0]["tabs"] = tabs
                root["spaces"] = spaces
            }),
            (.invalidSnapshot2(.selectedTabNotInSpace), try mutateSchema2 { root in
                var spaces = root["spaces"] as! [[String: Any]]
                spaces[0]["selectedTabID"] = UUID().uuidString
                root["spaces"] = spaces
            }),
            (.invalidSnapshot2(.invalidURL), try mutateSchema2 { root in
                var spaces = root["spaces"] as! [[String: Any]]
                var tabs = spaces[0]["tabs"] as! [[String: Any]]
                tabs[0]["url"] = "notaurl"
                spaces[0]["tabs"] = tabs
                root["spaces"] = spaces
            }),
            (.malformed, try mutateSchema2 { $0["schemaVersion"] = "nope" }),
            (.malformed, try mutateSchema2 { $0["bogus"] = 1 }),
            (.malformed, Data("{".utf8)),
            (.malformed, Data(#"{"essentials":[],"schemaVersion":1,"spaces":[],"windows":[]}"#.utf8)),
            (.invalidSnapshot(.emptyGroup), emptyGroupSchema1()),
            (.invalidSnapshot(.duplicateIdentifier), try mutateSchema1 { root in
                var groups = root["groups"] as! [[String: Any]]
                groups.append(groups[0])
                root["groups"] = groups
            }),
            (.invalidSnapshot(.selectedTabNotInGroup), try mutateSchema1 { root in
                var groups = root["groups"] as! [[String: Any]]
                groups[0]["selectedTabID"] = UUID().uuidString
                root["groups"] = groups
            }),
            (.invalidSnapshot(.invalidURL), try mutateSchema1 { root in
                var groups = root["groups"] as! [[String: Any]]
                var tabs = groups[0]["tabs"] as! [[String: Any]]
                tabs[0]["url"] = "notaurl"
                groups[0]["tabs"] = tabs
                root["groups"] = groups
            }),
            (.malformed, try mutateSchema1 { $0["schemaVersion"] = "nope" }),
        ]
        for (expected, bytes) in cases {
            let url = root.appendingPathComponent("session-\(UUID().uuidString).json")
            try bytes.write(to: url)
            let stamp = try fileStamp(url)
            let store = SessionStoreOf<SessionSnapshot2>(fileURL: url)
            do {
                _ = try await store.load()
                XCTFail("expected \(expected)")
            } catch let error as SessionStoreError {
                XCTAssertEqual(error, expected, "expected \(expected)")
            } catch {
                XCTFail("expected \(expected), got \(error)")
            }
            XCTAssertEqual(try fileStamp(url), stamp)
        }

        let directory = root.appendingPathComponent("session-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let directoryInode = try inode(directory)
        let directoryStore = SessionStoreOf<SessionSnapshot2>(fileURL: directory)
        do {
            _ = try await directoryStore.load()
            XCTFail("expected a directory to fail as a read")
        } catch let error as SessionStoreError {
            guard case .readFailed = error else {
                XCTFail("expected readFailed, got \(error)")
                return
            }
        }
        XCTAssertEqual(try inode(directory), directoryInode)
        let kind = try FileManager.default.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType
        XCTAssertEqual(kind, .typeDirectory)

        // Root ignores mode 000, so that row cannot prove a read failure there.
        guard geteuid() != 0 else { return }
        let unreadable = root.appendingPathComponent("mode-000.json")
        let unreadableBytes = Data("not-a-snapshot".utf8)
        try unreadableBytes.write(to: unreadable)
        let unreadableInode = try inode(unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        let unreadableStore = SessionStoreOf<SessionSnapshot2>(fileURL: unreadable)
        do {
            _ = try await unreadableStore.load()
            XCTFail("expected mode 000 to fail as a read")
        } catch let error as SessionStoreError {
            guard case .readFailed = error else {
                XCTFail("expected readFailed, got \(error)")
                return
            }
        }
        XCTAssertEqual(try inode(unreadable), unreadableInode)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path)
        XCTAssertEqual(try Data(contentsOf: unreadable), unreadableBytes)
        XCTAssertEqual(try inode(unreadable), unreadableInode)
    }

    func testSchema2OversizeBoundaryThroughTheStore() async throws {
        let limit = SessionSnapshot2.maximumEncodedBytes
        let hugeURL = root.appendingPathComponent("huge.json")
        let huge = Data(count: limit + 1)
        try huge.write(to: hugeURL)
        let hugeStamp = try fileStamp(hugeURL)
        let hugeStore = SessionStoreOf<SessionSnapshot2>(fileURL: hugeURL)
        do {
            _ = try await hugeStore.load()
            XCTFail("expected oversize file")
        } catch let error as SessionStoreError {
            XCTAssertEqual(error, .oversize)
        }
        XCTAssertEqual(try fileStamp(hugeURL), hugeStamp)

        let legacyURL = root.appendingPathComponent("legacy-limit.json")
        let legacy = try schema1AtEncodedLimit()
        let legacyBytes = try legacy.encodedData()
        XCTAssertEqual(legacyBytes.count, SessionSnapshot.maximumEncodedBytes)
        try legacyBytes.write(to: legacyURL)
        let legacyStamp = try fileStamp(legacyURL)
        let legacyStore = SessionStoreOf<SessionSnapshot2>(fileURL: legacyURL)
        do {
            _ = try await legacyStore.load()
            XCTFail("expected upgrade over the schema-2 limit")
        } catch let error as SessionStoreError {
            XCTAssertEqual(error, .oversize)
        }
        XCTAssertEqual(try fileStamp(legacyURL), legacyStamp)

        let url = root.appendingPathComponent("exact.json")
        let store = SessionStoreOf<SessionSnapshot2>(fileURL: url, debounceNanoseconds: 60_000_000_000)
        let base = try sessionWithPaddedURL(pathLength: 0).encodedData().count
        let padding = limit - base
        XCTAssertGreaterThan(padding, 0)
        let exact = try sessionWithPaddedURL(pathLength: padding)
        let exactData = try exact.encodedData()
        XCTAssertEqual(exactData.count, limit)
        try await store.schedule(exact)
        try await store.flush()
        let written = try Data(contentsOf: url)
        XCTAssertEqual(written.count, limit)
        let writtenStamp = try fileStamp(url)
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, exact)
        XCTAssertEqual(try fileStamp(url), writtenStamp)

        let over = try sessionWithPaddedURL(pathLength: padding + 1)
        do {
            try await store.schedule(over)
            XCTFail("expected oversize document")
        } catch let error as SessionStoreError {
            XCTAssertEqual(error, .oversize)
        }
        XCTAssertEqual(try fileStamp(url), writtenStamp)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".rain-session-") })
    }

    private func session(host: String) throws -> SessionSnapshot2 {
        let tabID = UUID()
        let space = Session2SpaceRef.default(profileID: SessionSnapshot2.personalProfileID)
        let tab = try Session2Tab(id: tabID, url: URL(string: "https://\(host)/")!)
        let state = try Session2SpaceState(
            space: space,
            tabs: [tab],
            pinnedTabs: [],
            selectedTabID: tabID,
            splits: []
        )
        return try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: space)],
            spaces: [state],
            essentials: []
        )
    }

    private func sessionWithPaddedURL(pathLength: Int) throws -> SessionSnapshot2 {
        let tabID = UUID()
        let url = URL(string: "https://example.com/" + String(repeating: "a", count: pathLength))!
        let tab = try Session2Tab(id: tabID, url: url)
        let space = Session2SpaceRef.default(profileID: SessionSnapshot2.personalProfileID)
        let state = try Session2SpaceState(
            space: space,
            tabs: [tab],
            pinnedTabs: [],
            selectedTabID: tabID,
            splits: []
        )
        return try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: space)],
            spaces: [state],
            essentials: []
        )
    }

    /// A schema-1 document whose canonical encoding sits on the byte limit.
    /// Schema 2 needs more bytes than that, so the upgrade must refuse.
    private func schema1AtEncodedLimit() throws -> SessionSnapshot {
        let tabID = UUID()
        let measured = try SessionGroup(
            id: UUID(),
            tabs: [try SessionTab(id: tabID, url: URL(string: "https://example.com/")!)],
            selectedTabID: tabID
        )
        let base = try SessionSnapshot(groups: [measured]).encodedData().count
        let padding = SessionSnapshot.maximumEncodedBytes - base
        XCTAssertGreaterThan(padding, 0)
        let paddedTabID = UUID()
        let paddedURL = URL(string: "https://example.com/" + String(repeating: "a", count: padding))!
        return try SessionSnapshot(groups: [
            try SessionGroup(
                id: UUID(),
                tabs: [try SessionTab(id: paddedTabID, url: paddedURL)],
                selectedTabID: paddedTabID
            )
        ])
    }

    private func mutateSchema1(_ mutate: (inout [String: Any]) -> Void) throws -> Data {
        let tabID = UUID()
        let encoded = try SessionSnapshot(groups: [
            try SessionGroup(
                id: UUID(),
                tabs: [try SessionTab(id: tabID, url: URL(string: "https://seed.example.invalid/")!)],
                selectedTabID: tabID
            )
        ]).encodedData()
        let object = try JSONSerialization.jsonObject(with: encoded)
        var root = try XCTUnwrap(object as? [String: Any])
        mutate(&root)
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private func mutateSchema2(_ mutate: (inout [String: Any]) -> Void) throws -> Data {
        let encoded = try session(host: "seed.example.invalid").encodedData()
        let object = try JSONSerialization.jsonObject(with: encoded)
        var root = try XCTUnwrap(object as? [String: Any])
        mutate(&root)
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private func emptyGroupSchema1() -> Data {
        let id = UUID().uuidString
        let json = #"{"groups":[{"id":""# + id + #"","selectedTabID":""# + id + #"","tabs":[]}],"schemaVersion":1}"#
        return Data(json.utf8)
    }

    private func inode(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }

    private func fileStamp(_ url: URL) throws -> FileStamp {
        let bytes = try Data(contentsOf: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let inode = try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date).timeIntervalSinceReferenceDate
        return FileStamp(bytes: bytes, inode: inode, modified: modified)
    }
}

private struct FileStamp: Equatable {
    var bytes: Data
    var inode: UInt64
    var modified: TimeInterval
}
