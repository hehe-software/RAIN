// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import XCTest
@testable import RainMac

/// The downloads folder is a security-scoped bookmark in the test-host defaults.
final class DownloadFolderTests: XCTestCase {
    func testChosenFolderIsTheDownloadDestinationAndAMissingFolderFallsBack() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-download-folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            TestHostIsolation.defaults.removeObject(forKey: DownloadSettings.folderBookmarkKey)
        }
        let folder = root.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookmark = try XCTUnwrap(DownloadFolder.bookmarkData(for: folder))
        TestHostIsolation.defaults.set(bookmark, forKey: DownloadSettings.folderBookmarkKey)

        let chosen = DownloadFolder.resolve()
        XCTAssertNil(chosen.notice)
        XCTAssertEqual(Self.path(chosen.directory), Self.path(folder))
        chosen.stopAccessing()

        try FileManager.default.removeItem(at: folder)
        let fallback = DownloadFolder.resolve()
        defer { fallback.stopAccessing() }
        XCTAssertEqual(fallback.notice, DownloadFolder.unavailableNotice)
        XCTAssertEqual(Self.path(fallback.directory), Self.path(DownloadFolder.defaultDirectory()))

        let locked = root.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let lockedBookmark = try XCTUnwrap(DownloadFolder.bookmarkData(for: locked))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        TestHostIsolation.defaults.set(lockedBookmark, forKey: DownloadSettings.folderBookmarkKey)
        let refused = DownloadFolder.resolve()
        refused.stopAccessing()
        XCTAssertEqual(refused.notice, DownloadFolder.unavailableNotice)
        XCTAssertEqual(Self.path(refused.directory), Self.path(DownloadFolder.defaultDirectory()))
        guard case .fallback(let prepared) = DownloadFolder.prepareForWriting(locked) else {
            XCTFail("a read-only folder should fall back when it cannot be written")
            return
        }
        XCTAssertEqual(Self.path(prepared), Self.path(DownloadFolder.defaultDirectory()))
    }

    private static func path(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
