// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest

/// `mac-card-chrome` D4 on screen, with the system's own key events: the field rests on a
/// New Tab, ⌘T then typing at once loses nothing, ⌘L raises the field over a page and ⌘L
/// again puts it away, Escape closes the suggestions before the field. Screenshots are kept
/// in the result bundle for review; they show only a loopback fixture.
final class AddressFieldUITests: XCTestCase {
    func testAddressFieldWithRealKeys() throws {
        // The UI-test runner is sandboxed and can't bind a socket: the caller serves a loopback
        // fixture (any page titled "Page A") and passes its address in the environment.
        guard let fixture = ProcessInfo.processInfo.environment["RAIN_ADDRESS_FIXTURE_URL"] else {
            throw XCTSkip("RAIN_ADDRESS_FIXTURE_URL is not set; a skip is not a pass")
        }
        let app = XCUIApplication()
        app.launchArguments = ["--rain-test-muted", "-RainUITesting", "YES"]
        let isolationToken = UUID().uuidString
        app.launchEnvironment["RAIN_UI_TEST_ISOLATION"] = isolationToken
        app.launch()
        defer { app.terminate() }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        guard app.windows["rain.ui-test.isolated.\(isolationToken)"].waitForExistence(timeout: 15) else {
            XCTFail("App did not prove this run's Debug isolation; refusing keyboard input")
            return
        }
        let field = app.textFields["addressField"]

        // 1. A New Tab: the field rests on it with the keyboard.
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        keepScreenshot("1-new-tab-resting", app)

        // 2. ⌘T and typing straight away: every key lands in the field.
        let address = fixture + "?typed-right-after-command-t"
        app.typeKey("t", modifierFlags: .command)
        app.typeText(address)
        XCTAssertEqual(field.value as? String, address, "no keystroke lost after ⌘T")
        app.typeKey(.return, modifierFlags: [])
        let loaded = expectation(for: NSPredicate { _, _ in
            app.windows.firstMatch.title.contains("Page A")
        }, evaluatedWith: nil)
        wait(for: [loaded], timeout: 30)
        let away = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: field)
        wait(for: [away], timeout: 5)
        keepScreenshot("2-page-field-away", app)

        // 3. ⌘L raises the field over the page with the address selected; ⌘L again puts it away.
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue((field.value as? String)?.contains("typed-right-after-command-t") == true)
        keepScreenshot("3-raised-over-page", app)
        app.typeKey("l", modifierFlags: .command)
        let toggled = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: field)
        wait(for: [toggled], timeout: 5)

        // 4. Escape closes the suggestions first, then the field.
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.typeText("127.0.0.1")
        XCTAssertEqual(field.value as? String, "127.0.0.1", "the address was selected, so typing replaced it")
        // The panel's rows carry `commandBar.<kind>` identifiers; its backdrop isn't exposed.
        let suggestions = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'commandBar.'")).firstMatch
        XCTAssertTrue(suggestions.waitForExistence(timeout: 5), "suggestions open under the field")
        keepScreenshot("4-suggestions", app)
        app.typeKey(.escape, modifierFlags: [])
        let suggestionsGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: suggestions)
        wait(for: [suggestionsGone], timeout: 5)
        XCTAssertTrue(field.exists, "the first Escape only closes the suggestions")
        XCTAssertEqual(field.value as? String, "127.0.0.1")
        app.typeKey(.escape, modifierFlags: [])
        let closed = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: field)
        wait(for: [closed], timeout: 5)
        XCTAssertTrue(app.windows.firstMatch.title.contains("Page A"), "Escape never navigates")
    }

    /// `mac-card-chrome` D1/D2 on screen, with the system's own pointer events: hover, a click
    /// and a scroll just under the window's top edge reach the page, with the sidebar shown
    /// and hidden (the hosted flow test can't send a real first click into its window). The
    /// fixture page (`RAIN_CARD_FIXTURE_URL`, a loopback page titled "Top idle") writes what
    /// its top band received into its title, which the window shows.
    func testPageTopTakesHoverClickAndScroll() throws {
        guard let fixture = ProcessInfo.processInfo.environment["RAIN_CARD_FIXTURE_URL"] else {
            throw XCTSkip("RAIN_CARD_FIXTURE_URL is not set; a skip is not a pass")
        }
        let app = XCUIApplication()
        app.launchArguments = ["--rain-test-muted", "-RainUITesting", "YES"]
        let isolationToken = UUID().uuidString
        app.launchEnvironment["RAIN_UI_TEST_ISOLATION"] = isolationToken
        app.launch()
        defer { app.terminate() }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let window = app.windows["rain.ui-test.isolated.\(isolationToken)"]
        guard window.waitForExistence(timeout: 15) else {
            XCTFail("App did not prove this run's Debug isolation; refusing pointer input")
            return
        }
        app.typeKey("t", modifierFlags: .command)
        app.typeText(fixture + "\n")
        func waitForTitle(_ predicate: @escaping (String) -> Bool, _ what: String) {
            let met = expectation(for: NSPredicate { _, _ in predicate(window.title) }, evaluatedWith: nil)
            met.expectationDescription = what
            wait(for: [met], timeout: 15)
        }
        waitForTitle({ $0.contains("Top idle") }, "the fixture loads")
        keepScreenshot("5-card-docked", app)
        for layout in ["shown", "hidden"] {
            if layout == "hidden" {
                app.typeKey("s", modifierFlags: .command)
                app.typeKey("r", modifierFlags: .command)
                waitForTitle({ $0.contains("Top idle") }, "the page reloads")
            }
            let before = window.frame
            // 20 pt under the window's top, in the card's right half (clear of a peek).
            let point = window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0))
                .withOffset(CGVector(dx: 0, dy: 20))
            point.hover()
            waitForTitle({ $0.contains("hover") }, "\(layout): hover reaches the page top")
            point.scroll(byDeltaX: 0, deltaY: -3)
            waitForTitle({ $0.contains("wheel") }, "\(layout): a scroll reaches the page top")
            point.click()
            waitForTitle({ $0.contains("click") }, "\(layout): a click reaches the page top")
            XCTAssertEqual(window.frame, before, "\(layout): the window does not move")
            keepScreenshot("6-card-sidebar-\(layout)", app)
        }
        // The hidden sidebar peeks at the window's edge with the lights in its corner.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 2, dy: 0)).hover()
        Thread.sleep(forTimeInterval: 0.8)
        keepScreenshot("7-peek", app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).hover()
        app.typeKey("s", modifierFlags: .command)
        // The sidebar's top band drags the window. This also moves it off the screen's top
        // edge, where a hidden menu bar takes a press a few points down.
        let band = app.groups["sidebar.windowControls"]
        let settled = expectation(for: NSPredicate { _, _ in
            band.exists && band.frame.minX == window.frame.minX
        }, evaluatedWith: nil)
        wait(for: [settled], timeout: 5)
        let docked = window.frame
        let bandGrip = band.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.75))
        bandGrip.press(forDuration: 0.2, thenDragTo: bandGrip.withOffset(CGVector(dx: 40, dy: 80)))
        let bandMoved = expectation(for: NSPredicate { _, _ in window.frame.origin != docked.origin }, evaluatedWith: nil)
        wait(for: [bandMoved], timeout: 5)
        XCTAssertEqual(window.frame.size, docked.size, "dragging the band moves the window, never resizes it")
        // The frame above the card drags the window.
        let start = window.frame
        let grip = window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0)).withOffset(CGVector(dx: 0, dy: 3))
        grip.press(forDuration: 0.2, thenDragTo: grip.withOffset(CGVector(dx: -40, dy: 30)))
        let moved = expectation(for: NSPredicate { _, _ in window.frame.origin != start.origin }, evaluatedWith: nil)
        wait(for: [moved], timeout: 5)
        XCTAssertEqual(window.frame.size, start.size, "dragging the frame moves the window, never resizes it")
        // A double-click on the frame does what the system's title-bar setting asks: zoom by
        // default (and "Fill"); minimize and nothing are left alone here.
        let action = CFPreferencesCopyAppValue("AppleActionOnDoubleClick" as CFString, kCFPreferencesAnyApplication) as? String
        if action != "Minimize", action != "None" {
            let dragged = window.frame
            grip.doubleClick()
            let zoomed = expectation(for: NSPredicate { _, _ in window.frame != dragged }, evaluatedWith: nil)
            wait(for: [zoomed], timeout: 5)
            keepScreenshot("8-frame-double-click", app)
        }
    }

    /// Screenshots need Screen Recording for the test runner; without it set
    /// `RAIN_UI_SCREENSHOTS=0` and the event checks still run.
    private func keepScreenshot(_ name: String, _ app: XCUIApplication) {
        guard ProcessInfo.processInfo.environment["RAIN_UI_SCREENSHOTS"] != "0" else { return }
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
