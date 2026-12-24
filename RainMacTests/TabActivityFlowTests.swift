// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import XCTest
@testable import RainMac

/// mac-tab-activity: the screen lists every tab with why it is awake and when it will sleep,
/// sleeps the chosen ones (keeping typed text and agents awake in a bulk sleep), follows the
/// sleeper while open, goes to a tab in another session, and lets go of everything on close.
@MainActor
final class TabActivityFlowTests: XCTestCase {
    private var seed: UIReviewSnapshots.Seed?
    private var suite = ""
    private var library: BrowserLibraryController?
    private var directory: URL?

    override func tearDown() async throws {
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        library = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        if !suite.isEmpty { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try await super.tearDown()
    }

    /// Waits for the screen's coalesced rebuild to show `condition`.
    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(condition(), what)
    }

    private func optionKey(_ letter: String, code: UInt16, in window: NSWindow) throws {
        if !window.isKeyWindow { window.makeKey() }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
        window.sendEvent(event)
    }

    func testActivityShowsWhyTabsAreAwakeAndSleepsTheChosenOnes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rain-activity-\(UUID())")
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = BrowserLibraryController(fileURL: directory.appendingPathComponent("library.sqlite"))
        library = store
        await store.start()
        let seeded = try UIReviewSnapshots.makeSeededBrowser(libraryController: store)
        seed = seeded
        await UIReviewSnapshots.pump(4)
        let workspace = seeded.workspace
        let controller = seeded.controller
        let window = try XCTUnwrap(controller.window)
        let ids = seeded.normalIDs
        func session(_ id: UUID) throws -> BrowserSession { try XCTUnwrap(workspace.sessionForTabID(id)) }
        func awake(_ id: UUID) -> Bool { workspace.sessionForTabID(id)?.runtime != nil }

        // The workspace's sleeper with an injected clock and a 30-minute timing.
        suite = "rain.tabactivity.tests.\(UUID().uuidString)"
        let settings = TabSleepSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.timing = .thirtyMinutes
        var clock = Date(timeIntervalSinceReferenceDate: 0)
        let sleeper = TabSleeper(workspace: workspace, settings: settings, now: { clock })
        workspace.tabSleeper = sleeper

        // A tab in another session, then the four others woken and the first in front.
        let personal = SpaceKey.persisted(.default(profileID: BrowserProfile.personalID))
        try workspace.show(space: personal, in: controller)
        _ = try workspace.newTab(from: controller)
        let elsewhere = try XCTUnwrap(controller.session.id as UUID?)
        try workspace.show(space: seeded.reading, in: controller)
        for id in [ids[1], ids[2], ids[3], ids[4], ids[0]] {
            try workspace.selectTab(id)
            await UIReviewSnapshots.pump(2)
        }
        for _ in 0..<100 where ids.contains(where: { workspace.sessionForTabID($0)?.isPageLoading == true }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(ids.allSatisfy(awake))
        XCTAssertEqual(sleeper.check(), [], "the clock starts")
        try session(ids[2]).noteTypedText(key: "field", typed: true)
        let agentTab = try session(ids[4])
        agentTab.agentHeld = true
        defer { agentTab.agentHeld = false }
        try session(ids[3]).noteTerminated()

        // Tab Activity opens on the Awake filter, with the keyboard in its list.
        // The hosted table asked the window for its ideal height. A short window keeps its frame.
        var short = window.frame
        short.size = NSSize(width: 900, height: 420)
        window.setFrame(short, display: true)
        let frameBefore = window.frame
        controller.showLibrary(.activity)
        let library = try XCTUnwrap(controller.libraryController)
        XCTAssertEqual(library.state.section, .activity)
        let model = try XCTUnwrap(library.activity?.model)
        try await eventually("arrows and Return work in the list at once") { window.firstResponder is NSTableView }
        func row(_ id: UUID) -> TabActivityRow? { model.rows.first { $0.id == id } }
        try await eventually("rows for every tab") { ids.allSatisfy { row($0) != nil } && row(elsewhere) != nil }
        XCTAssertEqual(model.filter, .awake)
        model.filter = .all
        await UIReviewSnapshots.pump(4)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.frame, frameBefore, "opening Tab Activity resized the window")
        model.filter = .awake
        await UIReviewSnapshots.pump(2)
        XCTAssertEqual(row(seeded.essentialIDs[0])?.kind, .tile)
        XCTAssertEqual(row(seeded.essentialIDs[0])?.state, .asleep, "a tile never shown hasn't woken")

        // Why each tab is awake, from the sleeper's own rules, and when the others sleep.
        let now = clock
        XCTAssertEqual(row(ids[0])?.state, .showing)
        XCTAssertEqual(row(ids[0])?.canSleep, false, "the tab in front can't sleep, even covered by the Library")
        XCTAssertEqual(row(ids[2])?.reasons, [.typedText])
        XCTAssertEqual(row(ids[2])?.autoSleepText(now: now, timing: .thirtyMinutes), "Kept awake: Typed text")
        XCTAssertEqual(row(ids[4])?.reasons, [.agent])
        XCTAssertEqual(row(ids[1])?.autoSleepText(now: now, timing: .thirtyMinutes), "In about 30 min")
        XCTAssertEqual(row(ids[3])?.state, .stopped)
        XCTAssertEqual(row(ids[3])?.stops, 1, "a stopped page is counted")
        XCTAssertEqual(row(ids[1])?.lastViewed, Date(timeIntervalSinceReferenceDate: 0), "stamped when it left the screen")
        XCTAssertFalse(sleeper.mayAutomaticallySleep(try session(ids[2])), "the screen and the sleeper agree")
        XCTAssertTrue(model.shown.firstIndex { $0.id == ids[1] }! < model.shown.firstIndex { $0.id == ids[0] }!,
                      "awake tabs off screen come before the one showing")

        // A bulk sleep with ⌥S keeps the tab holding typed text awake, and says so first.
        model.selection = [ids[1], ids[2], ids[3]]
        XCTAssertEqual(Set(model.sleepPlan.sleep), [ids[1], ids[3]])
        XCTAssertEqual(model.keptSummary, "1 kept (typed text)")
        library.activity?.updateBar()
        try optionKey("s", code: 1, in: window)
        XCTAssertFalse(awake(ids[1]) || awake(ids[3]))
        XCTAssertTrue(awake(ids[2]))
        try await eventually("slept rows say who put them to sleep") {
            row(ids[1])?.slept?.cause == .byHand && row(ids[1])?.state == .asleep
        }
        XCTAssertTrue(row(ids[1])?.autoSleepText(now: now, timing: .thirtyMinutes).hasSuffix("by you") == true)
        XCTAssertTrue(model.shown.contains { $0.id == ids[1] }, "slept from here, it stays listed under Awake")

        // ⌥A selects every shown row: the typed-text and agent tabs are kept.
        try optionKey("a", code: 0, in: window)
        XCTAssertEqual(model.selection, Set(model.shown.map(\.id)))
        XCTAssertTrue(model.sleepPlan.sleep.isEmpty)
        XCTAssertEqual(model.keptSummary, "2 kept (typed text, agent)")
        // Several rows selected but only the typed-text tab able to sleep: it is still kept
        // awake, as several were selected (a second bulk sleep lost the text).
        model.selection = [ids[0], ids[1], ids[2]]
        XCTAssertTrue(model.sleepPlan.sleep.isEmpty)
        XCTAssertEqual(model.keptSummary, "1 kept (typed text)")
        model.sleepSelected()
        XCTAssertTrue(awake(ids[2]) && awake(ids[4]))
        library.escape()
        XCTAssertTrue(model.selection.isEmpty, "esc clears the selection first")
        XCTAssertTrue(library.state.isOpen)

        // One tab on its own sleeps under the manual rules alone, typed text or not.
        model.selection = [ids[2]]
        XCTAssertEqual(model.sleepPlan.sleep, [ids[2]])
        model.sleepSelected()
        XCTAssertFalse(awake(ids[2]))

        // While the screen is open, the sleeper's own work shows up: the agent lets go, the
        // idle time passes, and its row says it slept because it was idle.
        agentTab.agentHeld = false
        clock += 31 * 60
        XCTAssertTrue(sleeper.check().contains(ids[4]))
        try await eventually("the idle sleep shows while open") { row(ids[4])?.slept?.cause == .idle }

        // The Asleep filter and the search.
        library.strip.onActivityFilter(.asleep)
        XCTAssertEqual(model.filter, .asleep, "the header's control filters the table")
        XCTAssertTrue(model.shown.allSatisfy { $0.state == .asleep })
        model.filter = .all
        library.setQuery("four")
        XCTAssertEqual(model.shown.map(\.id), [ids[3]])
        library.setQuery("")

        // Go to Tab on the other session's tab: the Library closes, its screen is let go, and
        // that session shows the tab.
        model.goTo(elsewhere)
        await UIReviewSnapshots.pump(4)
        XCTAssertNil(controller.libraryController)
        XCTAssertNil(library.activity, "closing the screen stops its watching and lets its view go")
        XCTAssertEqual(controller.spaceKey, personal)
        XCTAssertEqual(controller.session.id, elsewhere)
    }
}
