// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

@MainActor
final class SpaceCatalogTests: XCTestCase {
    private let personal = BrowserProfile.personalID
    /// Profiles a test made real website data stores for; removed in tearDown (task 1.5).
    private var createdStores: [UUID] = []
    /// Catalogs that still own a non-Personal profile's sessions when the test returns.
    private var heldCatalogs: [SpaceCatalog] = []

    override func tearDown() async throws {
        let stores = createdStores
        createdStores = []
        var held = heldCatalogs
        heldCatalogs = []
        await UIReviewSnapshots.release(&held, removing: stores)
        try await super.tearDown()
    }

    /// A launch keeps each session's pinned rows in that session (3.39
    /// moved them into the tiles at launch, after a one-time copy of the file). Loading
    /// writes no copy now, and a privacy clear still removes one an older version left.
    func testLaunchKeepsSessionPinsAndAPrivacyClearRemovesTheOldPinsCopy() async throws {
        let groupID = UUID()
        let library = personalLibrary(groups: [BrowserTabGroup(id: groupID, profileID: personal, name: "Other")])
        let tile = try Session2Essential(id: UUID(), pinnedURL: url("https://mail.example/"), url: url("https://mail.example/"))
        let a = try Session2PinnedTab(id: UUID(), url: url("https://a.example/away"), pinnedURL: url("https://a.example/home"))
        let b = try Session2PinnedTab(id: UUID(), url: nil, pinnedURL: url("https://b.example/"))
        let normal = try Session2Tab(id: UUID(), url: url("https://normal.example/"))
        let main = Session2SpaceRef.default(profileID: personal)
        let other = Session2SpaceRef.named(profileID: personal, groupID: groupID)
        let snapshot = try SessionSnapshot2(windows: [Session2Window(id: UUID(), frame: nil, space: main)], spaces: [
            Session2SpaceState(space: main, tabs: [normal], pinnedTabs: [a], selectedTabID: a.id, splits: []),
            Session2SpaceState(space: other, tabs: [], pinnedTabs: [b], selectedTabID: b.id, splits: []),
        ], essentials: [Session2ProfileEssentials(profileID: personal, essentials: [tile])])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pins-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStoreOf<SessionSnapshot2>(fileURL: root.appendingPathComponent("session.json"))
        try await store.schedule(snapshot)
        try await store.flush()
        let loadedDocument = try await store.load()
        let loaded = try XCTUnwrap(loadedDocument)
        let backupDirectory = root.appendingPathComponent("session.pre-pins")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))

        let catalog = SpaceCatalog(library: library)
        try catalog.apply(loaded, library: library)
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        XCTAssertEqual(profile.essentials.map(\.id), [tile.id])
        XCTAssertEqual(profile.defaultSpace.pinnedTabs.map(\.id), [a.id])
        XCTAssertEqual(profile.defaultSpace.pinnedTabs[0].session.committedURL, a.url)
        XCTAssertEqual(profile.defaultSpace.pinnedTabs[0].pinnedURL, a.pinnedURL)
        XCTAssertEqual(profile.defaultSpace.tabs.map(\.id), [normal.id])
        XCTAssertEqual(profile.defaultSpace.selectedTabID, a.id)
        XCTAssertEqual(profile.namedSpaces[0].pinnedTabs.map(\.id), [b.id])
        XCTAssertEqual(try assertValidSnapshot(catalog).spaces, snapshot.spaces)

        // An older version's copy holds history: a privacy clear removes every part of it.
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        try Data([1]).write(to: backupDirectory.appendingPathComponent("session.json"))
        let legacy = root.appendingPathComponent("session.pre-pins.json")
        try Data([1]).write(to: legacy)
        try Data([1]).write(to: legacy.appendingPathExtension("interaction-state"))
        try await store.clearInteractionStates(profileID: personal)
        for leftover in [backupDirectory, legacy, legacy.appendingPathExtension("interaction-state")] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path), leftover.lastPathComponent)
        }
    }

    // MARK: Snapshot round trip

    /// Three spaces in two profiles, essentials, a pin that navigated away from its pinned
    /// address, and splits round-trip byte-exactly; the pin stays in its session.
    func testSnapshotRoundTripPreservesSpacesEssentialsPinnedTabAndSplit() throws {
        let work = UUID()
        createdStores.append(work)
        let groupID = UUID()
        let library = FakeSpaceLibrary(
            storedProfiles: [
                BrowserProfile(id: personal, name: "Personal"),
                BrowserProfile(id: work, name: "Work"),
            ],
            groupsByProfile: [
                personal: [BrowserTabGroup(id: groupID, profileID: personal, name: "News")],
            ]
        )

        let a = try tab("https://a.example.com/")
        let b = try tab("https://b.example.com/")
        let c = try tab("https://c.example.com/")
        let d = try tab("https://d.example.com/")
        let e = try tab("https://e.example.com/")
        let f = try tab("https://f.example.com/")
        let threePane = try Session2Split(
            id: UUID(),
            tabIDs: [c.id, e.id, f.id],
            layout: .grid,
            fractions: [0.5, 0.25, 0.25]
        )
        let pin = try Session2PinnedTab(
            id: UUID(),
            url: url("https://site.example.com/away"),
            pinnedURL: url("https://site.example.com/")
        )
        let split = try Session2Split(
            id: UUID(),
            tabIDs: [a.id, b.id],
            layout: .sideBySide,
            fractions: [0.5, 0.5]
        )
        let essentialPersonal = try Session2Essential(
            id: UUID(),
            pinnedURL: url("https://mail.example.com/"),
            url: url("https://mail.example.com/inbox")
        )
        let essentialWork = try Session2Essential(
            id: UUID(),
            pinnedURL: url("https://board.example.com/"),
            url: url("https://board.example.com/")
        )
        let frame = try SessionWindowFrame(x: 40, y: 80, width: 1200, height: 800)
        let firstWindow = UUID()
        let secondWindow = UUID()
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(
                    id: firstWindow,
                    frame: frame,
                    space: .named(profileID: personal, groupID: groupID),
                    selectedEssentialID: essentialPersonal.id
                ),
                Session2Window(id: secondWindow, frame: nil, space: .default(profileID: work)),
            ],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: personal),
                    tabs: [a, b],
                    pinnedTabs: [],
                    selectedTabID: a.id,
                    splits: [split]
                ),
                try Session2SpaceState(
                    space: .named(profileID: personal, groupID: groupID),
                    tabs: [c, e, f],
                    pinnedTabs: [pin],
                    selectedTabID: pin.id,
                    splits: [threePane]
                ),
                try Session2SpaceState(
                    space: .default(profileID: work),
                    tabs: [d],
                    pinnedTabs: [],
                    selectedTabID: d.id,
                    splits: []
                ),
            ],
            essentials: [
                try Session2ProfileEssentials(profileID: personal, essentials: [essentialPersonal]),
                try Session2ProfileEssentials(profileID: work, essentials: [essentialWork]),
            ]
        )

        XCTAssertEqual(try SessionSnapshot2.decoded(from: try snapshot.encodedData()), snapshot)
        let catalog = SpaceCatalog(library: library)
        try catalog.apply(snapshot, library: library)

        let saved = try catalog.snapshot()
        XCTAssertEqual(saved.spaces, snapshot.spaces)
        try catalog.apply(saved, library: library)
        XCTAssertEqual(try catalog.snapshot(), saved)

        // The restored tree holds no web views: tabs load when the shell activates them.
        let allTabs = catalog.profiles.flatMap { profile in
            profile.essentials + profile.allSpaces.flatMap { $0.pinnedTabs + $0.tabs }
        }
        XCTAssertEqual(allTabs.count, 9)
        XCTAssertTrue(allTabs.allSatisfy { !$0.isLoaded })
        let named = try XCTUnwrap(catalog.profile(id: personal)?.namedSpaces.first)
        XCTAssertEqual(named.name, "News")
        XCTAssertEqual(named.selectedTabID, pin.id)
        XCTAssertEqual(named.pinnedTabs.map(\.id), [pin.id])
        XCTAssertEqual(named.pinnedTabs.first?.pinnedURL, url("https://site.example.com/"))
        XCTAssertFalse(try XCTUnwrap(named.pinnedTabs.first).showsPinnedAddress)
        XCTAssertEqual(catalog.profile(id: personal)?.essentials.map(\.id), [essentialPersonal.id])
        XCTAssertEqual(named.splits, [threePane])
        let defaultSpace = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        XCTAssertEqual(defaultSpace.splits, [split])
        XCTAssertEqual(catalog.window(id: firstWindow)?.selectedEssentialID, essentialPersonal.id)
        XCTAssertEqual(catalog.windowShowing(.persisted(.named(profileID: personal, groupID: groupID))), firstWindow)
        XCTAssertNil(catalog.windowShowing(.persisted(.default(profileID: personal))))
    }

    // MARK: Restore reconcile

    /// A group deleted from the library folds into its profile's default space, a deleted
    /// profile folds into Personal, and a window on the folded group is re-pointed.
    func testApplyFoldsDeletedGroupAndDeletedProfileAndRepointsWindow() throws {
        let work = UUID()
        createdStores.append(work)
        let ghost = UUID()
        let deletedGroup = UUID()
        // The library has no groups: deletedGroup is gone, and ghost is not a profile.
        let library = FakeSpaceLibrary(storedProfiles: [
            BrowserProfile(id: personal, name: "Personal"),
            BrowserProfile(id: work, name: "Work"),
        ])

        let native = try tab("https://native.example.com/")
        let foldedTab = try tab("https://folded.example.com/")
        let foldedPin = try Session2PinnedTab(
            id: UUID(),
            url: url("https://pin.example.com/current"),
            pinnedURL: url("https://pin.example.com/")
        )
        let ghostTab = try tab("https://ghost.example.com/")
        let ghostEssential = try Session2Essential(
            id: UUID(),
            pinnedURL: url("https://ghost-essential.example.com/"),
            url: url("https://ghost-essential.example.com/")
        )
        let windowID = UUID()
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(id: windowID, frame: nil, space: .named(profileID: work, groupID: deletedGroup)),
            ],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: work),
                    tabs: [native],
                    pinnedTabs: [],
                    selectedTabID: native.id,
                    splits: []
                ),
                try Session2SpaceState(
                    space: .named(profileID: work, groupID: deletedGroup),
                    tabs: [foldedTab],
                    pinnedTabs: [foldedPin],
                    selectedTabID: foldedTab.id,
                    splits: []
                ),
                try Session2SpaceState(
                    space: .default(profileID: ghost),
                    tabs: [ghostTab],
                    pinnedTabs: [],
                    selectedTabID: ghostTab.id,
                    splits: []
                ),
            ],
            essentials: [
                try Session2ProfileEssentials(profileID: ghost, essentials: [ghostEssential]),
            ]
        )

        let catalog = SpaceCatalog(library: library)
        try catalog.apply(snapshot, library: library)

        // The deleted group's tabs fold into Work's default space, after its own tabs;
        // the space's own selection wins.
        let workDefault = try XCTUnwrap(catalog.profile(id: work)?.defaultSpace)
        XCTAssertEqual(workDefault.tabs.map(\.id), [native.id, foldedTab.id])
        XCTAssertEqual(workDefault.pinnedTabs.map(\.id), [foldedPin.id])
        XCTAssertEqual(catalog.profile(id: work)?.essentials.map(\.id), [])
        XCTAssertEqual(workDefault.selectedTabID, native.id)
        XCTAssertNil(catalog.profile(id: ghost))

        // The deleted profile's tabs fold into Personal's default space; its essentials,
        // which belong to no remaining profile, are dropped.
        let personalDefault = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        XCTAssertEqual(personalDefault.tabs.map(\.id), [ghostTab.id])
        XCTAssertEqual(personalDefault.selectedTabID, ghostTab.id)
        XCTAssertEqual(catalog.profile(id: personal)?.essentials.count, 0)

        // The window that showed the deleted group is re-pointed at the default space.
        XCTAssertEqual(catalog.window(id: windowID)?.space, .persisted(.default(profileID: work)))

        // The reconciled model still encodes as a valid schema-2 document.
        let rebuilt = try catalog.snapshot()
        XCTAssertEqual(rebuilt.windows.map(\.space), [.default(profileID: work)])
        XCTAssertEqual(rebuilt.spaces.map(\.space), [.default(profileID: personal), .default(profileID: work)])
        XCTAssertEqual(rebuilt.spaces.last?.pinnedTabs.map(\.id), [foldedPin.id])
    }

    // MARK: Closing a pinned tab

    /// ⌘W on a pinned tab that browsed away unloads the session, keeps the row on its
    /// pinned address, and moves the selection to a neighbour. The session is loaded
    /// first: Close releases that runtime and its web view.
    func testClosingPinnedTabAfterBrowsingUnloadsKeepsRowAndMovesSelection() async throws {
        let library = FakeSpaceLibrary(storedProfiles: [BrowserProfile(id: personal, name: "Personal")])
        let pinnedBase = url("https://site.example.com/")
        let pinnedAway = url("https://site.example.com/elsewhere")
        let pinnedID = UUID()
        let neighbourID = UUID()
        let snapshot = try SessionSnapshot2(
            windows: [],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: personal),
                    tabs: [try Session2Tab(id: neighbourID, url: url("https://other.example.com/"))],
                    pinnedTabs: [try Session2PinnedTab(id: pinnedID, url: pinnedAway, pinnedURL: pinnedBase)],
                    selectedTabID: pinnedID,
                    splits: []
                ),
            ],
            essentials: []
        )
        let views = QuietWebViews()
        let catalog = makeQuietCatalog(library: library, views: views)
        try catalog.apply(snapshot, library: library)

        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let pinned = try XCTUnwrap(space.pinnedTabs.first)
        XCTAssertEqual(pinned.session.committedURL, pinnedAway)
        XCTAssertFalse(pinned.isLoaded)

        try catalog.activateTab(pinnedID)
        let loads = await waitForLoads(views, index: 0, count: 1)
        XCTAssertEqual(loads, [pinnedAway])
        XCTAssertTrue(pinned.isLoaded)
        XCTAssertNotNil(pinned.session.runtime)
        XCTAssertNotNil(pinned.session.webView)
        weak var releasedRuntime = pinned.session.runtime
        weak var releasedView = pinned.session.webView
        views.drop()
        XCTAssertNotNil(releasedRuntime)
        XCTAssertNotNil(releasedView)

        try catalog.closeTab(pinnedID)

        // The loaded runtime and its web view are gone; the row stays on the pinned address.
        XCTAssertNil(pinned.session.runtime)
        XCTAssertNil(pinned.session.webView)
        await nextMainTurn()
        XCTAssertNil(releasedRuntime)
        XCTAssertNil(releasedView)
        XCTAssertEqual(space.pinnedTabs.map(\.id), [pinnedID])
        XCTAssertTrue(try XCTUnwrap(catalog.profile(id: personal)).essentials.isEmpty)
        XCTAssertEqual(pinned.pinnedURL, pinnedBase)
        XCTAssertTrue(pinned.showsPinnedAddress)
        XCTAssertFalse(pinned.isLoaded)
        XCTAssertEqual(pinned.session.restoreURL, pinnedBase)
        // Selection moved to the neighbouring normal tab.
        XCTAssertEqual(space.selectedTabID, neighbourID)
        // The persisted form drops the browsed address and keeps the pinned one.
        let state = try XCTUnwrap(try assertValidSnapshot(catalog).spaces.first)
        XCTAssertEqual(state.pinnedTabs, [try Session2PinnedTab(id: pinnedID, url: nil, pinnedURL: pinnedBase)])
        XCTAssertTrue(try catalog.snapshot().essentials.isEmpty)
        XCTAssertEqual(state.selectedTabID, neighbourID)
    }

    /// Tile close clears its override without selecting another tile. Unpin restores a row.
    func testPinnedCloseChoosesANeighborAndUnpinInsertsAtTheTop() throws {
        let catalog = SpaceCatalog(library: personalLibrary())
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        let space = profile.defaultSpace
        let first = try catalog.newTab(in: space.key, url: url("https://a.example/one"))
        let second = try catalog.newTab(in: space.key, url: url("https://b.example/two"))
        let normal = try catalog.newTab(in: space.key, url: url("https://n.example/"))
        let window = try catalog.addWindow(showing: space.key)
        try catalog.addEssential(fromTab: first.id)
        try catalog.addEssential(fromTab: second.id)
        try catalog.selectEssential(first.id, for: window.id)
        try catalog.closeTab(first.id)
        XCTAssertNil(catalog.window(id: window.id)?.selectedEssentialID)
        XCTAssertEqual(space.selectedTabID, normal.id)
        XCTAssertEqual(profile.essentials.map(\.id), [first.id, second.id])
        XCTAssertTrue(first.showsPinnedAddress)
        try catalog.closeTab(normal.id)
        try catalog.selectEssential(second.id, for: window.id)
        try catalog.closeTab(second.id)
        XCTAssertNil(space.selectedTabID)
        XCTAssertNil(catalog.window(id: window.id)?.selectedEssentialID)
        XCTAssertTrue(second.showsPinnedAddress)
        XCTAssertEqual(try catalog.snapshot().essentials.first?.essentials.map(\.id), [first.id, second.id])
        let kept = try catalog.newTab(in: space.key, url: url("https://kept.example/"))
        try catalog.unpinTab(first.id)
        XCTAssertNil(first.pinnedURL)
        XCTAssertEqual(first.session.committedURL, url("https://a.example/one"))
        XCTAssertEqual(space.tabs.map(\.id), [first.id, kept.id])
        XCTAssertEqual(profile.essentials.map(\.id), [second.id])
    }

    /// A native "no selection" stays nil when a missing named space folds its own selection in.
    func testExplicitEmptySelectionSurvivesAFoldedSpace() throws {
        let library = FakeSpaceLibrary(storedProfiles: [BrowserProfile(id: personal, name: "Personal")])
        let catalog = SpaceCatalog(library: library)
        let pinID = UUID()
        let foldedID = UUID()
        let pinURL = url("https://only.example/pin")
        let foldedURL = url("https://folded.example/")
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: .default(profileID: personal))],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: personal),
                    tabs: [],
                    pinnedTabs: [try Session2PinnedTab(id: pinID, url: nil, pinnedURL: pinURL)],
                    selectedTabID: nil,
                    splits: []
                ),
                try Session2SpaceState(
                    space: .named(profileID: personal, groupID: UUID()),
                    tabs: [try Session2Tab(id: foldedID, url: foldedURL)],
                    pinnedTabs: [],
                    selectedTabID: foldedID,
                    splits: []
                ),
            ],
            essentials: []
        )
        try catalog.apply(snapshot, library: library)
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        XCTAssertEqual(space.pinnedTabs.map(\.id), [pinID])
        XCTAssertEqual(catalog.profile(id: personal)?.essentials.map(\.id), [])
        XCTAssertEqual(space.tabs.map(\.id), [foldedID])
        XCTAssertNil(space.selectedTabID)
    }

    /// A 1,100 KiB query is longer than 8 KiB. Favorite, pin, replace, and add-to-essentials refuse it.
    func testAddressLongerThanEightKibibytesIsRefusedBeforeMutation() throws {
        let library = FakeSpaceLibrary(storedProfiles: [BrowserProfile(id: personal, name: "Personal")])
        let catalog = SpaceCatalog(library: library)
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let query = String(repeating: "q", count: 1_100 * 1024)
        let huge = try XCTUnwrap(URL(string: "https://example.com/?q=\(query)"))
        XCTAssertGreaterThan(huge.absoluteString.utf8.count, SpaceCatalog.maximumAddressUTF8Bytes)
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        XCTAssertThrowsError(try catalog.addEssential(url: huge, toProfile: personal)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .addressTooLong)
        }
        XCTAssertTrue(profile.essentials.isEmpty)

        let loose = try catalog.newTab(in: space.key, url: huge)
        let tabIDs = space.tabs.map(\.id)
        XCTAssertThrowsError(try catalog.pinTab(loose.id)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .addressTooLong)
        }
        XCTAssertEqual(space.tabs.map(\.id), tabIDs)
        XCTAssertTrue(space.pinnedTabs.isEmpty)
        XCTAssertThrowsError(try catalog.addEssential(fromTab: loose.id)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .addressTooLong)
        }
        XCTAssertEqual(space.tabs.map(\.id), tabIDs)
        XCTAssertTrue(profile.essentials.isEmpty)

        let home = url("https://ok.example/home")
        let pinned = try catalog.newTab(in: space.key, url: home)
        try catalog.pinTab(pinned.id)
        pinned.session.replaceCommittedURL(huge)
        XCTAssertThrowsError(try catalog.replacePinnedAddress(pinned.id)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .addressTooLong)
        }
        XCTAssertEqual(pinned.pinnedURL, home)
        XCTAssertEqual(space.pinnedTabs.map(\.id), [pinned.id])
    }

    /// The encoded session is checked before the grid changes. A near-full file refuses another essential.
    func testEncodedSessionBudgetRefusesAnEssentialBeforeTheGridChanges() throws {
        let library = FakeSpaceLibrary(storedProfiles: [BrowserProfile(id: personal, name: "Personal")])
        let catalog = SpaceCatalog(library: library)
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let filler = urlOfByteCount(SpaceCatalog.maximumAddressUTF8Bytes)
        XCTAssertEqual(filler.absoluteString.utf8.count, SpaceCatalog.maximumAddressUTF8Bytes)
        while space.tabs.count < 200 {
            _ = try catalog.newTab(in: space.key, url: filler)
        }
        // An essential stores the address twice. Stop once the file still encodes but
        // has less room than that second copy, and never add a tab that would overflow.
        let essentialRoom = SpaceCatalog.maximumAddressUTF8Bytes + 4_096
        while space.tabs.count < SessionSnapshot2.maximumTabCount - 2 {
            let size: Int
            do {
                size = try catalog.snapshot().encodedData().count
            } catch let error as Session2Error where error == .oversize {
                break
            }
            if SessionSnapshot2.maximumEncodedBytes - size < essentialRoom { break }
            _ = try catalog.newTab(in: space.key, url: filler)
        }
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        let before = profile.essentials.map(\.id)
        let size = try catalog.snapshot().encodedData().count
        XCTAssertLessThan(size, SessionSnapshot2.maximumEncodedBytes)
        XCTAssertThrowsError(try catalog.addEssential(url: filler, toProfile: personal)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .sessionTooLarge)
        }
        XCTAssertEqual(profile.essentials.map(\.id), before)
    }

    /// Moving a tab onto a full grid throws before the grid or the space changes.
    /// Removing an essential puts it back at the top of the space as a normal tab.
    func testEssentialsCapRefusesATabAndRemoveReturnsItToTheSpace() throws {
        let library = FakeSpaceLibrary(storedProfiles: [BrowserProfile(id: personal, name: "Personal")])
        let catalog = SpaceCatalog(library: library)
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        for index in 0..<SessionSnapshot2.maximumEssentialsPerProfile {
            try catalog.addEssential(url: url("https://grid-\(index).example/"), toProfile: personal)
        }
        let extra = try catalog.newTab(in: space.key, url: url("https://extra.example/page"))
        let essentialIDs = try XCTUnwrap(catalog.profile(id: personal)).essentials.map(\.id)
        let tabIDs = space.tabs.map(\.id)
        XCTAssertThrowsError(try catalog.addEssential(fromTab: extra.id)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyEssentials)
        }
        XCTAssertEqual(catalog.profile(id: personal)?.essentials.map(\.id), essentialIDs)
        XCTAssertEqual(space.tabs.map(\.id), tabIDs)

        let open = SpaceCatalog(library: library)
        let openSpace = try XCTUnwrap(open.profile(id: personal)?.defaultSpace)
        let kept = try open.newTab(in: openSpace.key, url: url("https://kept.example/"))
        let address = url("https://moved.example/page")
        let moving = try open.newTab(in: openSpace.key, url: address)
        let essential = try open.addEssential(fromTab: moving.id)
        XCTAssertEqual(essential.pinnedURL, address)
        XCTAssertEqual(openSpace.tabs.map(\.id), [kept.id])
        XCTAssertEqual(openSpace.selectedTabID, kept.id)
        try open.returnEssential(essential.id, to: openSpace.key)
        XCTAssertEqual(openSpace.tabs.map(\.id), [essential.id, kept.id])
        XCTAssertNil(essential.pinnedURL)
        XCTAssertEqual(essential.session.committedURL, address)
        XCTAssertTrue(try XCTUnwrap(open.profile(id: personal)).essentials.isEmpty)

        let home = url("https://unloaded.example/home")
        let unloaded = try open.addEssential(url: home, toProfile: personal)
        unloaded.unloadToPinnedAddress()
        XCTAssertNil(unloaded.session.committedURL)
        try open.returnEssential(unloaded.id, to: openSpace.key)
        XCTAssertEqual(openSpace.tabs.first?.id, unloaded.id)
        XCTAssertNil(unloaded.pinnedURL)
        XCTAssertEqual(unloaded.session.committedURL, home)
    }

    // MARK: Caps

    /// A profile's 49th pinned tile is refused with `tooManyEssentials` and the grid is unchanged.
    func testFortyNinthPinnedTileIsRefused() throws {
        let library = FakeSpaceLibrary(storedProfiles: [BrowserProfile(id: personal, name: "Personal")])
        let catalog = SpaceCatalog(library: library)
        for index in 0..<SessionSnapshot2.maximumEssentialsPerProfile {
            try catalog.addEssential(url: url("https://essential-\(index).example.com/"), toProfile: personal)
        }
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        XCTAssertEqual(profile.essentials.count, SessionSnapshot2.maximumEssentialsPerProfile)

        XCTAssertThrowsError(try catalog.addEssential(url: url("https://essential-49.example.com/"), toProfile: personal)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyEssentials)
        }
        XCTAssertEqual(profile.essentials.count, SessionSnapshot2.maximumEssentialsPerProfile)
    }

    /// The 256-tab cap spans every space plus every essential: with 208 tabs and 48
    /// essentials open, the next tab is refused with `tooManyTabs`.
    func testGlobalTabCapCountsEssentials() throws {
        let library = FakeSpaceLibrary(storedProfiles: [BrowserProfile(id: personal, name: "Personal")])
        let catalog = SpaceCatalog(library: library)
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let normalAllowance = SessionSnapshot2.maximumTabCount - SessionSnapshot2.maximumEssentialsPerProfile
        for _ in 0..<normalAllowance {
            try catalog.newTab(in: space.key)
        }
        for index in 0..<SessionSnapshot2.maximumEssentialsPerProfile {
            try catalog.addEssential(url: url("https://cap-\(index).example.com/"), toProfile: personal)
        }
        XCTAssertEqual(space.tabs.count, normalAllowance)

        XCTAssertThrowsError(try catalog.newTab(in: space.key)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyTabs)
        }
        XCTAssertEqual(space.tabs.count, normalAllowance)
    }

    // MARK: Cross-profile move

    /// Moving a loaded tab across profiles closes the old session, releases its web view,
    /// and reloads the same address in the destination profile's data store.
    func testCrossProfileMoveRecreatesSessionInNewProfileContext() async throws {
        let work = UUID()
        createdStores.append(work)
        let library = FakeSpaceLibrary(storedProfiles: [
            BrowserProfile(id: personal, name: "Personal"),
            BrowserProfile(id: work, name: "Work"),
        ])
        let views = QuietWebViews()
        let catalog = makeQuietCatalog(library: library, views: views)
        heldCatalogs.append(catalog)
        let source = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let destination = try XCTUnwrap(catalog.profile(id: work)?.defaultSpace)
        let address = url("https://moved.example.com/page")
        let tab = try catalog.newTab(in: source.key, url: address)
        let oldSession = tab.session
        let tabID = tab.id

        try catalog.activateTab(tabID)
        let firstLoads = await waitForLoads(views, index: 0, count: 1)
        XCTAssertEqual(firstLoads, [address])
        let sourceStore = views.made[0].configuration.websiteDataStore
        XCTAssertTrue(sourceStore === catalog.profile(id: personal)?.context.websiteDataStore)
        // G3 must discard the source profile's opaque history during a cross-profile move.
        oldSession.installInteractionState(SessionInteractionState(
            data: Data("source profile history".utf8), url: address, profileID: personal, touched: Date()
        ))
        XCTAssertNotNil(oldSession.captureInteractionState())
        weak var releasedRuntime = oldSession.runtime
        weak var releasedView = oldSession.webView
        views.drop()
        XCTAssertNotNil(releasedView)

        try catalog.moveTab(tabID, to: destination.key)

        XCTAssertTrue(source.tabs.isEmpty)
        XCTAssertNil(source.selectedTabID)
        XCTAssertNil(oldSession.runtime)
        XCTAssertNil(oldSession.webView)
        await nextMainTurn()
        XCTAssertNil(releasedRuntime)
        XCTAssertNil(releasedView)
        // The old session is permanently closed: activation creates nothing.
        oldSession.activate()
        XCTAssertNil(oldSession.runtime)

        let moved = try XCTUnwrap(destination.tabs.first)
        XCTAssertNil(oldSession.captureInteractionState())
        XCTAssertNil(moved.session.captureInteractionState())
        XCTAssertEqual(destination.tabs.count, 1)
        XCTAssertEqual(destination.selectedTabID, tabID)
        XCTAssertEqual(moved.id, tabID)
        XCTAssertFalse(moved === tab)
        XCTAssertFalse(moved.session === oldSession)
        // Armed for exactly one reload of its address in the new context.
        XCTAssertFalse(moved.isLoaded)
        XCTAssertEqual(moved.session.restoreURL, address)
        XCTAssertEqual(moved.session.committedURL, address)
        let workProfile = try XCTUnwrap(catalog.profile(id: work))
        XCTAssertTrue(moved.session.browsingContext === workProfile.context)
        XCTAssertTrue(moved.session.browsingContext.websiteDataStore === workProfile.context.websiteDataStore)
        XCTAssertFalse(moved.session.browsingContext.websiteDataStore === ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID))

        // The destination was empty: the moved tab is selected, so the snapshot is valid.
        let snapshot = try assertValidSnapshot(catalog)
        XCTAssertEqual(snapshot.spaces.map(\.space), [.default(profileID: work)])
        XCTAssertEqual(snapshot.spaces[0].selectedTabID, tabID)
        XCTAssertEqual(snapshot.spaces[0].tabs.map(\.url), [address])

        try catalog.activateTab(tabID)
        let reloaded = await waitForLoads(views, index: 0, count: 1)
        XCTAssertEqual(reloaded, [address])
        let destinationStore = views.made[0].configuration.websiteDataStore
        XCTAssertTrue(destinationStore === workProfile.context.websiteDataStore)
        XCTAssertFalse(destinationStore === sourceStore)
        let afterReload = try assertValidSnapshot(catalog)
        XCTAssertEqual(afterReload, snapshot)
    }

    // MARK: Review regressions

    /// A private tab stays private and a normal tab stays normal. The move is refused
    /// before either row is removed, and the private URL never enters the snapshot.
    func testMovesAcrossBrowsingModesAreRejected() throws {
        let catalog = SpaceCatalog(library: personalLibrary())
        let normalSpace = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let normalTab = try catalog.newTab(in: normalSpace.key, url: url("https://kept.example/"))
        let privateSpace = catalog.makePrivateSpace()
        _ = try catalog.addWindow(showing: privateSpace.key)
        let privateTab = try catalog.newTab(in: privateSpace.key, url: url("https://private-only.example/secret"))

        XCTAssertThrowsError(try catalog.moveTab(privateTab.id, to: normalSpace.key)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .cannotMoveAcrossBrowsingModes)
        }
        XCTAssertThrowsError(try catalog.moveTab(normalTab.id, to: privateSpace.key)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .cannotMoveAcrossBrowsingModes)
        }

        XCTAssertEqual(normalSpace.tabs.map(\.id), [normalTab.id])
        XCTAssertEqual(normalSpace.selectedTabID, normalTab.id)
        XCTAssertEqual(privateSpace.tabs.map(\.id), [privateTab.id])
        XCTAssertEqual(privateSpace.selectedTabID, privateTab.id)

        let snapshot = try assertValidSnapshot(catalog)
        XCTAssertEqual(snapshot.spaces.map(\.space), [.default(profileID: personal)])
        XCTAssertEqual(snapshot.spaces[0].tabs.map(\.id), [normalTab.id])
        XCTAssertFalse(try encoded(snapshot).contains("private-only.example"))
    }

    /// An empty destination has no selection to keep, so the moved tab becomes it.
    /// A destination that already has a selection keeps it.
    func testMovingIntoAnEmptySpaceSelectsTheMovedTab() throws {
        let emptyID = UUID()
        let occupiedID = UUID()
        let catalog = SpaceCatalog(library: personalLibrary(groups: [
            BrowserTabGroup(id: emptyID, profileID: personal, name: "Empty"),
            BrowserTabGroup(id: occupiedID, profileID: personal, name: "Occupied"),
        ]))
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        let source = profile.defaultSpace
        let empty = try XCTUnwrap(profile.namedSpaces.first { $0.key == .persisted(.named(profileID: personal, groupID: emptyID)) })
        let occupied = try XCTUnwrap(profile.namedSpaces.first { $0.key == .persisted(.named(profileID: personal, groupID: occupiedID)) })

        let moving = try catalog.newTab(in: source.key, url: url("https://moving.example/"))
        let staying = try catalog.newTab(in: source.key, url: url("https://staying.example/"))
        try catalog.selectTab(moving.id, in: source.key)
        let anchor = try catalog.newTab(in: occupied.key, url: url("https://anchor.example/"))
        XCTAssertNil(empty.selectedTabID)

        try catalog.moveTab(moving.id, to: empty.key)

        XCTAssertEqual(empty.tabs.map(\.id), [moving.id])
        XCTAssertEqual(empty.selectedTabID, moving.id)
        XCTAssertEqual(source.tabs.map(\.id), [staying.id])
        XCTAssertEqual(source.selectedTabID, staying.id)

        try catalog.moveTab(staying.id, to: occupied.key)

        XCTAssertEqual(occupied.tabs.map(\.id), [anchor.id, staying.id])
        XCTAssertEqual(occupied.selectedTabID, anchor.id)
        XCTAssertTrue(source.isEmpty)
        XCTAssertNil(source.selectedTabID)

        let snapshot = try assertValidSnapshot(catalog)
        let emptyState = try XCTUnwrap(snapshot.spaces.first { $0.space == .named(profileID: personal, groupID: emptyID) })
        XCTAssertEqual(emptyState.selectedTabID, moving.id)
        XCTAssertEqual(emptyState.tabs.map(\.id), [moving.id])
        let occupiedState = try XCTUnwrap(snapshot.spaces.first { $0.space == .named(profileID: personal, groupID: occupiedID) })
        XCTAssertEqual(occupiedState.selectedTabID, anchor.id)
        XCTAssertEqual(occupiedState.tabs.map(\.id), [anchor.id, staying.id])
        XCTAssertFalse(snapshot.spaces.contains { $0.space == .default(profileID: personal) })
    }

    /// Profile tiles cannot be moved to another space; unpin first, then move the row.
    func testMovingASelectedPinLeavesAValidSourceSelection() throws {
        let destinationID = UUID()
        let catalog = SpaceCatalog(library: personalLibrary(groups: [
            BrowserTabGroup(id: destinationID, profileID: personal, name: "Destination"),
        ]))
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        let source = profile.defaultSpace
        let destination = try XCTUnwrap(profile.namedSpaces.first)
        let pin = try catalog.newTab(in: source.key, url: url("https://pin.example/"))
        try catalog.addEssential(fromTab: pin.id)
        XCTAssertThrowsError(try catalog.moveTab(pin.id, to: destination.key))
        XCTAssertEqual(profile.essentials.map(\.id), [pin.id])
        try catalog.unpinTab(pin.id)
        try catalog.moveTab(pin.id, to: destination.key)
        XCTAssertTrue(source.isEmpty)
        XCTAssertNil(source.selectedTabID)
        XCTAssertEqual(destination.tabs.map(\.id), [pin.id])
        XCTAssertEqual(destination.selectedTabID, pin.id)
        XCTAssertTrue(try assertValidSnapshot(catalog).essentials.isEmpty)
    }

    /// The 33rd persisted window is refused, whether it is a new window or a private
    /// window newly pointed at a persisted space. Private windows themselves do not count.
    func testPersistedWindowCapRejectsAnotherWindow() throws {
        let groups = (0..<SessionSnapshot2.maximumWindowCount).map { index in
            BrowserTabGroup(id: UUID(), profileID: personal, name: "Space \(index)")
        }
        let catalog = SpaceCatalog(library: personalLibrary(groups: groups))
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        var windowIDs: [UUID] = [try catalog.addWindow(showing: profile.defaultSpace.key).id]
        for space in profile.namedSpaces.dropLast() {
            windowIDs.append(try catalog.addWindow(showing: space.key).id)
        }
        XCTAssertEqual(windowIDs.count, SessionSnapshot2.maximumWindowCount)

        let overflow = try XCTUnwrap(profile.namedSpaces.last)
        XCTAssertThrowsError(try catalog.addWindow(showing: overflow.key)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyWindows)
        }

        let privateSpace = catalog.makePrivateSpace()
        let privateWindow = try catalog.addWindow(showing: privateSpace.key)
        XCTAssertThrowsError(try catalog.show(space: overflow.key, in: privateWindow.id)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyWindows)
        }
        XCTAssertEqual(catalog.window(id: privateWindow.id)?.space, privateSpace.key)

        let snapshot = try assertValidSnapshot(catalog)
        XCTAssertEqual(snapshot.windows.count, SessionSnapshot2.maximumWindowCount)
        XCTAssertEqual(Set(snapshot.windows.map(\.id)), Set(windowIDs))
        XCTAssertFalse(snapshot.windows.contains { $0.id == privateWindow.id })
    }

    /// A window id equal to a tab, pin, essential, split, or named space is rejected.
    /// The same check holds when a private window that survived restore is pointed at a
    /// normal space whose restored tab already uses that id. `snapshot()` stays valid.
    func testWindowIDEqualToATabOrNamedGroupIsRejected() throws {
        let groupID = UUID()
        let library = personalLibrary(groups: [
            BrowserTabGroup(id: groupID, profileID: personal, name: "News"),
        ])
        let catalog = SpaceCatalog(library: library)
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        let normalSpace = profile.defaultSpace
        let namedSpace = profile.namedSpaces[0].key
        let tab = try catalog.newTab(in: normalSpace.key, url: url("https://tab.example/"))
        let pin = try catalog.newTab(in: normalSpace.key, url: url("https://pin.example/"))
        try catalog.pinTab(pin.id)
        let essential = try catalog.addEssential(url: url("https://mail.example/"), toProfile: personal)
        let privateSpace = catalog.makePrivateSpace()
        let privateTab = try catalog.newTab(in: privateSpace.key, url: url("https://private-id.example/"))
        let before = try assertValidSnapshot(catalog)

        XCTAssertThrowsError(try catalog.addWindow(id: tab.id, showing: namedSpace)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .duplicateIdentifier)
        }
        XCTAssertThrowsError(try catalog.addWindow(id: pin.id, showing: namedSpace)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .duplicateIdentifier)
        }
        XCTAssertThrowsError(try catalog.addWindow(id: essential.id, showing: namedSpace)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .duplicateIdentifier)
        }
        XCTAssertThrowsError(try catalog.addWindow(id: privateTab.id, showing: privateSpace.key)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .duplicateIdentifier)
        }
        // The group is not referenced by a window or a space state yet. Its id is still reserved.
        XCTAssertThrowsError(try catalog.addWindow(id: groupID, showing: normalSpace.key)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .duplicateIdentifier)
        }
        XCTAssertNil(catalog.window(id: tab.id))
        XCTAssertNil(catalog.window(id: groupID))
        XCTAssertTrue(catalog.windows.isEmpty)
        XCTAssertEqual(try assertValidSnapshot(catalog), before)

        let privateWindow = try catalog.addWindow(showing: privateSpace.key)
        let splitID = UUID()
        let otherTab = UUID()
        let collided = try SessionSnapshot2(
            windows: [],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: personal),
                    tabs: [
                        try Session2Tab(id: privateWindow.id, url: url("https://restored.example/")),
                        try Session2Tab(id: otherTab, url: url("https://other.example/")),
                    ],
                    pinnedTabs: [],
                    selectedTabID: privateWindow.id,
                    splits: [
                        try Session2Split(
                            id: splitID,
                            tabIDs: [privateWindow.id, otherTab],
                            layout: .sideBySide,
                            fractions: [0.5, 0.5]
                        ),
                    ]
                ),
            ],
            essentials: []
        )
        try catalog.apply(collided, library: library)

        XCTAssertThrowsError(try catalog.addWindow(id: splitID, showing: namedSpace)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .duplicateIdentifier)
        }
        XCTAssertThrowsError(
            try catalog.show(space: .persisted(.default(profileID: personal)), in: privateWindow.id)
        ) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .duplicateIdentifier)
        }
        XCTAssertEqual(catalog.window(id: privateWindow.id)?.space, privateSpace.key)
        XCTAssertNotNil(catalog.space(privateSpace.key))
        XCTAssertNil(catalog.window(id: splitID))

        let after = try assertValidSnapshot(catalog)
        XCTAssertTrue(after.windows.isEmpty)
        XCTAssertEqual(after.spaces[0].tabs.map(\.id), [privateWindow.id, otherTab])
        XCTAssertEqual(after.spaces[0].splits.map(\.id), [splitID])
    }

    /// After Close or reset, activation, unpinning, and a cross-profile move all resume
    /// the pinned address. The address the tab had browsed to is gone until a new
    /// navigation commits.
    func testPinnedResetSurvivesActivationUnpinningAndCrossProfileMove() throws {
        let pinned = url("https://pinned-home.example/")
        let away = url("https://navigated-away.example/page")
        let later = url("https://later.example/done")

        let activated = try navigatedPin(pinned: pinned, away: away, neighbour: true)
        let activatedTab = try XCTUnwrap(activated.catalog.profile(id: personal)?.defaultSpace.pinnedTabs.first { $0.id == activated.pinID })
        try activated.catalog.closeTab(activated.pinID)
        try activated.catalog.activateTab(activated.pinID)
        XCTAssertTrue(activatedTab.isLoaded)
        XCTAssertNil(activatedTab.session.committedURL)
        XCTAssertEqual(activatedTab.session.restoreURL, pinned)
        XCTAssertTrue(activatedTab.showsPinnedAddress)
        let activatedSnapshot = try assertValidSnapshot(activated.catalog)
        XCTAssertEqual(activatedSnapshot.spaces[0].pinnedTabs[0].url, pinned)
        XCTAssertEqual(activatedSnapshot.spaces[0].pinnedTabs[0].pinnedURL, pinned)
        XCTAssertFalse(try encoded(activatedSnapshot).contains("navigated-away.example"))

        let webView = try XCTUnwrap(activated.views.made.first)
        webView.scriptedURL = later
        activatedTab.session.noteCommitted()
        XCTAssertFalse(activatedTab.showsPinnedAddress)
        XCTAssertEqual(activatedTab.session.committedURL, later)
        let committed = try assertValidSnapshot(activated.catalog)
        XCTAssertEqual(committed.spaces[0].pinnedTabs[0].url, later)

        let unpinned = try navigatedPin(pinned: pinned, away: away, neighbour: false)
        let unpinnedTab = try XCTUnwrap(unpinned.catalog.profile(id: personal)?.defaultSpace.pinnedTabs.first)
        // G3 pinned reset discards the old back/forward list as well as its current URL.
        unpinnedTab.session.installInteractionState(SessionInteractionState(
            data: Data("browsed-away history".utf8), url: away, profileID: personal, touched: Date()
        ))
        XCTAssertNotNil(unpinnedTab.session.captureInteractionState())
        try unpinned.catalog.resetPinnedTab(unpinned.pinID)
        XCTAssertNil(unpinnedTab.session.captureInteractionState())
        try unpinned.catalog.unpinTab(unpinned.pinID)
        XCTAssertNil(unpinnedTab.pinnedURL)
        XCTAssertEqual(unpinnedTab.session.committedURL, pinned)
        XCTAssertEqual(unpinnedTab.session.restoreURL, pinned)
        let unpinnedSnapshot = try assertValidSnapshot(unpinned.catalog)
        XCTAssertTrue(unpinnedSnapshot.spaces[0].pinnedTabs.isEmpty)
        XCTAssertEqual(unpinnedSnapshot.spaces[0].tabs.map(\.url), [pinned])
        XCTAssertFalse(try encoded(unpinnedSnapshot).contains("navigated-away.example"))

        let work = UUID()
        createdStores.append(work)
        let moved = try navigatedPin(
            pinned: pinned,
            away: away,
            neighbour: false,
            profiles: [
                BrowserProfile(id: personal, name: "Personal"),
                BrowserProfile(id: work, name: "Work"),
            ]
        )
        try moved.catalog.resetPinnedTab(moved.pinID)
        let workSpace = try XCTUnwrap(moved.catalog.profile(id: work)?.defaultSpace)
        try moved.catalog.unpinTab(moved.pinID)
        try moved.catalog.moveTab(moved.pinID, to: workSpace.key)
        let movedTab = try XCTUnwrap(workSpace.tabs.first)
        XCTAssertEqual(movedTab.id, moved.pinID)
        XCTAssertFalse(movedTab.showsPinnedAddress)
        XCTAssertEqual(movedTab.session.committedURL, pinned)
        XCTAssertEqual(movedTab.session.restoreURL, pinned)
        XCTAssertTrue(movedTab.session.browsingContext === moved.catalog.profile(id: work)?.context)
        let movedSnapshot = try assertValidSnapshot(moved.catalog)
        XCTAssertEqual(movedSnapshot.spaces.map(\.space), [.default(profileID: work)])
        XCTAssertEqual(movedSnapshot.spaces[0].selectedTabID, moved.pinID)
        XCTAssertEqual(movedSnapshot.spaces[0].tabs[0].url, pinned)
        XCTAssertTrue(movedSnapshot.essentials.isEmpty)
        XCTAssertFalse(try encoded(movedSnapshot).contains("navigated-away.example"))
    }

    /// New Tab ends the essential override of windows showing that space, and leaves
    /// a window on another space alone.
    func testNewTabClearsEssentialOverridesForThatSpace() throws {
        let otherID = UUID()
        let catalog = SpaceCatalog(library: personalLibrary(groups: [
            BrowserTabGroup(id: otherID, profileID: personal, name: "Other"),
        ]))
        let profile = try XCTUnwrap(catalog.profile(id: personal))
        let essential = try catalog.addEssential(url: url("https://mail.example/"), toProfile: personal)
        let main = try catalog.addWindow(showing: profile.defaultSpace.key)
        let other = try catalog.addWindow(showing: profile.namedSpaces[0].key)
        try catalog.selectEssential(essential.id, for: main.id)
        try catalog.selectEssential(essential.id, for: other.id)

        let created = try catalog.newTab(in: profile.defaultSpace.key, url: url("https://fresh.example/"))

        XCTAssertNil(catalog.window(id: main.id)?.selectedEssentialID)
        XCTAssertEqual(catalog.window(id: other.id)?.selectedEssentialID, essential.id)
        XCTAssertEqual(profile.defaultSpace.selectedTabID, created.id)

        let snapshot = try assertValidSnapshot(catalog)
        XCTAssertNil(snapshot.windows.first { $0.id == main.id }?.selectedEssentialID)
        XCTAssertEqual(snapshot.windows.first { $0.id == other.id }?.selectedEssentialID, essential.id)
        XCTAssertEqual(snapshot.spaces[0].selectedTabID, created.id)
    }

    /// Closing a pin takes it out of its split. Two panes dissolve; three shrink to the
    /// panes that remain, and the unloaded pin stays in the space.
    func testClosingAPinRemovesItFromItsSplit() throws {
        let pinned = url("https://pinned-home.example/")
        let away = url("https://navigated-away.example/page")
        let pinID = UUID()
        let normalID = UUID()
        let catalog = SpaceCatalog(library: personalLibrary())
        try catalog.apply(try spaceSnapshot(
            pinID: pinID,
            pinned: pinned,
            away: away,
            normals: [(normalID, url("https://normal.example/"))],
            split: [pinID, normalID],
            fractions: [0.5, 0.5]
        ), library: personalLibrary())
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)

        try catalog.closeTab(pinID)

        XCTAssertTrue(space.splits.isEmpty)
        XCTAssertEqual(space.pinnedTabs.map(\.id), [pinID])
        XCTAssertTrue(try XCTUnwrap(space.pinnedTabs.first).showsPinnedAddress)
        XCTAssertEqual(space.selectedTabID, normalID)
        let dissolved = try assertValidSnapshot(catalog)
        XCTAssertTrue(dissolved.spaces[0].splits.isEmpty)
        XCTAssertEqual(dissolved.spaces[0].selectedTabID, normalID)
        XCTAssertEqual(dissolved.spaces[0].pinnedTabs, [try Session2PinnedTab(id: pinID, url: nil, pinnedURL: pinned)])

        let widePin = UUID()
        let left = UUID()
        let right = UUID()
        let wideLibrary = personalLibrary()
        let wide = SpaceCatalog(library: wideLibrary)
        try wide.apply(try spaceSnapshot(
            pinID: widePin,
            pinned: pinned,
            away: away,
            normals: [(left, url("https://left.example/")), (right, url("https://right.example/"))],
            split: [widePin, left, right],
            fractions: [0.5, 0.25, 0.25]
        ), library: wideLibrary)
        let wideSpace = try XCTUnwrap(wide.profile(id: personal)?.defaultSpace)

        try wide.closeTab(widePin)

        XCTAssertEqual(wideSpace.splits.map(\.tabIDs), [[left, right]])
        XCTAssertEqual(wideSpace.pinnedTabs.map(\.id), [widePin])
        XCTAssertEqual(wideSpace.selectedTabID, left)
        let shrunk = try assertValidSnapshot(wide)
        XCTAssertEqual(shrunk.spaces[0].splits.map(\.tabIDs), [[left, right]])
        let fractions = try XCTUnwrap(shrunk.spaces[0].splits.first?.fractions)
        XCTAssertEqual(fractions[0], 0.5, accuracy: 1e-9)
        XCTAssertEqual(fractions[1], 0.5, accuracy: 1e-9)
        XCTAssertFalse(shrunk.spaces[0].splits[0].tabIDs.contains(widePin))
    }

    // MARK: Splits

    /// The split flow end to end: split three tabs, change the layout, resize, close a
    /// pane (the split shrinks, ratios kept), move a pane out (the split dissolves), split
    /// again, and unsplit, which keeps the active pane's tab selected. The live split
    /// survives a schema-2 snapshot encode/decode and a fresh catalog restores it intact.
    func testSplitLifecycleFlow() throws {
        let workGroup = BrowserTabGroup(id: UUID(), profileID: personal, name: "Work")
        let library = personalLibrary(groups: [workGroup])
        let catalog = SpaceCatalog(library: library)
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let work = try XCTUnwrap(catalog.space(.persisted(.named(profileID: personal, groupID: workGroup.id))))
        let a = try catalog.newTab(in: space.key, url: url("https://a.example/"))
        let b = try catalog.newTab(in: space.key, url: url("https://b.example/"))
        let c = try catalog.newTab(in: space.key, url: url("https://c.example/"))
        let d = try catalog.newTab(in: space.key, url: url("https://d.example/"))

        // 1. Split three tabs: equal fractions, selection unmoved (still on the newest tab).
        let split = try catalog.split(tabs: [a.id, b.id, c.id], layout: .grid)
        XCTAssertEqual(space.splits.map(\.id), [split.id])
        for fraction in split.fractions { XCTAssertEqual(fraction, 1.0 / 3.0, accuracy: 1e-9) }
        XCTAssertEqual(space.selectedTabID, d.id)

        // 2. Change the layout; 3. resize the divider after pane 0: panes 1:2 keep 1:1.
        try catalog.setLayout(.sideBySide, of: split.id)
        try catalog.resize(splitID: split.id, divider: .panes(after: 0), to: 0.5)
        let resized = try XCTUnwrap(space.splits.first)
        XCTAssertEqual(resized.layout, .sideBySide)
        XCTAssertEqual(resized.fractions[0], 0.5, accuracy: 1e-9)
        XCTAssertEqual(resized.fractions[1], 0.25, accuracy: 1e-9)
        XCTAssertEqual(resized.fractions[2], 0.25, accuracy: 1e-9)

        // The resized split round-trips through a schema-2 snapshot: encode/decode are
        // equal, and a fresh catalog applies it back to the same splits and fractions.
        let midFlow = try assertValidSnapshot(catalog)
        let restored = SpaceCatalog(library: library)
        try restored.apply(midFlow, library: library)
        XCTAssertEqual(try restored.snapshot(), midFlow)

        // 4. Close one pane: the split shrinks to the two survivors with their ratio kept.
        try catalog.closeTab(c.id)
        let shrunk = try XCTUnwrap(space.splits.first)
        XCTAssertEqual(shrunk.tabIDs, [a.id, b.id])
        XCTAssertEqual(shrunk.fractions[0], 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(shrunk.fractions[1], 1.0 / 3.0, accuracy: 1e-9)

        // 5. Move a pane to another space: a one-pane split dissolves, and the remaining
        // tab stays an ordinary tab of its space.
        try catalog.moveTab(b.id, to: work.key)
        XCTAssertTrue(space.splits.isEmpty)
        XCTAssertEqual(space.tabs.map(\.id), [a.id, d.id])
        XCTAssertEqual(work.tabs.map(\.id), [b.id])

        // 6–7. Split again and unsplit: the tabs become ordinary tabs in the same space,
        // and the active pane's tab stays selected.
        let again = try catalog.split(tabs: [a.id, d.id], layout: .sideBySide)
        try catalog.selectTab(a.id, in: space.key)
        XCTAssertEqual(try catalog.activePane(in: again.id), a.id)
        try catalog.unsplit(splitID: again.id)
        XCTAssertTrue(space.splits.isEmpty)
        XCTAssertEqual(space.selectedTabID, a.id)
        XCTAssertEqual(space.tabs.map(\.id), [a.id, d.id])

        // 8. The end state still captures: encode and decode equal.
        let final = try assertValidSnapshot(catalog)
        XCTAssertEqual(final.spaces.first?.selectedTabID, a.id)
        XCTAssertTrue(final.spaces.allSatisfy { $0.splits.isEmpty })
    }

    /// Splitting rules: two to four distinct tabs of one space, none already split, and
    /// never an essential. A refusal stores nothing. The pure membership math caps a
    /// growing split at four panes and dissolves one that drops to a single pane.
    func testSplitRules() throws {
        let workGroup = BrowserTabGroup(id: UUID(), profileID: personal, name: "Work")
        let catalog = SpaceCatalog(library: personalLibrary(groups: [workGroup]))
        let space = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let work = try XCTUnwrap(catalog.space(.persisted(.named(profileID: personal, groupID: workGroup.id))))
        let a = try catalog.newTab(in: space.key, url: url("https://a.example/"))
        let b = try catalog.newTab(in: space.key, url: url("https://b.example/"))
        let c = try catalog.newTab(in: space.key, url: url("https://c.example/"))
        let d = try catalog.newTab(in: space.key, url: url("https://d.example/"))
        let e = try catalog.newTab(in: space.key, url: url("https://e.example/"))
        let outsider = try catalog.newTab(in: work.key, url: url("https://outsider.example/"))
        let essential = try catalog.addEssential(url: url("https://mail.example/"), toProfile: personal)

        // Too few and too many tabs.
        XCTAssertThrowsError(try catalog.split(tabs: [a.id], layout: .grid)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .invalidSplitTabCount)
        }
        XCTAssertThrowsError(try catalog.split(tabs: [a.id, b.id, c.id, d.id, e.id], layout: .grid)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .invalidSplitTabCount)
        }
        // A tab twice, an unknown tab, and tabs from two spaces (an essential is in none).
        XCTAssertThrowsError(try catalog.split(tabs: [a.id, a.id], layout: .grid)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .duplicateIdentifier)
        }
        XCTAssertThrowsError(try catalog.split(tabs: [d.id, UUID()], layout: .grid)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .tabNotFound)
        }
        XCTAssertThrowsError(try catalog.split(tabs: [d.id, outsider.id], layout: .grid)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .cannotSplitAcrossSpaces)
        }
        XCTAssertThrowsError(try catalog.split(tabs: [essential.id, d.id], layout: .grid)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .cannotSplitAcrossSpaces)
        }
        XCTAssertTrue(space.splits.isEmpty)

        // The layout command with one selected tab pairs it with the next row; from the
        // last row it wraps to the first.
        let paired = try catalog.splitWithNext(tab: e.id, layout: .grid)
        XCTAssertEqual(paired.tabIDs, [e.id, a.id])

        // A tab can't be in two splits.
        let second = try catalog.split(tabs: [b.id, c.id], layout: .grid)
        XCTAssertThrowsError(try catalog.split(tabs: [a.id, d.id], layout: .grid)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .tabAlreadyInSplit)
        }
        XCTAssertEqual(space.splits.map(\.id), [paired.id, second.id])
        let stored = try assertValidSnapshot(catalog)
        XCTAssertEqual(stored.spaces.first?.splits.count, 2)

        // Menu filtering cannot exercise these invalid catalog calls: cross-split
        // swaps and a fifth pane must refuse without changing either group.
        XCTAssertFalse(catalog.canSwap(tab: a.id, with: b.id, inSplit: paired.id))
        XCTAssertThrowsError(try catalog.swap(tab: a.id, with: b.id, inSplit: paired.id))
        XCTAssertEqual(space.splits, [paired, second])
        try catalog.unsplit(splitID: second.id)
        try catalog.add(tab: b.id, toSplit: paired.id)
        try catalog.add(tab: c.id, toSplit: paired.id)
        let full = space.splits
        XCTAssertFalse(catalog.canAdd(tab: d.id, toSplit: paired.id))
        XCTAssertThrowsError(try catalog.add(tab: d.id, toSplit: paired.id)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .invalidSplitTabCount)
        }
        XCTAssertEqual(space.splits, full)
        _ = try assertValidSnapshot(catalog)

        // The pure membership math: adding stops at four panes, removing a non-member is
        // a no-op, and removing down to one pane dissolves.
        let withThree = try XCTUnwrap(second.adding(tab: d.id))
        let withFour = try XCTUnwrap(withThree.adding(tab: e.id))
        XCTAssertEqual(withFour.tabIDs, [b.id, c.id, d.id, e.id])
        XCTAssertNil(withFour.adding(tab: outsider.id))
        let withoutD = try XCTUnwrap(withFour.removing(tab: d.id))
        let shrunk = try XCTUnwrap(withoutD.removing(tab: e.id))
        XCTAssertEqual(shrunk.tabIDs, [b.id, c.id])
        XCTAssertEqual(shrunk.removing(tab: outsider.id)?.tabIDs, [b.id, c.id])
        XCTAssertNil(shrunk.removing(tab: b.id))

        // The encoding budget is preflighted: a split that would push the session over
        // the 2 MiB schema limit is refused before anything is stored. Pack the default
        // space until the probe split's own JSON no longer fits — 20 bytes short.
        let packed = SpaceCatalog(library: personalLibrary())
        let packedSpace = try XCTUnwrap(packed.profile(id: personal)?.defaultSpace)
        let filler = urlOfByteCount(SpaceCatalog.maximumAddressUTF8Bytes)
        while packedSpace.tabs.count < SessionSnapshot2.maximumTabCount {
            let size: Int
            do {
                size = try packed.snapshot().encodedData().count
            } catch let error as Session2Error where error == .oversize {
                break
            }
            if SessionSnapshot2.maximumEncodedBytes - size < 9_000 { break }
            _ = try packed.newTab(in: packedSpace.key, url: filler)
        }
        let firstTwo = Array(packedSpace.tabs.prefix(2)).map(\.id)
        let probe = try Session2Split(id: UUID(), tabIDs: firstTwo, layout: .grid, fractions: [0.5, 0.5])
        let probeCost = try JSONEncoder().encode(probe).count
        // One tab's per-entry JSON overhead (every byte but the URL's), measured in place.
        let beforeMeasure = try packed.snapshot().encodedData().count
        _ = try packed.newTab(in: packedSpace.key, url: urlOfByteCount(100))
        let perTabOverhead = try packed.snapshot().encodedData().count - beforeMeasure - 100
        var headroom = SessionSnapshot2.maximumEncodedBytes - (try packed.snapshot().encodedData().count)
        // Each pass stores a tab sized to land the headroom 20 bytes below the probe's
        // cost; a clamped 8 000-byte URL just takes another pass.
        while headroom - probeCost > -20 {
            let urlBytes = headroom - probeCost + 20 - perTabOverhead
            guard urlBytes >= 16, packedSpace.tabs.count < SessionSnapshot2.maximumTabCount else { break }
            _ = try packed.newTab(in: packedSpace.key, url: urlOfByteCount(min(8_000, urlBytes)))
            headroom = SessionSnapshot2.maximumEncodedBytes - (try packed.snapshot().encodedData().count)
        }
        let finalSize = try packed.snapshot().encodedData().count
        XCTAssertLessThan(finalSize, SessionSnapshot2.maximumEncodedBytes)
        XCTAssertLessThan(SessionSnapshot2.maximumEncodedBytes - finalSize, probeCost)

        let tabsBefore = packedSpace.tabs.map(\.id)
        XCTAssertThrowsError(try packed.split(tabs: firstTwo, layout: .grid)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .sessionTooLarge)
        }
        XCTAssertEqual(packedSpace.tabs.map(\.id), tabsBefore)
        XCTAssertTrue(packedSpace.splits.isEmpty)
        // The layout-command path shares the same preflight.
        XCTAssertThrowsError(try packed.splitWithNext(tab: firstTwo[0], layout: .sideBySide)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .sessionTooLarge)
        }
        XCTAssertTrue(packedSpace.splits.isEmpty)
    }

    /// A valid 256-tab snapshot plus one retained private tab is over the catalog cap.
    /// Apply refuses and drops nothing. One fewer incoming tab restores, and the private tab stays.
    func testRestoreRefusesWhenRetainedPrivateTabsExceedTheCap() throws {
        let library = personalLibrary()
        let catalog = SpaceCatalog(library: library)
        let normalSpace = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let kept = try catalog.newTab(in: normalSpace.key, url: url("https://kept.example/"))
        let keptSession = kept.session
        let privateSpace = catalog.makePrivateSpace()
        let privateWindow = try catalog.addWindow(showing: privateSpace.key)
        let privateTab = try catalog.newTab(in: privateSpace.key, url: url("https://private-cap.example/"))
        let privateSession = privateTab.session
        let privateStore = privateSession.browsingContext.websiteDataStore

        let fullTabs = try (0..<SessionSnapshot2.maximumTabCount).map { index in
            try Session2Tab(id: UUID(), url: url("https://cap.example/\(index)"))
        }
        let before = try assertValidSnapshot(catalog)
        XCTAssertThrowsError(try catalog.apply(try tabsSnapshot(fullTabs), library: library)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyTabs)
        }
        XCTAssertEqual(try assertValidSnapshot(catalog), before)
        XCTAssertTrue(kept.session === keptSession)
        XCTAssertTrue(privateTab.session === privateSession)
        XCTAssertEqual(privateSpace.tabs.map(\.id), [privateTab.id])
        XCTAssertEqual(catalog.window(id: privateWindow.id)?.space, privateSpace.key)

        let fitting = Array(fullTabs.dropLast())
        try catalog.apply(try tabsSnapshot(fitting), library: library)
        let restored = try assertValidSnapshot(catalog)
        XCTAssertEqual(restored.spaces.first?.tabs.count, fitting.count)
        XCTAssertEqual(restored.spaces.first?.tabs.map(\.id), fitting.map(\.id))
        XCTAssertTrue(privateTab.session === privateSession)
        XCTAssertTrue(privateSession.browsingContext.websiteDataStore === privateStore)
        XCTAssertEqual(privateSpace.tabs.map(\.id), [privateTab.id])
        XCTAssertEqual(catalog.window(id: privateWindow.id)?.space, privateSpace.key)
        XCTAssertFalse(try encoded(restored).contains("private-cap.example"))
        XCTAssertFalse(try encoded(restored).contains("kept.example"))
    }

    // MARK: Helpers

    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    /// `https://e.test/?` plus `a`s, exactly `count` UTF-8 bytes.
    private func urlOfByteCount(_ count: Int) -> URL {
        let prefix = "https://e.test/?"
        let padding = String(repeating: "a", count: count - prefix.utf8.count)
        return URL(string: prefix + padding)!
    }

    private func tab(_ rawURL: String) throws -> Session2Tab {
        try Session2Tab(id: UUID(), url: url(rawURL))
    }

    private func personalLibrary(groups: [BrowserTabGroup] = []) -> FakeSpaceLibrary {
        FakeSpaceLibrary(
            storedProfiles: [BrowserProfile(id: personal, name: "Personal")],
            groupsByProfile: groups.isEmpty ? [:] : [personal: groups]
        )
    }

    private func makeQuietCatalog(library: FakeSpaceLibrary, views: QuietWebViews? = nil) -> SpaceCatalog {
        SpaceCatalog(library: library) { id, url, context in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: context,
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    if let views {
                        return views.make(configuration)
                    }
                    return QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }
    }

    /// `snapshot()` re-encodes as a schema-2 document. A throw here is an invalid catalog.
    @discardableResult
    private func assertValidSnapshot(
        _ catalog: SpaceCatalog,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> SessionSnapshot2 {
        let snapshot = try catalog.snapshot()
        var decoded = try SessionSnapshot2.decoded(from: try snapshot.encodedData())
        XCTAssertTrue(decoded.interactionStates.isEmpty, file: file, line: line)
        // G3 round-trips opaque history as a plist sidecar, outside schema-2 JSON.
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        decoded.interactionStates = try PropertyListDecoder().decode(
            [UUID: SessionInteractionState].self,
            from: encoder.encode(snapshot.interactionStates)
        )
        XCTAssertEqual(decoded, snapshot, file: file, line: line)
        return snapshot
    }

    private func encoded(_ snapshot: SessionSnapshot2) throws -> String {
        String(decoding: try snapshot.encodedData(), as: UTF8.self)
    }

    /// A windowless document whose only space is Personal's default, used by the private-tab cap.
    private func tabsSnapshot(_ tabs: [Session2Tab]) throws -> SessionSnapshot2 {
        try SessionSnapshot2(
            windows: [],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: personal),
                    tabs: tabs,
                    pinnedTabs: [],
                    selectedTabID: tabs[0].id,
                    splits: []
                ),
            ],
            essentials: []
        )
    }

    private struct NavigatedPin {
        let catalog: SpaceCatalog
        let views: QuietWebViews
        let pinID: UUID
    }

    private func navigatedPin(
        pinned: URL,
        away: URL,
        neighbour: Bool,
        profiles: [BrowserProfile]? = nil
    ) throws -> NavigatedPin {
        let library = FakeSpaceLibrary(storedProfiles: profiles ?? [BrowserProfile(id: personal, name: "Personal")])
        let views = QuietWebViews()
        let catalog = makeQuietCatalog(library: library, views: views)
        let pinID = UUID()
        var tabs: [Session2Tab] = []
        if neighbour {
            tabs.append(try Session2Tab(id: UUID(), url: url("https://neighbour.example/")))
        }
        let snapshot = try SessionSnapshot2(
            windows: [],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: personal),
                    tabs: tabs,
                    pinnedTabs: [try Session2PinnedTab(id: pinID, url: away, pinnedURL: pinned)],
                    selectedTabID: pinID,
                    splits: []
                ),
            ],
            essentials: []
        )
        try catalog.apply(snapshot, library: library)
        return NavigatedPin(catalog: catalog, views: views, pinID: pinID)
    }

    private func spaceSnapshot(
        pinID: UUID,
        pinned: URL,
        away: URL,
        normals: [(UUID, URL)],
        split: [UUID],
        fractions: [Double]
    ) throws -> SessionSnapshot2 {
        try SessionSnapshot2(
            windows: [],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: personal),
                    tabs: try normals.map { try Session2Tab(id: $0.0, url: $0.1) },
                    pinnedTabs: [try Session2PinnedTab(id: pinID, url: away, pinnedURL: pinned)],
                    selectedTabID: pinID,
                    splits: [
                        try Session2Split(id: UUID(), tabIDs: split, layout: .sideBySide, fractions: fractions),
                    ]
                ),
            ],
            essentials: []
        )
    }
}

private final class FakeSpaceLibrary: SpaceLibraryCatalog {
    let storedProfiles: [BrowserProfile]
    let groupsByProfile: [UUID: [BrowserTabGroup]]
    var appearances: [UUID: SpaceAppearance] = [:]

    init(storedProfiles: [BrowserProfile], groupsByProfile: [UUID: [BrowserTabGroup]] = [:]) {
        self.storedProfiles = storedProfiles
        self.groupsByProfile = groupsByProfile
    }

    func profiles() -> [BrowserProfile] {
        storedProfiles
    }

    func tabGroups(profileID: UUID) -> [BrowserTabGroup] {
        groupsByProfile[profileID] ?? []
    }

    func spaceAppearance(groupID: UUID) -> SpaceAppearance? {
        appearances[groupID]
    }
}

/// A web view that records loads and never touches the network.
private final class QuietWebView: WKWebView {
    var scriptedURL: URL?
    var loads: [URL] = []

    override var url: URL? { scriptedURL ?? super.url }

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url {
            loads.append(url)
        }
        return nil
    }
}

/// Web views a catalog test created. `drop()` releases the test's retains so a closed
/// session's runtime and view can deallocate.
@MainActor
private final class QuietWebViews {
    private(set) var made: [QuietWebView] = []

    func make(_ configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = QuietWebView(frame: .zero, configuration: configuration)
        made.append(webView)
        return webView
    }

    func drop() {
        made.removeAll()
    }
}

/// Bounded wait for one recorded web view's load count.
@MainActor
private func waitForLoads(_ views: QuietWebViews, index: Int, count: Int) async -> [URL] {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if views.made.count > index, views.made[index].loads.count >= count {
            return views.made[index].loads
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return views.made.count > index ? views.made[index].loads : []
}

/// One turn of the main run loop, so an autoreleased web view can deallocate.
@MainActor
private func nextMainTurn() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}
