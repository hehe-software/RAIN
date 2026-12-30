// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import XCTest
import ZIPFoundation
@testable import RainMac

@MainActor
final class PasswordImportFlowTests: XCTestCase {
    /// Regression (2026-11-12): each step button was constrained to its stack before it
    /// joined it. AppKit raised "no common ancestor", so Move to Rain never opened in the
    /// app (and an async test host aborted). Since the 2026-10-28 step list.
    func testMoveToRainOpensWithEveryStep() throws {
        let service = DefaultBrowserService(isDefault: { false }, setDefault: { _ in })
        let controller = MoveToRainWindowController(store: InMemoryCredentialStore(), service: service, importLibrary: {})
        controller.show()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.isVisible)
        window.contentView?.layoutSubtreeIfNeeded()
        func steps(in view: NSView) -> [NSView] {
            let own = (view.accessibilityIdentifier().hasPrefix("moveToRain.step.") ? [view] : [])
            return own + view.subviews.flatMap(steps(in:))
        }
        let rows = steps(in: try XCTUnwrap(window.contentView))
        XCTAssertEqual(rows.count, 5)
        XCTAssertTrue(rows.allSatisfy { $0.frame.height == 32 && $0.frame.width > 0 })
        // Regression: with keyboard navigation on, AppKit focused the first
        // step row on opening, so a focus ring sat on "Default browser" whatever the step.
        XCTAssertFalse(rows.contains { $0 === window.firstResponder }, "Move to Rain opens with no step row focused")
    }

    func testSyntheticExportsImportWithoutSecretsOrPaymentPayloadAccess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InMemoryCredentialStore()
        let coordinator = PasswordImportCoordinator(store: store)
        let log = PasswordImportLog()
        coordinator.log = log
        let secret = "synthetic-\"password,with\r\nnewlines"
        let ignoredSecret = "synthetic-otp-never-decoded"
        let user = "reader,\"name\"\r\nsecond line"
        let browserHeaders = ["name", "url", "username", "password", "note"]
        let fixtures: [(String, [String])] = [
            ("chrome", browserHeaders), ("edge", browserHeaders), ("brave", browserHeaders),
            ("arc", browserHeaders), ("opera", browserHeaders), ("vivaldi", browserHeaders),
            ("firefox", ["url", "username", "password", "httpRealm", "formActionOrigin", "guid", "timeCreated", "timeLastUsed", "timePasswordChanged"]),
            ("safari", ["Title", "URL", "Username", "Password", "Notes", "OTPAuth"]),
            ("apple", ["Title", "URL", "Username", "Password", "Notes", "OTPAuth"]),
            ("onepassword", ["Title", "Url", "Username", "Password", "OTPAuth", "Favorite", "Archived", "Tags", "Notes"]),
            ("bitwarden", ["folder", "favorite", "type", "name", "notes", "fields", "reprompt", "login_uri", "login_username", "login_password", "login_totp"]),
            ("dashlane", ["username", "username2", "username3", "title", "password", "note", "url", "category", "otpSecret"]),
            ("lastpass", ["url", "username", "password", "totp", "extra", "name", "grouping", "fav"]),
            ("proton", ["type", "name", "url", "email", "username", "password", "note", "totp", "createTime", "modifyTime", "vault"]),
            ("unknown", ["URL", "USERNAME", "PASSWORD", "arbitrary"])
        ]
        func csv(_ rows: [[String]]) -> Data {
            Data(("\u{feff}" + rows.map { row in row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n").utf8)
        }
        var added = 0, updated = 0, unchanged = 0, invalid = 0, codes = 0
        for (name, headers) in fixtures {
            let origin = try XCTUnwrap(LoginOrigin(imported: "https://\(name).example.test/login"))
            let expectedUser = name == "proton" ? "email@example.test" : user
            if name == "chrome" || name == "firefox" {
                _ = try await store.save(NewLogin(origin: origin, username: expectedUser, password: name == "chrome" ? "previous-synthetic-secret" : secret))
            }
            func row(url: String? = nil, password: String? = nil, type: String = "login") -> [String] {
                headers.map { header in
                    switch header.lowercased() {
                    case "url", "login_uri": url ?? origin.description + "/path,with-comma"
                    case "username", "login_username": name == "proton" ? "" : user
                    case "email": "email@example.test"
                    case "password", "login_password": password ?? secret
                    case "type": type
                    case "otpauth", "otpsecret", "totp", "login_totp": ignoredSecret
                    case "notes", "note", "extra": "ignored note,\r\nwith \"quotes\""
                    case "category": "personal"
                    default: ""
                    }
                }
            }
            var rows = [headers, row()]
            if name == "chrome" {
                rows = [headers, row(password: "superseded-synthetic-password"), row(), row(url: ""), row(password: ""), row(url: "http://http-only.example.test")]
            }
            if name == "bitwarden" { rows += [row(type: "card"), row(type: "note"), row(type: "identity")] }
            if name == "lastpass" { rows += [row(url: "http://sn")] }
            let bytes = csv(rows)
            let file = directory.appendingPathComponent(name + ".csv")
            try bytes.write(to: file)
            let parsed = try PasswordCSVImporter.parse(bytes)
            XCTAssertEqual(parsed.valid, name == "chrome" ? 3 : 1)
            XCTAssertFalse(String(reflecting: parsed.logins).contains(secret))
            let summary = await coordinator.importFile(file)
            XCTAssertNil(summary.failure)
            XCTAssertFalse(summary.cancelled)
            XCTAssertEqual(summary.remaining, 0)
            XCTAssertEqual(summary.duplicates, name == "chrome" ? 1 : 0)
            XCTAssertEqual(summary.invalid, name == "chrome" ? 2 : 0)
            XCTAssertEqual(summary.updated, name == "chrome" ? 1 : 0)
            XCTAssertEqual(summary.unchanged, name == "firefox" ? 1 : 0)
            XCTAssertEqual(summary.added, name == "chrome" ? 1 : (name == "firefox" ? 0 : 1))
            if name == "bitwarden" {
                XCTAssertEqual(summary.notImported.cards, 1)
                XCTAssertEqual(summary.notImported.notes, 1)
                XCTAssertEqual(summary.notImported.identities, 1)
            }
            if name == "lastpass" { XCTAssertEqual(summary.notImported.notes, 1) }
            added += summary.added; updated += summary.updated; unchanged += summary.unchanged
            invalid += summary.invalid; codes += summary.notImported.codes
            let logins = try await store.logins(for: origin)
            XCTAssertEqual(logins.count, 1)
            XCTAssertEqual(logins.first?.username, expectedUser)
            let auth = StubLoginAuthenticator(result: true)
            let authenticated = await auth.authenticate(reason: "Verify synthetic import")
            XCTAssertTrue(authenticated)
            if authenticated {
                let saved = try await store.password(for: XCTUnwrap(logins.first?.id))
                // Avoid XCTest's equality failure output revealing the canary.
                XCTAssertTrue(saved == secret)
            }
        }
        XCTAssertEqual(added, 14)
        XCTAssertEqual(updated, 1)
        XCTAssertEqual(unchanged, 1)
        XCTAssertEqual(invalid, 2)
        XCTAssertEqual(codes, 7)
        let all = try await store.allLogins()
        XCTAssertEqual(all.count, 16)
        XCTAssertTrue(all.contains { $0.origin.scheme == "http" })

        // Blank lines alone are ignored. Explicit empty and ragged records are invalid.
        let emptyRows = try PasswordCSVImporter.parse(Data(("url,username,password\r\n\r\n,,\r\n,\r\n,,,,\r\n\"\"\r\n" +
            "mailto:reader@example.test,u,p\r\nandroid://app,u,p\r\nexample.test:8443/login,u,p\r\n").utf8))
        XCTAssertEqual(emptyRows.invalid, 6)
        XCTAssertEqual(emptyRows.valid, 1)
        XCTAssertEqual(emptyRows.logins.first?.origin.port, 8443)

        // Bug (2026-12-25): Bitwarden and Proton Pass join a login's addresses in one cell, which
        // Rain dropped or saved under a host like "one.test,two.test". RoboForm and KeePass name
        // their columns differently.
        func hosts(_ text: String) throws -> [String] {
            let result = try PasswordCSVImporter.parse(Data(text.utf8))
            XCTAssertTrue(result.logins.allSatisfy { $0.username == "u" && $0.password == "p" })
            return result.logins.map(\.origin.host)
        }
        let bitwarden = "type,login_uri,login_username,login_password\r\nlogin,"
        XCTAssertEqual(try hosts(bitwarden + "\"https://one.test/a,https://two.test\",u,p\r\n"), ["one.test", "two.test"])
        XCTAssertEqual(try hosts(bitwarden + "\"one.test,two.test\",u,p\r\n"), ["one.test", "two.test"])
        XCTAssertEqual(try hosts(bitwarden + "\"androidapp://app.one,https://one.test,https://one.test/b\",u,p\r\n"), ["one.test"])
        XCTAssertEqual(try hosts("url,username,password\r\n\"https://one.test/x,y?z=1,2, https://two.test\",u,p\r\n"), ["one.test", "two.test"])
        XCTAssertEqual(try hosts("Name,Url,MatchUrl,Login,Pwd,Note\r\nn,https://one.test,,u,p,\r\n"), ["one.test"])
        XCTAssertEqual(try hosts("Account,Login Name,Password,Web Site,Comments\r\na,u,p,one.test,\r\n"), ["one.test"])

        // A Safari-style archive: payment local header and payload must never be read.
        let zip = directory.appendingPathComponent("safari-export.zip")
        let archive = try Archive(url: zip, accessMode: .create)
        let payloads = [("Passwords.csv", csv([["Title", "URL", "Username", "Password", "Notes", "OTPAuth"], ["Synthetic", "https://zip.example.test", "zip-reader", secret, "", ignoredSecret]])),
                        ("PaymentCards.json", Data("synthetic-payment-payload-never-opened".utf8))]
        for (path, bytes) in payloads {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { position, size in
                bytes.subdata(in: Int(position)..<min(Int(position) + size, bytes.count))
            }
        }
        let zipLog = PasswordImportLog()
        coordinator.log = zipLog
        let zipSummary = await coordinator.importFile(zip)
        XCTAssertNil(zipSummary.failure)
        XCTAssertEqual(zipSummary.added, 1)
        XCTAssertEqual(zipSummary.notImported.codes, 1)
        // Inspect only the synthetic fixture to identify its protected byte range.
        let fixture = try Data(contentsOf: zip)
        let payment = try fixtureEntry("PaymentCards.json", in: fixture)
        XCTAssertFalse(zipLog.reads.overlaps(payment.localRange))
        let passwords = try fixtureEntry("Passwords.csv", in: fixture)
        XCTAssertTrue(zipLog.reads.overlaps(passwords.localRange))
        XCTAssertGreaterThan(zipLog.reads.largestRead, 0)
        let repeated = await coordinator.importFile(zip)
        XCTAssertEqual(repeated.unchanged, 1)
        XCTAssertEqual(repeated.updated, 0)

        // Regressions: truncated footer, central offset beyond EOF, expansion cap.
        var pastEOF = fixture
        writeFixture32(&pastEOF, fixture.count - 22 + 16, fixture.count + 1)
        var oversized = fixture
        writeFixture32(&oversized, passwords.centralOffset + 24, PasswordCSVImporter.maximumBytes + 1)
        let beforeFailures = try await store.allLogins()
        for (name, bytes) in [("truncated", Data(fixture.dropLast(12))), ("past-eof", pastEOF), ("oversized", oversized)] {
            let badZIP = directory.appendingPathComponent(name + ".zip")
            try bytes.write(to: badZIP)
            let readLog = PasswordImportLog()
            coordinator.log = readLog
            let failure = await coordinator.importFile(badZIP)
            XCTAssertFalse(failure.failure?.isEmpty ?? true)
            XCTAssertEqual(failure.added + failure.updated + failure.unchanged, 0)
            let afterFailure = try await store.allLogins()
            XCTAssertEqual(afterFailure, beforeFailures)
            XCTAssertFalse(readLog.events.contains("passwordsEntryOpened"))
        }

        // A stored card payload stays excluded too (no reliance on compression).
        let storedZIP = directory.appendingPathComponent("stored.zip")
        let storedArchive = try Archive(url: storedZIP, accessMode: .create)
        for (path, bytes) in payloads.reversed() {
            try storedArchive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .none) { position, size in
                bytes.subdata(in: Int(position)..<min(Int(position) + size, bytes.count))
            }
        }
        let storedLog = PasswordImportLog()
        coordinator.log = storedLog
        let storedSummary = await coordinator.importFile(storedZIP)
        XCTAssertNil(storedSummary.failure)
        XCTAssertEqual(storedSummary.unchanged, 1)
        let storedFixture = try Data(contentsOf: storedZIP)
        XCTAssertFalse(storedLog.reads.overlaps(try fixtureEntry("PaymentCards.json", in: storedFixture).localRange))
        for events in [log.events, zipLog.events] {
            let captured = events.joined(separator: "\n")
            XCTAssertFalse(captured.contains(secret))
            XCTAssertFalse(captured.contains(ignoredSecret))
            XCTAssertFalse(captured.contains(user))
            XCTAssertFalse(captured.contains("synthetic-payment-payload"))
        }

        // Reject malformed/unknown formats with no partial writes or value-bearing errors.
        for text in ["name,note\r\nx,secret", "url,username,password\r\nhttps://bad.test,user,\"unterminated"] {
            let bad = directory.appendingPathComponent("bad.csv")
            try Data(text.utf8).write(to: bad)
            let summary = await coordinator.importFile(bad)
            XCTAssertNotNil(summary.failure)
            XCTAssertEqual(summary.added, 0)
        }
        let canceled = Task { @MainActor in await coordinator.importFile(directory.appendingPathComponent("chrome.csv")) }
        canceled.cancel()
        let canceledSummary = await canceled.value
        XCTAssertTrue(canceledSummary.cancelled)
        XCTAssertEqual(canceledSummary.added + canceledSummary.updated + canceledSummary.unchanged, 0)

        let partialFile = directory.appendingPathComponent("partial.csv")
        try csv([["url", "username", "password"],
                 ["https://partial-one.test", "one", secret],
                 ["https://partial-two.test", "two", secret]]).write(to: partialFile)
        let partialStore = InMemoryCredentialStore()
        let partialCoordinator = PasswordImportCoordinator(store: partialStore)
        let cancellation = PasswordImportCancellation()
        let observer = NotificationCenter.default.addObserver(forName: .rainCredentialStoreDidChange, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated {
                if notification.object as? InMemoryCredentialStore === partialStore { cancellation.task?.cancel() }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let partialTask = Task { @MainActor in await partialCoordinator.importFile(partialFile) }
        cancellation.task = partialTask
        let partial = await partialTask.value
        XCTAssertTrue(partial.cancelled)
        XCTAssertEqual(partial.added, 1)
        XCTAssertEqual(partial.remaining, 1)
        let kept = try await partialStore.allLogins()
        XCTAssertEqual(kept.count, 1)
    }
}

@MainActor
private final class PasswordImportCancellation {
    var task: Task<PasswordImportSummary, Never>?
}

// Helpers read only ZIPs created by this test, never an external export.
private func fixtureNumber(_ data: Data, _ offset: Int, _ width: Int) throws -> Int {
    guard offset >= 0, offset <= data.count, width <= data.count - offset else { throw CocoaError(.fileReadCorruptFile) }
    return (0..<width).reduce(0) { $0 | (Int(data[offset + $1]) << (8 * $1)) }
}

private func fixtureEntry(_ name: String, in data: Data) throws -> (centralOffset: Int, localRange: Range<Int>) {
    let footer = data.count - 22
    var cursor = try fixtureNumber(data, footer + 16, 4)
    while cursor < footer {
        let nameSize = try fixtureNumber(data, cursor + 28, 2)
        let extraSize = try fixtureNumber(data, cursor + 30, 2)
        let commentSize = try fixtureNumber(data, cursor + 32, 2)
        let start = cursor + 46
        guard start <= data.count, nameSize <= data.count - start else { throw CocoaError(.fileReadCorruptFile) }
        if String(decoding: data[start..<(start + nameSize)], as: UTF8.self) == name {
            let local = try fixtureNumber(data, cursor + 42, 4)
            let compressed = try fixtureNumber(data, cursor + 20, 4)
            let localName = try fixtureNumber(data, local + 26, 2)
            let localExtra = try fixtureNumber(data, local + 28, 2)
            return (cursor, local..<(local + 30 + localName + localExtra + compressed))
        }
        cursor += 46 + nameSize + extraSize + commentSize
    }
    throw CocoaError(.fileReadCorruptFile)
}

private func writeFixture32(_ data: inout Data, _ offset: Int, _ value: Int) {
    for index in 0..<4 { data[offset + index] = UInt8((value >> (index * 8)) & 0xff) }
}
