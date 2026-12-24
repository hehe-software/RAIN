// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Profile-scoped Reading List admission through a restored tab.
@MainActor
final class ReadingListProfileTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private var root: URL!
    private var suiteName: String!
    private var widths: SidebarWidthStore!
    private var savedTabbing = false
    private var workspaces: [BrowserWorkspace] = []
    /// Non-Personal profiles whose sessions this suite restored or showed.
    private var stores: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("reading-list-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let name = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").readinglist.tests.\(UUID().uuidString)"
        suiteName = name
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        widths = SidebarWidthStore(defaults: defaults)
    }

    override func tearDown() async throws {
        var closing = workspaces
        workspaces.removeAll()
        let created = stores
        stores = []
        await UIReviewSnapshots.release(&closing, removing: created)
        if let suiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        try await super.tearDown()
    }

    func testReadingListAddPreservesProfileIdentityAndRejectsPrivateWrites() async throws {
        let (library, workID) = try await makeLibrary()
        let page = URL(string: "https://b.example.invalid/article")!
        let workspace = try openWorkspace(library: library, pages: [(workID, page)])
        let window = try XCTUnwrap(workspace.controllers.first { $0.spaceKey?.profileID == workID })
        let session = window.session
        let profileID = window.spaceKey?.profileID ?? session.browsingContext.profileID
        let committed = try XCTUnwrap(session.committedURL)
        let addition = try XCTUnwrap(
            ReadingListMenu.addition(isPrivate: session.isPrivate, url: committed, profileID: profileID)
        )
        XCTAssertEqual(addition.profileID, workID)
        XCTAssertEqual(addition.url, page)

        let first = try await library.addToReadingList(
            url: addition.url,
            title: "First title",
            summary: "first summary",
            privacy: .normal,
            profileID: addition.profileID
        )
        let revised = String(repeating: "s", count: 600)
        let second = try await library.addToReadingList(
            url: addition.url,
            title: "Second title",
            summary: revised,
            privacy: .normal,
            profileID: addition.profileID
        )

        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(second.created, first.created)
        XCTAssertEqual(second.title, "Second title")
        XCTAssertEqual(second.summary, String(repeating: "s", count: 500))
        let workRows = try await library.readingList(profileID: workID)
        XCTAssertEqual(workRows.map(\.id), [first.id])
        XCTAssertEqual(workRows.map(\.title), ["Second title"])
        let personalRows = try await library.readingList(profileID: BrowserProfile.personalID)
        XCTAssertTrue(personalRows.isEmpty)
        try await privateWindowCannotAddToReadingList()
    }

    private func privateWindowCannotAddToReadingList() async throws {
        let (library, workID) = try await makeLibrary()
        let page = URL(string: "https://b.example.invalid/secret")!
        let privateSession = BrowserSession(
            committedURL: page,
            browsingContext: BrowsingContext(mode: .privateBrowsing),
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                QuietWebView(frame: .zero, configuration: configuration)
            }
        )
        XCTAssertNil(
            ReadingListMenu.addition(
                isPrivate: privateSession.isPrivate,
                url: privateSession.committedURL,
                profileID: privateSession.browsingContext.profileID
            )
        )
        XCTAssertNil(ReadingListMenu.addition(isPrivate: false, url: URL(string: "about:blank"), profileID: workID))
        XCTAssertNil(
            ReadingListMenu.addition(
                isPrivate: false,
                url: URL(string: "https://user@b.example.invalid/secret"),
                profileID: workID
            )
        )

        do {
            _ = try await library.addToReadingList(
                url: page,
                title: "Secret",
                summary: "no",
                privacy: .privateBrowsing,
                profileID: workID
            )
            XCTFail("expected a private add to be refused")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .privateBrowsingRejected)
        }
        let workRows = try await library.readingList(profileID: workID)
        let personalRows = try await library.readingList(profileID: BrowserProfile.personalID)
        XCTAssertTrue(workRows.isEmpty)
        XCTAssertTrue(personalRows.isEmpty)
    }

    private func makeLibrary() async throws -> (BrowserLibraryController, UUID) {
        let database = root.appendingPathComponent("library-\(UUID().uuidString).sqlite")
        let workID = try await Self.createWorkProfile(at: database)
        let controller = BrowserLibraryController(fileURL: database)
        await controller.start()
        XCTAssertTrue(controller.isAvailable)
        XCTAssertTrue(controller.isSpaceCatalogReady)
        let profiles = controller.spaceLibrary.profiles().map(\.id)
        XCTAssertTrue(profiles.contains(workID))
        XCTAssertTrue(profiles.contains(BrowserProfile.personalID))
        return (controller, workID)
    }

    private static func createWorkProfile(at database: URL) async throws -> UUID {
        let store = try await BrowserLibraryStore.open(at: database)
        let profile = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        return profile.id
    }

    private func openWorkspace(
        library: BrowserLibraryController,
        pages: [(profileID: UUID, url: URL)]
    ) throws -> BrowserWorkspace {
        var windows: [Session2Window] = []
        var spaces: [Session2SpaceState] = []
        for page in pages {
            let space = Session2SpaceRef.default(profileID: page.profileID)
            let tab = UUID()
            windows.append(Session2Window(id: UUID(), frame: nil, space: space))
            spaces.append(
                try Session2SpaceState(
                    space: space,
                    tabs: [try Session2Tab(id: tab, url: page.url)],
                    pinnedTabs: [],
                    selectedTabID: tab,
                    splits: []
                )
            )
        }
        let snapshot = try SessionSnapshot2(windows: windows, spaces: spaces, essentials: [])
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in
                BrowserSession(
                    id: id,
                    committedURL: url,
                    browsingContext: BrowsingContext(mode: .normal),
                    rulesLoader: { _ in [] },
                    webViewFactory: { configuration in
                        QuietWebView(frame: .zero, configuration: configuration)
                    }
                )
            },
            sidebarWidths: widths
        )
        try workspace.restore(snapshot: snapshot)
        for page in pages where page.profileID != BrowserProfile.personalID && !stores.contains(page.profileID) {
            stores.append(page.profileID)
        }
        for controller in workspace.controllers {
            controller.window?.setFrame(NSRect(x: -4000, y: -4000, width: 800, height: 600), display: false)
        }
        workspaces.append(workspace)
        return workspace
    }

}
