// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import XCTest
@testable import RainMac

/// Offscreen command bar renders for UI review.
@MainActor
final class CommandBarSnapshotTests: XCTestCase {
    func testCommandBarSnapshots() throws {
        let rows = CommandBarModel.rank(sampleInput())
        XCTAssertEqual(rows.first?.id, "commandBar.address")
        XCTAssertGreaterThan(rows.count, 3)
        XCTAssertEqual(rows.compactMap { row -> String? in
            let hint = row.kindHint
            return hint.isEmpty ? nil : hint
        }.sorted(), ["Command", "Favorite", "History", "Session", "Switch to Tab"])
        XCTAssertTrue(rows.contains { $0.id == "commandBar.command.shields" && !$0.isEnabled })
        XCTAssertFalse(rows.contains { $0.id == "commandBar.command.split" })
        XCTAssertFalse(rows.contains { $0.id == "commandBar.command.compact" })
        XCTAssertFalse(rows.contains { $0.id == "commandBar.command.unsplit" })

        let parent = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 1100, height: 720),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        let bar = CommandBarPanelController()
        defer {
            bar.closeBar()
            parent.close()
        }
        bar.testingDisplay(in: parent, text: "sh", rows: rows)
        XCTAssertEqual(bar.query, "sh")
        let panel = try XCTUnwrap(bar.window)
        panel.layoutIfNeeded()
        panel.contentView?.layoutSubtreeIfNeeded()

        let lightBar = try UIReviewSnapshots.render(window: panel, name: "command-bar-light", appearance: .aqua)
        UIReviewSnapshots.assertWritten(lightBar)
        let darkBar = try UIReviewSnapshots.render(window: panel, name: "command-bar-dark", appearance: .darkAqua)
        UIReviewSnapshots.assertWritten(darkBar)

    }

    private func sampleInput() -> CommandBarInput {
        let profileID = BrowserProfile.personalID
        let tab = CommandBarTab(
            id: UUID(),
            windowID: UUID(),
            title: "Shell notes",
            host: "shell.example",
            url: URL(string: "https://shell.example/")!
        )
        let space = CommandBarSpace(
            key: .persisted(.named(profileID: profileID, groupID: UUID())),
            name: "Shell",
            profileID: profileID,
            profileName: "Personal",
            symbol: "book.closed"
        )
        let favorite = CommandBarLocation(
            id: UUID(),
            url: URL(string: "https://shore.example/")!,
            title: "Shore",
            visitCount: 0,
            recency: Date(timeIntervalSince1970: 2_000)
        )
        let history = CommandBarLocation(
            id: UUID(),
            url: URL(string: "https://other.example/shared")!,
            title: "Shared notes",
            visitCount: 3,
            recency: Date(timeIntervalSince1970: 1_000)
        )
        return CommandBarInput(
            query: "sh",
            engine: .duckDuckGo,
            isPrivate: false,
            windowID: tab.windowID,
            tabs: [tab],
            spaces: [space],
            favorites: [favorite],
            history: [history],
            commands: [
                CommandBarCommandOffer(kind: .newSpace, title: "New Session", enabled: true, tabID: nil),
                CommandBarCommandOffer(kind: .shields, title: "Shields", enabled: false, tabID: nil),
                CommandBarCommandOffer(kind: .split, title: "Split", enabled: false, tabID: nil),
                CommandBarCommandOffer(kind: .unsplit, title: "Unsplit", enabled: false, tabID: nil),
                CommandBarCommandOffer(kind: .compact, title: "Compact Mode", enabled: false, tabID: nil),
            ]
        )
    }

}
