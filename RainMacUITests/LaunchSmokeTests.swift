// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
import Network

/// Navigation smoke for two HTTPS pages supplied by the test runner.
/// A skip means the runner was not configured. It is not a pass.
/// This does not prove video playback. Playback is checked separately with the site's own controls.
final class LaunchSmokeTests: XCTestCase {
    /// One keyboard-only path; the app uses isolated Debug stores and never unlocks passwords.
    func testKeyboardTabsSpacesAndLockedPasswords() throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "Loopback fixture ready")
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                let body = "<html><title>Keyboard Fixture</title><body>Keyboard fixture</body></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let app = XCUIApplication()
        app.launchArguments = ["--rain-test-muted", "--rain-focus-diagnostics", "-RainUITesting", "YES"]
        let isolationToken = UUID().uuidString
        app.launchEnvironment["RAIN_UI_TEST_ISOLATION"] = isolationToken
        app.launch()
        defer { app.terminate() }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let isolatedWindow = app.windows["rain.ui-test.isolated.\(isolationToken)"]
        guard isolatedWindow.waitForExistence(timeout: 15) else {
            XCTFail("App did not prove this run's Debug isolation; refusing keyboard input")
            app.terminate()
            return
        }
        // Seed a second space through the same keyboard route used by the owner.
        app.typeKey("n", modifierFlags: [.control, .command])
        let name = app.textFields["newSpace.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.typeText("Keyboard Space")
        name.typeKey(.return, modifierFlags: [])
        let created = expectation(for: NSPredicate { _, _ in
            !app.textFields["newSpace.name"].exists
        }, evaluatedWith: nil)
        wait(for: [created], timeout: 5)
        app.typeKey(.leftArrow, modifierFlags: [.option, .command])
        app.typeKey("t", modifierFlags: .command)
        let address = openAddressField(in: app)
        replaceAddress(address, in: app, with: "http://127.0.0.1:\(port.rawValue)/keyboard")
        address.typeKey(.return, modifierFlags: [])
        waitForPage(app, titleContains: "Keyboard Fixture")
        app.typeKey("\\", modifierFlags: [.shift, .command])
        XCTAssertTrue(app.searchFields["tabOverview.search"].waitForExistence(timeout: 5))
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        let chosen = expectation(for: NSPredicate { _, _ in
            !app.searchFields["tabOverview.search"].exists
        }, evaluatedWith: nil)
        wait(for: [chosen], timeout: 5)
        app.typeKey(.rightArrow, modifierFlags: [.option, .command])
        let switched = expectation(for: NSPredicate { _, _ in
            app.radioButtons["Keyboard Space"].exists && app.radioButtons["Keyboard Space"].isSelected
        }, evaluatedWith: nil)
        wait(for: [switched], timeout: 5)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.windows["Settings"].waitForExistence(timeout: 5))
        // This menu equivalent selects the pane without touching Unlock.
        app.typeKey(",", modifierFlags: [.option, .command])
        XCTAssertTrue(app.staticTexts["Passwords are locked"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Unlock passwords"].exists)
        // Every control in the locked pane is named for VoiceOver (window buttons excepted).
        let settingsButtons = app.windows["Settings"].buttons.allElementsBoundByIndex
            .filter { !$0.identifier.hasPrefix("_XCUI") }
        XCTAssertGreaterThan(settingsButtons.count, 1)
        for button in settingsButtons {
            XCTAssertFalse(button.label.trimmingCharacters(in: .whitespaces).isEmpty, "Unlabeled Settings button: \(button.debugDescription)")
        }
        app.typeKey("w", modifierFlags: .command)
        let closedSettings = expectation(for: NSPredicate { _, _ in !app.windows["Settings"].exists }, evaluatedWith: nil)
        wait(for: [closedSettings], timeout: 5)
        // Close Tab must leave an empty browser window open, even with tabs in another space.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(isolatedWindow.exists)
        app.typeKey(.leftArrow, modifierFlags: [.option, .command])
        // Close the fixture tab; the browser window must still remain open.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(isolatedWindow.exists)
    }

    func testRealSiteNavigationAddressAndBack() throws {
        guard
            let firstRaw = ProcessInfo.processInfo.environment["RAIN_ACCEPTANCE_URL"],
            let secondRaw = ProcessInfo.processInfo.environment["RAIN_ACCEPTANCE_SECOND_URL"],
            let firstTitle = ProcessInfo.processInfo.environment["RAIN_ACCEPTANCE_FIRST_TITLE_CONTAINS"],
            let secondTitle = ProcessInfo.processInfo.environment["RAIN_ACCEPTANCE_SECOND_TITLE_CONTAINS"],
            !firstRaw.isEmpty, !secondRaw.isEmpty,
            !firstTitle.isEmpty, !secondTitle.isEmpty
        else {
            throw XCTSkip(
                "Set RAIN_ACCEPTANCE_URL, RAIN_ACCEPTANCE_SECOND_URL, RAIN_ACCEPTANCE_FIRST_TITLE_CONTAINS, and RAIN_ACCEPTANCE_SECOND_TITLE_CONTAINS on the test runner. A skip is not a pass."
            )
        }
        try requireHTTPS("RAIN_ACCEPTANCE_URL", firstRaw)
        try requireHTTPS("RAIN_ACCEPTANCE_SECOND_URL", secondRaw)
        try requireDistinctTitles(firstTitle, secondTitle)

        let app = XCUIApplication()
        app.launchArguments = ["--rain-test-muted", "--rain-focus-diagnostics", "-RainUITesting", "YES"]
        app.launch()
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 5) else {
            XCTFail("App did not become runningForeground within 5s after activate. Cmd+L is not delivered until the app is foreground.")
            return
        }

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15), "browser window did not appear")

        let field = openAddressField(in: app)
        replaceAddress(field, in: app, with: firstRaw)
        field.typeKey(.return, modifierFlags: [])
        waitForPage(app, titleContains: firstTitle)
        let committed = openAddressField(in: app)
        let firstCommitted = (committed.value as? String) ?? ""
        let firstHostPath = try XCTUnwrap(Self.hostPath(of: firstCommitted))
        assertNoFailureUI(app)

        replaceAddress(committed, in: app, with: secondRaw)
        committed.typeKey(.return, modifierFlags: [])
        waitForPage(app, titleContains: secondTitle)
        assertNoFailureUI(app)

        app.typeKey("[", modifierFlags: .command)
        waitForPage(app, titleContains: firstTitle)
        let restoredField = openAddressField(in: app)
        let restored = waitForHostPath(restoredField, equalTo: firstHostPath)
        assertNoFailureUI(app)

        let draft = "https://invalid.example/rain-acceptance-draft"
        replaceAddress(restoredField, in: app, with: draft)
        XCTAssertEqual(restoredField.value as? String, draft)
        // Escape closes the suggestions, a second Escape puts the field away; ⌘L brings the address back.
        restoredField.typeKey(.escape, modifierFlags: [])
        restoredField.typeKey(.escape, modifierFlags: [])
        let away = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: restoredField)
        wait(for: [away], timeout: 5)
        let afterEscape = openAddressField(in: app)
        let restoredAddress = waitForHostPath(afterEscape, equalTo: firstHostPath)
        XCTAssertEqual(restoredAddress, restored)
        assertNoFailureUI(app)
    }

    private func requireHTTPS(_ name: String, _ raw: String) throws {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else {
            XCTFail("\(name) must be an https URL with a host. A non-https value is not acceptance.")
            throw AcceptanceConfigurationError.notHTTPS
        }
    }

    private func requireDistinctTitles(_ first: String, _ second: String) throws {
        guard first != second else {
            XCTFail("RAIN_ACCEPTANCE_FIRST_TITLE_CONTAINS and RAIN_ACCEPTANCE_SECOND_TITLE_CONTAINS must differ.")
            throw AcceptanceConfigurationError.titlesNotDistinct
        }
    }

    private func waitForPage(_ app: XCUIApplication, titleContains expectedTitle: String) {
        let web = app.webViews.firstMatch
        let window = app.windows.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 30), "webview did not appear")
        let ready = expectation(for: NSPredicate { _, _ in
            guard web.exists, web.descendants(matching: .any).count > 0 else { return false }
            let accessible = web.label + "\n" + web.title
            guard accessible.contains(expectedTitle) else { return false }
            guard window.exists, window.title.contains(expectedTitle) else { return false }
            return true
        }, evaluatedWith: nil)
        let result = XCTWaiter.wait(for: [ready], timeout: 90)
        XCTAssertEqual(result, .completed, "committed https page content and title did not appear")
    }

    private func waitForHostPath(_ field: XCUIElement, equalTo expected: String) -> String {
        let ready = expectation(for: NSPredicate { _, _ in
            guard field.exists, let raw = field.value as? String else { return false }
            return Self.hostPath(of: raw) == expected
        }, evaluatedWith: nil)
        let result = XCTWaiter.wait(for: [ready], timeout: 45)
        XCTAssertEqual(result, .completed, "the command bar did not show the committed host and path")
        return (field.value as? String) ?? ""
    }

    @discardableResult
    /// The field exists only while raised or resting on a New Tab, and ⌘L toggles a raised
    /// one away (`mac-card-chrome` D4), so ⌘L is pressed only when the field is away.
    private func openAddressField(in app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["addressField"]
        if !field.exists {
            app.typeKey("l", modifierFlags: .command)
        }
        XCTAssertTrue(field.waitForExistence(timeout: 5), "address field did not appear")
        return field
    }

    private func replaceAddress(_ field: XCUIElement, in app: XCUIApplication, with text: String) {
        if !field.exists { app.typeKey("l", modifierFlags: .command) }
        XCTAssertTrue(field.waitForExistence(timeout: 5), "address field did not appear")
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
        XCTAssertEqual(field.value as? String, text, "typing reaches the address field")
    }


    private func assertNoFailureUI(_ app: XCUIApplication) {
        XCTAssertFalse(app.descendants(matching: .any)["protectionError"].exists)
        XCTAssertFalse(app.staticTexts["Protection didn't start"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["loadError"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["contentCrash"].exists)
    }

    private enum AcceptanceConfigurationError: Error {
        case notHTTPS
        case titlesNotDistinct
    }

    private static func hostPath(of raw: String) -> String? {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else {
            return nil
        }
        let path = url.path.isEmpty ? "/" : url.path
        return host.lowercased() + path
    }
}
