// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Admission, quit ordering, flush recovery, and isolated cookie removal.
/// Web views never load a network URL. Cookie fixtures use `.invalid` hosts on stores this suite owns.
@MainActor
final class WebsiteDataControllerTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    /// Nested types do not inherit the suite's actor isolation.
    private var savedTabbing = false
    private var root: URL?
    private var tasks: [Task<Void, Never>] = []

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("website-data-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory
    }

    override func tearDown() async throws {
        let pendingTasks = tasks
        tasks = []
        pendingTasks.forEach { $0.cancel() }
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    func testExplicitStoreCookieRemovalLeavesOtherStoreAndLibraryRows() async throws {
        let token = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let name = "rain\(token.prefix(12))"
        let domain = "clear-\(token.prefix(8)).invalid"
        let normalValue = "normal-\(token.prefix(6))"
        let privateValue = "private-\(token.prefix(6))"
        let normalStore = WKWebsiteDataStore.nonPersistent()
        let privateStore = WKWebsiteDataStore.nonPersistent()
        try await setCookie(normalStore.httpCookieStore, name: name, value: normalValue, domain: domain)
        try await setCookie(privateStore.httpCookieStore, name: name, value: privateValue, domain: domain)
        let normalBefore = try await cookies(normalStore.httpCookieStore, name: name, domain: domain)
        let privateBefore = try await cookies(privateStore.httpCookieStore, name: name, domain: domain)
        let normalSeed = normalBefore.map(\.value)
        let privateSeed = privateBefore.map(\.value)
        XCTAssertEqual(normalSeed, [normalValue])
        XCTAssertEqual(privateSeed, [privateValue])

        let page = URL(string: "https://kept-\(token.prefix(8)).invalid/page")!
        let library = try await BrowserLibraryStore.open(at: fileURL("library.sqlite"))
        try await library.recordVisit(
            url: page,
            title: "Kept",
            date: Date(timeIntervalSince1970: 1_700_000_100),
            privacy: .normal
        )
        _ = try await library.addBookmark(url: page, title: "Kept mark", privacy: .normal)
        let historyBefore = try await library.history(matching: "", limit: 10)
        let marksBefore = try await library.bookmarks()

        let controller = WebsiteDataController(store: normalStore)
        let finished = expectation(description: "explicit store removal finished")
        let ticket = try controller.beginClear()
        tasks.append(Task { @MainActor in
            await ticket.value
            finished.fulfill()
        })
        await fulfillment(of: [finished], timeout: 3)
        let normalAfter = try await cookies(normalStore.httpCookieStore, name: name, domain: domain)
        let privateAfter = try await cookies(privateStore.httpCookieStore, name: name, domain: domain)
        let historyAfter = try await library.history(matching: "", limit: 10)
        let marksAfter = try await library.bookmarks()
        let revision = controller.completedRevision
        let clearing = controller.isClearing
        let removedValues = normalAfter.map(\.value)
        let retainedValues = privateAfter.map(\.value)
        XCTAssertEqual(removedValues, [])
        XCTAssertEqual(retainedValues, [privateValue])
        XCTAssertEqual(historyAfter, historyBefore)
        XCTAssertEqual(marksAfter, marksBefore)
        XCTAssertEqual(revision, 1)
        XCTAssertFalse(clearing)
    }

    private func fileURL(_ name: String) throws -> URL {
        try XCTUnwrap(root).appendingPathComponent(name)
    }

    private func setCookie(_ store: WKHTTPCookieStore, name: String, value: String, domain: String) async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: name,
            .value: value,
            .domain: domain,
            .path: "/"
        ]))
        let done = expectation(description: "set \(name)")
        store.setCookie(cookie) { done.fulfill() }
        await fulfillment(of: [done], timeout: 3)
    }

    private func cookies(_ store: WKHTTPCookieStore, name: String, domain: String) async throws -> [HTTPCookie] {
        let done = expectation(description: "read \(name)")
        var found: [HTTPCookie] = []
        store.getAllCookies { cookies in
            found = cookies.filter { $0.name == name && ($0.domain == domain || $0.domain == ".\(domain)") }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        return found
    }
}
