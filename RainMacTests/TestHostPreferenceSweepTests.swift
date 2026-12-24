// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

/// Plist sweep of leaked per-run preference suites (T3.21). Each test seeds its own
/// directory; the sweep under test never sees the container's real Preferences.
final class TestHostPreferenceSweepTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-preference-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
            self.root = nil
        }
        try await super.tearDown()
    }

    /// Files older than two hours whose names are one of the seven per-run suite
    /// patterns are removed (uppercase and lowercase UUIDs alike); fresh files with
    /// eligible names and old files with the user's real names are kept.
    func testOnlyStaleEligibleFilesAreRemoved() async throws {
        let staleEligible = [
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").sidebar.tests.\(UUID().uuidString).plist",
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").spaces.tests.\(UUID().uuidString).plist",
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").testhost.\(UUID().uuidString).plist",
            "rain-reader-settings-\(UUID().uuidString).plist",
            "rain-page-zoom-\(UUID().uuidString).plist",
            "rain-page-zoom-deferred-\(UUID().uuidString).plist",
            "rain.playback.\(UUID().uuidString.lowercased()).plist",
        ]
        let freshEligible = [
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").sidebar.tests.\(UUID().uuidString).plist",
            "rain.playback.\(UUID().uuidString).plist",
        ]
        let protected = [
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").plist",
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").sidebar.plist",
            // A different app's per-run suite is outside this host's sweep namespace.
            "org.example.other-app.sidebar.tests.\(UUID().uuidString).plist",
            "org.example.other-app.spaces.tests.\(UUID().uuidString).plist",
            "org.example.other-app.testhost.\(UUID().uuidString).plist",
            "rain-reader-unused.plist",
            "com.apple.dock.plist",
        ]
        for name in staleEligible { try seed(name, age: 3 * 60 * 60) }
        for name in freshEligible { try seed(name, age: 10 * 60) }
        for name in protected { try seed(name, age: 3 * 60 * 60) }

        let removed = await TestHostPreferenceSweep.sweepStaleFiles(directory: root)

        XCTAssertEqual(Set(removed), Set(staleEligible))
        for name in staleEligible { XCTAssertFalse(exists(name), name) }
        for name in freshEligible + protected { XCTAssertTrue(exists(name), name) }
    }

    /// A suite prefix with a non-UUID tail and a `.backup` suffix are not anchored
    /// matches, and a directory with an eligible name is not a regular file: all
    /// are kept even when old.
    func testNonUUIDNamesBackupsAndDirectoriesAreKept() async throws {
        let kept = [
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").sidebar.tests.not-a-uuid.plist",
            "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").plist.backup",
        ]
        for name in kept { try seed(name, age: 3 * 60 * 60) }
        let directoryName = "rain.playback.\(UUID().uuidString).plist"
        try seed(directoryName, age: 3 * 60 * 60, isDirectory: true)

        let removed = await TestHostPreferenceSweep.sweepStaleFiles(directory: root)

        XCTAssertTrue(removed.isEmpty)
        for name in kept + [directoryName] {
            XCTAssertTrue(exists(name), name)
        }
    }

    /// Every eligible test-folder prefix is removed only when every entry inside is
    /// older than the threshold: a fresh nested file keeps its old folder, the
    /// current run's folders (`keeping`) are kept, and non-UUID folders, a bare
    /// `space-ops-` folder or an eligible regular file is never removed.
    func testStaleTestFoldersAreRemovedAndOthersKept() async throws {
        let old: TimeInterval = 3 * 60 * 60
        let uuid = UUID().uuidString
        let staleRoots = [
            "RainTestFilters-\(uuid)",
            "RainTestHost-\(uuid)",
            "rain-playlist-rules-\(uuid)",
            "app-session-\(uuid)",
            "rain-shields-popover-\(uuid)",
            "rain-shields-\(uuid)",
            "rain-runtime-\(uuid)",
            "space-ops-deleting-\(uuid)",
        ]
        let freshNestedRoot = "RainTestFilters-\(UUID().uuidString)"
        let keptRoots = [
            "RainTestHost-\(UUID().uuidString)",
            "app-session-\(UUID().uuidString)",
        ]
        let invalidRoot = "rain-shields-not-a-uuid"
        let unnamedSpaceOpsRoot = "space-ops-\(UUID().uuidString)"
        let staleFile = "RainTestHost-\(UUID().uuidString)"

        var items: [SeededItem] = []
        for name in staleRoots {
            items.append(.init(path: name, age: old, isDirectory: true))
            items.append(.init(path: "\(name)/nested.txt", age: old))
        }
        items.append(.init(path: freshNestedRoot, age: old, isDirectory: true))
        items.append(.init(path: "\(freshNestedRoot)/nested.txt", age: 10 * 60))
        for name in keptRoots {
            items.append(.init(path: name, age: old, isDirectory: true))
            items.append(.init(path: "\(name)/nested.txt", age: old))
        }
        items.append(.init(path: invalidRoot, age: old, isDirectory: true))
        items.append(.init(path: unnamedSpaceOpsRoot, age: old, isDirectory: true))
        items.append(.init(path: staleFile, age: old))
        try seed(items)

        let removed = await TestHostPreferenceSweep.sweepStaleTestFolders(
            directory: root,
            keeping: Set(keptRoots.map { root.appendingPathComponent($0, isDirectory: true) })
        )

        XCTAssertEqual(Set(removed), Set(staleRoots))
        XCTAssertEqual(removed.count, staleRoots.count)
        for name in staleRoots { XCTAssertFalse(exists(name), name) }
        for name in [freshNestedRoot, invalidRoot, unnamedSpaceOpsRoot, staleFile] + keptRoots {
            XCTAssertTrue(exists(name), name)
        }
        XCTAssertTrue(exists("\(freshNestedRoot)/nested.txt"))
    }

    private struct SeededItem {
        let path: String
        let age: TimeInterval
        var isDirectory = false
    }

    /// Creates every seeded item, then backdates each one. Mtimes are set after all
    /// creation so writing a nested file cannot leave its parent looking fresh.
    private func seed(_ items: [SeededItem]) throws {
        for item in items {
            let url = root.appendingPathComponent(item.path, isDirectory: item.isDirectory)
            if item.isDirectory {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data("seed".utf8).write(to: url)
            }
        }
        for item in items {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-item.age)],
                ofItemAtPath: root.appendingPathComponent(item.path).path
            )
        }
    }

    private func seed(_ name: String, age: TimeInterval, isDirectory: Bool = false) throws {
        let url = root.appendingPathComponent(name, isDirectory: isDirectory)
        if isDirectory {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        } else {
            try Data("seed".utf8).write(to: url)
        }
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-age)],
            ofItemAtPath: url.path
        )
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)
    }
}
