// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import XCTest
@testable import RaindropImport

/// The boundary around another browser's folder: links, a linked folder, climbing out and
/// size caps are all refused, and a copy lands only in the scratch folder.
final class ImportFolderTests: XCTestCase {
    func testRefusesLinksClimbingOutAndOversizeFiles() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("import-folder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Browser")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Profile"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try Data("kept".utf8).write(to: root.appendingPathComponent("Profile/ok.txt"))
        try Data(repeating: 7, count: 2_048).write(to: root.appendingPathComponent("big.bin"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Linked"), withDestinationURL: outside)

        let folder = try ImportFolder(root: root, scratch: base.appendingPathComponent("scratch"))

        XCTAssertEqual(try folder.read("Profile/ok.txt", maxBytes: 64), Data("kept".utf8))
        XCTAssertFalse(folder.contains("link.txt"), "a linked file isn't a file of the folder")
        XCTAssertThrowsError(try folder.read("link.txt", maxBytes: 64))
        XCTAssertThrowsError(try folder.read("Linked/secret.txt", maxBytes: 64), "a linked folder leads outside")
        XCTAssertThrowsError(try folder.read("../outside/secret.txt", maxBytes: 64))
        XCTAssertThrowsError(try folder.read("/etc/hosts", maxBytes: 64))
        XCTAssertThrowsError(try folder.read("big.bin", maxBytes: 1_024)) {
            XCTAssertEqual($0 as? BrowserFolderError, .fileTooLarge(name: "big.bin", limit: 1_024))
        }
        let copy = try folder.copy("Profile/ok.txt", maxBytes: 64, as: "copy")
        XCTAssertEqual(copy.deletingLastPathComponent().lastPathComponent, "scratch")
        XCTAssertEqual(try Data(contentsOf: copy), Data("kept".utf8))
        XCTAssertThrowsError(try folder.copy("big.bin", maxBytes: 1_024, as: "big"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["Linked", "Profile", "big.bin", "link.txt"], "nothing written into the folder")
    }
}
