// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import XCTest

/// `mac-tab-overview` with the system's own mouse events: a press that moves less than 4 pt
/// opens its tab; a card dragged onto another's left or right half opens the two side by side
/// with the dragged tab active on that side; a card held at the grid's bottom edge scrolls it,
/// and a drop where it can't go changes nothing; a split's card refuses a drop; the card's menu
/// opens it beside the current tab. The fixture (`RAIN_OVERVIEW_FIXTURE_URL`, a loopback base
/// address serving `card1.html` … `card12.html`, titled "Card 1" … "Card 12") is served from a
/// shell: the runner is sandboxed. Screenshots show only Rain's window.
///
/// The run needs the owner at the Mac (Automation Mode asks for a password each time), so it
/// can't be repeated at will. Every step therefore logs a `[diag]` line (time, Rain's state, the
/// frontmost app), and the first wait that fails records what the window, the address field and
/// any dialog showed, then stops the run (first run, 2026-11-26: Rain lost the foreground at the
/// sixth tab and tabs 6 to 8 never loaded).
final class OverviewSplitUITests: XCTestCase {
    private var app: XCUIApplication!
    private var window: XCUIElement!
    private var timeline: [String] = []
    private let started = Date()

    func testDragCardsOntoCardsToSplit() throws {
        guard let base = ProcessInfo.processInfo.environment["RAIN_OVERVIEW_FIXTURE_URL"] else {
            throw XCTSkip("RAIN_OVERVIEW_FIXTURE_URL is not set; a skip is not a pass")
        }
        // The first failure stops the run, so its diagnostics describe the state it failed in.
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--rain-test-muted", "-RainUITesting", "YES"]
        let isolationToken = UUID().uuidString
        app.launchEnvironment["RAIN_UI_TEST_ISOLATION"] = isolationToken
        app.launch()
        defer { app.terminate() }
        addTeardownBlock { [weak self] in self?.keepTimeline() }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        window = app.windows["rain.ui-test.isolated.\(isolationToken)"]
        guard window.waitForExistence(timeout: 15) else {
            XCTFail("App did not prove this run's Debug isolation; refusing pointer input")
            return
        }
        note("launched")
        let field = app.textFields["addressField"]
        for number in 1...12 {
            note("tab \(number): ⌘T")
            app.typeKey("t", modifierFlags: .command)
            app.typeText(base + "card\(number).html")
            note("tab \(number): typed; the address field \(describe(field))")
            app.typeKey(.return, modifierFlags: [])
            waitForTitle("Card \(number)")
            note("tab \(number): loaded")
        }

        // 1. A press that moves 2 pt is a click: it opens its tab and closes the overview.
        showOverview()
        let first = card("Card 1")
        let grab = first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        grab.click(forDuration: 0.15, thenDragTo: grab.withOffset(CGVector(dx: 2, dy: 1)))
        waitForOverview(shown: false)
        waitForTitle("Card 1")

        // 2. Card 2 held at the grid's bottom edge scrolls the grid down to its end; let go in the
        //    empty space under the last row, it goes back and nothing changes.
        showOverview()
        let last = card("Card 12")
        let lastBefore = last.frame
        let grid = app.scrollViews["tabOverview.grid"]
        let bottom = grid.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1))
            .withOffset(CGVector(dx: card("Card 2").frame.midX - grid.frame.minX, dy: -20))
        card("Card 2").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .click(forDuration: 0.3, thenDragTo: bottom, withVelocity: .default, thenHoldForDuration: 3)
        XCTAssertLessThan(last.frame.minY, lastBefore.minY - 40, "holding at the bottom edge scrolls the grid")
        XCTAssertTrue(overview.exists, "a drop where it can't go leaves the overview open")
        XCTAssertTrue(window.title.contains("Card 1"), "and changes no tab")
        keepScreenshot("1-after-refused-drop")
        // Reopened, the overview shows the current tab's row again.
        app.typeKey(.escape, modifierFlags: [])
        waitForOverview(shown: false)
        showOverview()

        // 3. Card 3 onto Card 4's right half: Card 4 left, Card 3 right and active.
        drag("Card 3", onto: "Card 4", leading: false)
        keepScreenshot("2-zooming-into-the-split")
        waitForOverview(shown: false)
        waitForTitle("Card 3")
        showOverview()
        XCTAssertTrue(splitCard("Card 4 & Card 3").waitForExistence(timeout: 5), "B left, A right")

        // 4. Card 5 onto Card 6's left half: Card 5 left and active, Card 6 right.
        drag("Card 5", onto: "Card 6", leading: true)
        waitForOverview(shown: false)
        waitForTitle("Card 5")
        showOverview()
        XCTAssertTrue(splitCard("Card 5 & Card 6").waitForExistence(timeout: 5), "A left, B right")

        // 5. A split's card takes no drop: the overview stays and nothing changes.
        let target = splitCard("Card 4 & Card 3")
        card("Card 7").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .click(forDuration: 0.3, thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.4)))
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(overview.exists, "a refused drop leaves the overview open")
        XCTAssertTrue(window.title.contains("Card 5"))
        XCTAssertTrue(card("Card 7").exists, "Card 7 is still on its own")

        // 6. The card's menu: Card 9 opens right of the current tab (Card 8), and is active.
        card("Card 8").click()
        waitForOverview(shown: false)
        waitForTitle("Card 8")
        showOverview()
        card("Card 9").rightClick()
        let openRight = app.menuItems["Open Right of Current Tab"]
        XCTAssertTrue(openRight.waitForExistence(timeout: 5))
        XCTAssertTrue(app.menuItems["Open Left of Current Tab"].exists)
        openRight.click()
        waitForOverview(shown: false)
        waitForTitle("Card 9")
        showOverview()
        XCTAssertTrue(splitCard("Card 8 & Card 9").waitForExistence(timeout: 5))
        keepScreenshot("3-overview-with-three-splits")
    }

    /// The overview is open while its search field is.
    private var overview: XCUIElement { app.searchFields["tabOverview.search"] }

    private func showOverview() {
        app.typeKey("\\", modifierFlags: [.command, .shift])
        waitForOverview(shown: true)
        // Let the entrance settle, so a card is where its frame says.
        Thread.sleep(forTimeInterval: 0.6)
    }

    private func waitForOverview(shown: Bool) {
        let what = shown ? "the overview opens" : "the overview closes"
        let met = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == %@", NSNumber(value: shown)), object: overview)
        guard XCTWaiter().wait(for: [met], timeout: 10) == .completed else {
            diagnose("waiting until \(what)")
            XCTFail("\(what): not within 10 s (diagnostics attached)")
            return
        }
        note(what)
    }

    /// A tab's card, by its title (its accessibility label is "Title, host").
    private func card(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabOverview.card.' AND label BEGINSWITH %@",
                                         title + ",")).firstMatch
    }

    private func splitCard(_ titles: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabOverview.card.' AND label == %@",
                                         "Split View, " + titles)).firstMatch
    }

    private func drag(_ title: String, onto target: String, leading: Bool) {
        let source = card(title)
        let destination = card(target)
        XCTAssertTrue(source.waitForExistence(timeout: 5) && destination.exists, "\(title) and \(target) are shown")
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .click(forDuration: 0.3, thenDragTo: destination.coordinate(withNormalizedOffset: CGVector(dx: leading ? 0.2 : 0.8, dy: 0.4)),
                   withVelocity: .default, thenHoldForDuration: 0.4)
    }

    private func waitForTitle(_ title: String) {
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { [window] _, _ in window?.title.contains(title) == true },
                                            object: nil)
        guard XCTWaiter().wait(for: [met], timeout: 20) == .completed else {
            diagnose("waiting for the window to show \(title)")
            XCTFail("the window doesn't show \(title) after 20 s (diagnostics attached)")
            return
        }
    }

    // MARK: Diagnostics

    /// One `[diag]` line: seconds since launch, Rain's state and the frontmost app. Cheap: no
    /// accessibility query, so it doesn't slow the step it describes.
    private func note(_ step: String) {
        let line = String(format: "+%.1fs ", Date().timeIntervalSince(started)) + step
            + " | Rain \(Self.name(of: app.state)) | frontmost \(Self.frontmost)"
        timeline.append(line)
        print("[diag] " + line)
    }

    /// What a failed wait found: who has the foreground, Rain's windows and dialogs, the address
    /// field, the system's prompt hosts, a picture of Rain's window and the whole accessibility
    /// tree. Printed with `[diag]` and attached to the result.
    private func diagnose(_ what: String) {
        note("FAILED: " + what)
        var lines = ["\(what): failed", "Rain \(Self.name(of: app.state)); frontmost \(Self.frontmost)"]
        for (index, shown) in app.windows.allElementsBoundByIndex.enumerated() {
            lines.append("window \(index): \"\(shown.title)\" id \(shown.identifier) frame \(shown.frame)")
        }
        lines.append("sheets \(app.sheets.count), dialogs \(app.dialogs.count), menus \(app.menus.count)")
        for dialog in app.dialogs.allElementsBoundByIndex + app.sheets.allElementsBoundByIndex {
            lines.append("  \"\(dialog.title)\": " + dialog.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " / "))
        }
        lines.append("address field: " + describe(app.textFields["addressField"]))
        lines.append("overview open: \(overview.exists)")
        // Apps that show prompts which take the foreground (keychain, privacy, legacy alerts).
        for id in ["com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent",
                   "com.apple.accessibility.universalAccessAuthWarn"] {
            let other = XCUIApplication(bundleIdentifier: id)
            guard other.state != .notRunning, other.state != .unknown else { continue }
            let titles = other.windows.allElementsBoundByIndex.map { "\"\($0.title)\"" }.joined(separator: ", ")
            lines.append("\(id): \(Self.name(of: other.state)), windows: \(titles.isEmpty ? "none" : titles)")
        }
        lines.forEach { print("[diag] " + $0) }
        let report = XCTAttachment(string: (lines + ["", "Timeline:"] + timeline).joined(separator: "\n"))
        report.name = "diagnostics"
        report.lifetime = .keepAlways
        add(report)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "diagnostics-accessibility-tree"
        tree.lifetime = .keepAlways
        add(tree)
        keepScreenshot("diagnostics-window")
    }

    private func keepTimeline() {
        let attachment = XCTAttachment(string: timeline.joined(separator: "\n"))
        attachment.name = "timeline"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func describe(_ field: XCUIElement) -> String {
        guard field.exists else { return "isn't shown" }
        return "holds \"\(field.value as? String ?? "")\""
    }

    private static var frontmost: String {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
    }

    private static func name(of state: XCUIApplication.State) -> String {
        switch state {
        case .runningForeground: "foreground"
        case .runningBackground: "background"
        case .notRunning: "not running"
        default: "unknown"
        }
    }

    /// Screenshots need Screen Recording for the test runner; without it set
    /// `RAIN_UI_SCREENSHOTS=0` and the event checks still run.
    private func keepScreenshot(_ name: String) {
        guard ProcessInfo.processInfo.environment["RAIN_UI_SCREENSHOTS"] != "0" else { return }
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
