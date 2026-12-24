// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// F2 and F7. Cookie epochs, private snapshot refusal, mixed-session files, and a refused quit that retries.
/// `.invalid` fixtures stay inside `QuietWebView` except the blank cookie-store windows, which never navigate.
/// Capture-throw and `cancelPending` stay in the coordinator and store tests: the bridge never calls them.
@MainActor
final class PrivateBrowsingTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    /// Nested types do not inherit the suite's actor isolation.
    @MainActor
    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        func park() async {
            await withCheckedContinuation { continuation in
                if opened {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }

        func release() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private struct Unmet: Error, CustomStringConvertible {
        let description: String
    }

    private var savedTabbing = false
    private var root: URL?
    private var workspaces: [BrowserWorkspace] = []
    private var observationTasks: [Task<Void, Never>] = []
    private var normalCookie: (store: WKHTTPCookieStore, name: String, domain: String)?

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("private-browsing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory
    }

    override func tearDown() async throws {
        let observations = observationTasks
        observationTasks = []
        observations.forEach { $0.cancel() }
        if let normalCookie {
            await deleteOwnedCookies(store: normalCookie.store, name: normalCookie.name, domain: normalCookie.domain)
            self.normalCookie = nil
        }
        for workspace in workspaces {
            workspace.closeAll(recordClosedTabs: false)
        }
        workspaces = []
        await settle(2)
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    /// Cookie epochs, private persistence, catalog epoch rules, and a quit file that keeps only the normal window.
    /// The tab-cap New Window rollback stays in `BrowserWorkspaceTests.testFailedNewWindowRollsBackTheInsertedWindowAndPrivateEpoch`.
    func testPrivateWindowLifecycle() async throws {
        try await assertCookieStoresStaySplitAcrossPrivateEpochs()
        await closeOwnedWorkspaces()
        try await assertPrivatePersistenceAndNormalReopen()
        await closeOwnedWorkspaces()
        try assertCatalogPrivateEpochAndOccupiedSpace()
        try assertRestoreRefusesWhenPrivateTabsExceedTheCap()
        try await assertQuitFileOmitsPrivateWindows()
    }

    /// A failed flush freezes both workspaces, reports once, admits a clear, then a reentered refusal
    /// retries. The accepted quit is the one that drops windows and clears `lastFailure`.
    /// `resume` runs because the coordinator aborts the refused finish. A second `requestTermination`
    /// while that retry is draining adds no reply. Duplicate `finish` and `cancelPending` are not
    /// reachable from this bridge.
    func testQuitRefusedByASaveFailureRetriesTheEdit() async throws {
        let submitGate = Gate()
        let firstFlush = Gate()
        let secondWrite = Gate()
        let thirdWrite = Gate()
        let dataGate = Gate()
        defer {
            submitGate.release()
            firstFlush.release()
            secondWrite.release()
            thirdWrite.release()
            dataGate.release()
        }
        let flow = Flow()
        let editParked = expectation(description: "edit submit parked")
        let firstRecorded = expectation(description: "first visit recorded")
        let secondEntered = expectation(description: "second visit waiting")
        let thirdEntered = expectation(description: "third visit waiting")
        let dataEntered = expectation(description: "clear entered")
        let firstURL = URL(string: "https://first.example.invalid/a")!
        let secondURL = URL(string: "https://second.example.invalid/b")!
        let thirdURL = URL(string: "https://third.example.invalid/c")!
        var records = 0
        let library = BrowserLibraryController {
            self.historyOperations { _, _, _, _ in
                records += 1
                switch records {
                case 1:
                    flow.markers.append("history")
                    firstRecorded.fulfill()
                case 2:
                    secondEntered.fulfill()
                    await secondWrite.park()
                    flow.markers.append("history")
                case 3:
                    thirdEntered.fulfill()
                    await thirdWrite.park()
                    flow.markers.append("history")
                default:
                    XCTFail("unexpected history record \(records)")
                }
            }
        }
        let websiteData = WebsiteDataController {
            flow.clears += 1
            dataEntered.fulfill()
            await dataGate.park()
        }
        let pipeline = SessionSavePipelineOf<SessionSnapshot2>(
            submit: { snapshot in
                let finishing = flow.pipeline.isFinishing
                if !finishing {
                    flow.editSubmits += 1
                    if flow.editSubmits == 1 {
                        editParked.fulfill()
                        await submitGate.park()
                    }
                    return
                }
                flow.markers.append("submit")
                flow.snapshots.append(snapshot)
            },
            flush: {
                flow.flushes += 1
                flow.markers.append("flush")
                if flow.flushes == 1 {
                    await firstFlush.park()
                    throw SessionStoreError.writeFailed(code: 28)
                }
                if flow.flushes == 2 {
                    throw SessionStoreError.writeFailed(code: 28)
                }
            }
        )
        flow.pipeline = pipeline
        let normal = ownedWorkspace(mode: .normal, library: library)
        let privateWorkspace = ownedWorkspace(mode: .privateBrowsing)
        let bridge = AppSessionController(
            workspace: normal,
            load: { nil },
            pipeline: pipeline,
            privateWorkspace: privateWorkspace,
            websiteData: websiteData
        )
        var saveFailures: [SessionStoreError] = []
        var replies: [Bool] = []
        let saveReported = expectation(description: "save failure")
        bridge.onSaveFailure = { error in
            saveFailures.append(error)
            saveReported.fulfill()
        }
        await bridge.start()
        let normalWindow = try XCTUnwrap(normal.controllers.first)
        let privateWindow = try privateWorkspace.newWindow()
        let privateSession = privateWindow.session
        let privateRuntime = try XCTUnwrap(privateSession.runtime)

        admit(library, sessionID: normalWindow.session.id, url: firstURL)
        await fulfillment(of: [firstRecorded], timeout: 2)
        let firstTab = try normal.newTab(from: normalWindow)
        let firstSession = firstTab.session
        let firstID = firstSession.id
        let normalRuntime = try XCTUnwrap(firstSession.runtime)
        await fulfillment(of: [editParked], timeout: 2)
        XCTAssertFalse(pipeline.isFinishing)

        let firstReply = expectation(description: "quit refused")
        bridge.requestTermination { shouldTerminate in
            replies.append(shouldTerminate)
            firstReply.fulfill()
        }
        try await waitUntil("finish waits on the in-flight edit") { pipeline.isFinishing }
        XCTAssertEqual(flow.markers, ["history"])
        submitGate.release()
        let firstFlushBegan = expectation(description: "failed flush")
        observe(firstFlushBegan) { flow.flushes >= 1 }
        await fulfillment(of: [firstFlushBegan], timeout: 2)
        XCTAssertTrue(bridge.isQuitting)
        XCTAssertTrue(normal.commandsSuspended)
        XCTAssertTrue(privateWorkspace.commandsSuspended)
        XCTAssertFalse(bridge.canMutate)
        XCTAssertTrue(pipeline.isFinishing)
        try assertRejected(normal.newTab(from: normalWindow))
        try assertRejected(privateWorkspace.newTab(from: privateWindow))
        try assertRejected(normal.newWindow())
        try assertRejected(privateWorkspace.newWindow())
        try assertRejected(normal.closeTab(firstID))
        heldCloseStays(normal)
        heldCloseStays(privateWorkspace)
        XCTAssertTrue(firstSession.runtime === normalRuntime)
        XCTAssertTrue(privateSession.runtime === privateRuntime)
        XCTAssertEqual(flow.markers, ["history", "submit", "flush"])

        firstFlush.release()
        await fulfillment(of: [firstReply, saveReported], timeout: 2)
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(saveFailures, [.writeFailed(code: 28)])
        XCTAssertFalse(bridge.isQuitting)
        XCTAssertFalse(pipeline.isFinishing)
        XCTAssertEqual(pipeline.lastFailure, .writeFailed(code: 28))
        XCTAssertEqual(bridge.phase, .writable)
        XCTAssertTrue(bridge.canMutate)
        XCTAssertFalse(normal.commandsSuspended)
        XCTAssertFalse(privateWorkspace.commandsSuspended)
        XCTAssertEqual(normal.controllers.count, 1)
        XCTAssertEqual(privateWorkspace.controllers.count, 1)
        XCTAssertTrue(firstSession.runtime === normalRuntime)
        XCTAssertTrue(privateSession.runtime === privateRuntime)
        let refusedIDs = try XCTUnwrap(flow.snapshots.first).spaces.flatMap { $0.tabs.map(\.id) }
        XCTAssertEqual(Set(refusedIDs), Set([firstID]))

        let clear = try bridge.websiteData.beginClear()
        await fulfillment(of: [dataEntered], timeout: 2)
        XCTAssertEqual(flow.clears, 1)
        XCTAssertEqual(bridge.websiteData.completedRevision, 0)
        dataGate.release()
        await clear.value
        XCTAssertEqual(bridge.websiteData.completedRevision, 1)
        XCTAssertFalse(bridge.websiteData.isClearing)
        XCTAssertFalse(bridge.websiteData.isSuspended)

        let secondTab = try normal.newTab(from: normalWindow)
        let secondSession = secondTab.session
        let secondID = secondSession.id
        let secondRuntime = try XCTUnwrap(secondSession.runtime)
        admit(library, sessionID: secondID, url: secondURL)
        await fulfillment(of: [secondEntered], timeout: 2)
        let secondRefused = expectation(description: "reentrant refusal")
        let accepted = expectation(description: "quit accepted")
        var sawUnfrozen = false
        bridge.requestTermination { shouldTerminate in
            replies.append(shouldTerminate)
            if shouldTerminate {
                accepted.fulfill()
                return
            }
            sawUnfrozen = !bridge.isQuitting
                && !normal.commandsSuspended
                && !privateWorkspace.commandsSuspended
                && bridge.canMutate
            self.admit(library, sessionID: secondID, url: thirdURL)
            bridge.requestTermination { retry in
                replies.append(retry)
                accepted.fulfill()
            }
            secondRefused.fulfill()
        }
        XCTAssertTrue(bridge.isQuitting)
        secondWrite.release()
        await fulfillment(of: [secondRefused], timeout: 2)
        XCTAssertTrue(sawUnfrozen)
        XCTAssertEqual(saveFailures, [.writeFailed(code: 28)])
        XCTAssertEqual(replies, [false, false])
        XCTAssertTrue(bridge.isQuitting)
        XCTAssertFalse(bridge.canMutate)
        XCTAssertEqual(flow.markers, ["history", "submit", "flush", "history", "submit", "flush"])
        let retryIDs = try XCTUnwrap(flow.snapshots.last).spaces.flatMap { $0.tabs.map(\.id) }
        XCTAssertEqual(Set(retryIDs), Set([firstID, secondID]))
        XCTAssertEqual(normal.controllers.count, 1)
        XCTAssertTrue(firstSession.runtime === normalRuntime)
        XCTAssertTrue(secondSession.runtime === secondRuntime)
        XCTAssertTrue(privateSession.runtime === privateRuntime)

        await fulfillment(of: [thirdEntered], timeout: 2)
        let repliesWhileDraining = replies
        bridge.requestTermination { shouldTerminate in
            replies.append(shouldTerminate)
        }
        XCTAssertEqual(replies, repliesWhileDraining)
        thirdWrite.release()
        await fulfillment(of: [accepted], timeout: 2)
        XCTAssertEqual(replies, [false, false, true])
        XCTAssertEqual(saveFailures, [.writeFailed(code: 28)])
        XCTAssertNil(pipeline.lastFailure)
        XCTAssertEqual(flow.markers, [
            "history", "submit", "flush",
            "history", "submit", "flush",
            "history", "submit", "flush",
        ])
        XCTAssertEqual(flow.flushes, 3)
        let savedIDs = try XCTUnwrap(flow.snapshots.last).spaces.flatMap { $0.tabs.map(\.id) }
        XCTAssertTrue(Set(savedIDs).isSuperset(of: [secondID]))
        XCTAssertEqual(normal.controllers.count, 0)
        XCTAssertEqual(privateWorkspace.controllers.count, 0)
        XCTAssertNil(secondSession.runtime)
        XCTAssertNil(privateSession.runtime)
        XCTAssertNil(normalWindow.session.runtime)
        XCTAssertNil(privateWindow.session.runtime)
        XCTAssertTrue(bridge.isQuitting)
        XCTAssertTrue(normal.commandsSuspended)
        XCTAssertTrue(privateWorkspace.commandsSuspended)
    }

    private func assertCookieStoresStaySplitAcrossPrivateEpochs() async throws {
        let token = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let name = "rain\(token.prefix(12))"
        let domain = "epoch-\(token.prefix(8)).invalid"
        let normalValue = "normal-\(token.prefix(6))"
        let privateValue = "private-\(token.prefix(6))"

        let normal = BrowserWorkspace()
        let privateWorkspace = BrowserWorkspace(mode: .privateBrowsing)
        workspaces.append(contentsOf: [normal, privateWorkspace])

        let normalWindow = try normal.newWindow()
        let firstPrivate = try privateWorkspace.newWindow()
        let secondPrivate = try privateWorkspace.newWindow()
        let privateEpoch = privateWorkspace.browsingContext
        let privateStore = privateEpoch.websiteDataStore
        let normalStore = normal.browsingContext.websiteDataStore
        XCTAssertTrue(firstPrivate.session.browsingContext === secondPrivate.session.browsingContext)
        XCTAssertTrue(firstPrivate.session.browsingContext === privateWorkspace.browsingContext)
        XCTAssertTrue(firstPrivate.session.browsingContext.websiteDataStore === privateStore)
        XCTAssertTrue(secondPrivate.session.webView?.configuration.websiteDataStore === privateStore)
        XCTAssertFalse(privateStore.isPersistent)
        XCTAssertTrue(normalWindow.session.browsingContext.websiteDataStore === normalStore)
        XCTAssertTrue(normalStore.isPersistent)
        XCTAssertFalse(normalStore === privateStore)
        XCTAssertEqual(firstPrivate.window?.isRestorable, false)
        XCTAssertEqual(secondPrivate.window?.isRestorable, false)
        XCTAssertNil(normalWindow.session.committedURL)
        XCTAssertNil(firstPrivate.session.committedURL)

        normalCookie = (normalStore.httpCookieStore, name, domain)
        try await setCookie(normalStore.httpCookieStore, name: name, value: normalValue, domain: domain)
        try await setCookie(privateStore.httpCookieStore, name: name, value: privateValue, domain: domain)
        let normalCookies = try await cookies(normalStore.httpCookieStore, name: name, domain: domain)
        let privateCookies = try await cookies(privateStore.httpCookieStore, name: name, domain: domain)
        XCTAssertEqual(normalCookies.map(\.value), [normalValue])
        XCTAssertEqual(privateCookies.map(\.value), [privateValue])

        firstPrivate.window?.performClose(nil)
        try await until("one private window remains") { privateWorkspace.controllers.count == 1 }
        XCTAssertTrue(privateWorkspace.controllers.contains { $0 === secondPrivate })
        XCTAssertTrue(privateWorkspace.browsingContext.websiteDataStore === privateStore)
        let retained = try await cookies(privateStore.httpCookieStore, name: name, domain: domain)
        XCTAssertEqual(retained.map(\.value), [privateValue])

        secondPrivate.window?.performClose(nil)
        XCTAssertTrue(privateWorkspace.controllers.isEmpty)
        let reopened = try privateWorkspace.newWindow()
        let freshEpoch = reopened.session.browsingContext
        let freshStore = freshEpoch.websiteDataStore
        XCTAssertFalse(freshEpoch === privateEpoch)
        XCTAssertFalse(privateWorkspace.browsingContext === privateEpoch)
        XCTAssertTrue(freshStore === privateWorkspace.browsingContext.websiteDataStore)
        XCTAssertFalse(freshStore.isPersistent)
        XCTAssertFalse(freshStore === privateStore)
        XCTAssertEqual(reopened.window?.isRestorable, false)
        let discarded = try await cookies(freshStore.httpCookieStore, name: name, domain: domain)
        XCTAssertTrue(discarded.isEmpty)
        let surviving = try await cookies(normalStore.httpCookieStore, name: name, domain: domain)
        XCTAssertEqual(surviving.map(\.value), [normalValue])
    }

    private func assertPrivatePersistenceAndNormalReopen() async throws {
        let privateWorkspace = ownedWorkspace(mode: .privateBrowsing)
        let kept = try privateWorkspace.newWindow()
        let keptID = kept.session.id
        let closing = try privateWorkspace.newTab(from: kept)
        XCTAssertTrue(closing === kept)
        let closedID = kept.session.id
        XCTAssertNotEqual(closedID, keptID)
        let epoch = privateWorkspace.browsingContext

        let persistence = expectation(description: "private topology persists")
        persistence.isInverted = true
        let failures = expectation(description: "private topology fails")
        failures.isInverted = true
        privateWorkspace.onTopologyChange = { persistence.fulfill() }
        privateWorkspace.onFailure = { _ in failures.fulfill() }

        let extra = try privateWorkspace.newWindow()
        XCTAssertEqual(privateWorkspace.controllers.count, 2)
        extra.window?.performClose(nil)
        try await until("one private window remains") { privateWorkspace.controllers.count == 1 }

        try privateWorkspace.closeTab(closedID)
        await settle(6)
        await fulfillment(of: [persistence, failures], timeout: 0.4)
        privateWorkspace.onTopologyChange = nil
        privateWorkspace.onFailure = nil

        XCTAssertEqual(privateWorkspace.controllers.map(\.session.id), [keptID])
        XCTAssertFalse(privateWorkspace.controllers.contains { $0.session.id == closedID })
        XCTAssertFalse(privateWorkspace.canReopenClosedTab)
        XCTAssertNil(try privateWorkspace.reopenClosedTab())
        XCTAssertTrue(privateWorkspace.browsingContext === epoch)
        try assertPrivatePersistenceRejects(privateWorkspace, unchangedIDs: [keptID], epoch: epoch)

        privateWorkspace.closeAll(recordClosedTabs: false)
        await settle(2)
        XCTAssertTrue(privateWorkspace.controllers.isEmpty)
        XCTAssertFalse(privateWorkspace.canReopenClosedTab)
        XCTAssertNil(try privateWorkspace.reopenClosedTab())
        let discarded = privateWorkspace.browsingContext
        try assertPrivatePersistenceRejects(privateWorkspace, unchangedIDs: [], epoch: discarded)

        let normalURL = URL(string: "https://closed-tab-\(UUID().uuidString.lowercased()).invalid/kept")!
        let normal = ownedWorkspace(mode: .normal)
        let tabID = UUID()
        let space = Session2SpaceRef.default(profileID: SessionSnapshot2.personalProfileID)
        let tab = try Session2Tab(id: tabID, url: normalURL)
        let state = try Session2SpaceState(
            space: space,
            tabs: [tab],
            pinnedTabs: [],
            selectedTabID: tab.id,
            splits: []
        )
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: space)],
            spaces: [state],
            essentials: []
        )
        try normal.restore(snapshot: snapshot)
        await settle(2)
        let open = try XCTUnwrap(normal.controllers.first)
        XCTAssertEqual(open.session.id, tabID)
        XCTAssertEqual(open.session.committedURL, normalURL)
        open.window?.performClose(nil)
        try await until("normal tab closed") { normal.controllers.isEmpty }
        XCTAssertTrue(normal.canReopenClosedTab)
        let revived = try XCTUnwrap(try normal.reopenClosedTab())
        XCTAssertEqual(revived.session.id, tabID)
        XCTAssertEqual(revived.session.committedURL, normalURL)
        XCTAssertEqual(revived.spaceKey, .persisted(space))
        XCTAssertEqual(normal.controllers.map(\.session.id), [tabID])
    }

    private func assertQuitFileOmitsPrivateWindows() async throws {
        let normalTabID = UUID()
        let normalGroupID = UUID()
        let normalURL = URL(string: "https://normal-\(UUID().uuidString.lowercased()).invalid/session")!
        let privateURL = URL(string: "https://private-\(UUID().uuidString.lowercased()).invalid/ephemeral")!
        let seeded = try SessionSnapshot(groups: [
            try SessionGroup(
                id: normalGroupID,
                tabs: [try SessionTab(id: normalTabID, url: normalURL)],
                selectedTabID: normalTabID
            )
        ])
        let url = try fileURL("mixed-session.json")
        try seeded.encodedData().write(to: url)

        let normal = ownedWorkspace(mode: .normal)
        let privateWorkspace = ownedWorkspace(mode: .privateBrowsing, privateURL: privateURL)
        let bridge = AppSessionController(
            workspace: normal,
            store: SessionStoreOf<SessionSnapshot2>(fileURL: url),
            privateWorkspace: privateWorkspace
        )
        await bridge.start()
        let restored = try XCTUnwrap(normal.controllers.first { $0.session.id == normalTabID })
        XCTAssertEqual(restored.session.committedURL, normalURL)
        XCTAssertTrue(restored.session.browsingContext.mode == .normal)
        let privateWindow = try privateWorkspace.newWindow()
        let privateID = privateWindow.session.id
        XCTAssertEqual(privateWindow.session.committedURL, privateURL)
        XCTAssertTrue(privateWindow.session.isPrivate)
        XCTAssertTrue(privateWindow.session.browsingContext.mode == .privateBrowsing)
        XCTAssertEqual(privateWorkspace.controllers.count, 1)

        let finished = expectation(description: "mixed quit")
        var reply = false
        bridge.requestTermination { shouldTerminate in
            reply = shouldTerminate
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertTrue(reply)
        XCTAssertTrue(normal.controllers.isEmpty)
        XCTAssertTrue(privateWorkspace.controllers.isEmpty)

        let written = try Data(contentsOf: url)
        let text = String(decoding: written, as: UTF8.self)
        XCTAssertFalse(text.contains(privateURL.absoluteString))
        XCTAssertFalse(text.contains(privateID.uuidString))
        let saved = try SessionSnapshot2.decoded(from: written)
        let window = try XCTUnwrap(saved.windows.first)
        let space = try XCTUnwrap(saved.spaces.first)
        XCTAssertEqual(saved.windows.count, 1)
        XCTAssertEqual(window.id, normalGroupID)
        XCTAssertEqual(space.tabs.map(\.id), [normalTabID])
        XCTAssertEqual(space.tabs.map(\.url), [normalURL])
        XCTAssertEqual(space.selectedTabID, normalTabID)

        let coldNormal = ownedWorkspace(mode: .normal)
        let coldPrivate = ownedWorkspace(mode: .privateBrowsing, privateURL: privateURL)
        let cold = AppSessionController(
            workspace: coldNormal,
            store: SessionStoreOf<SessionSnapshot2>(fileURL: url),
            privateWorkspace: coldPrivate
        )
        await cold.start()
        XCTAssertTrue(coldPrivate.controllers.isEmpty)
        XCTAssertEqual(coldNormal.controllers.map(\.session.id), [normalTabID])
        XCTAssertEqual(coldNormal.controllers.map(\.session.committedURL), [normalURL])
        XCTAssertTrue(coldNormal.controllers.allSatisfy { $0.session.browsingContext.mode == .normal })
        let reloaded = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: reloaded, as: UTF8.self).contains(privateURL.absoluteString))
        XCTAssertEqual(try SessionSnapshot2.decoded(from: reloaded).windows.map(\.id), [normalGroupID])
    }

    private func assertCatalogPrivateEpochAndOccupiedSpace() throws {
        let personal = BrowserProfile.personalID
        let catalog = quietCatalog()
        let normalSpace = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let normalWindow = try catalog.addWindow(showing: normalSpace.key)
        _ = try catalog.newTab(in: normalSpace.key, url: catalogURL("https://normal.example/"))
        let firstSpace = catalog.makePrivateSpace()
        let firstWindow = try catalog.addWindow(showing: firstSpace.key)
        let firstTab = try catalog.newTab(in: firstSpace.key, url: catalogURL("https://private-epoch.example/one"))
        let epoch = firstTab.session.browsingContext
        let store = epoch.websiteDataStore
        XCTAssertFalse(store.isPersistent)
        XCTAssertFalse(store === ProfileDataStores.websiteDataStore(for: personal))
        let secondSpace = catalog.makePrivateSpace()
        let secondWindow = try catalog.addWindow(showing: secondSpace.key)
        let secondTab = try catalog.newTab(in: secondSpace.key, url: catalogURL("https://private-epoch.example/two"))
        XCTAssertTrue(secondTab.session.browsingContext === epoch)
        XCTAssertTrue(secondTab.session.browsingContext.websiteDataStore === store)
        let during = try assertValidSnapshot(catalog)
        XCTAssertEqual(during.windows.map(\.id), [normalWindow.id])
        XCTAssertFalse(try encodedSnapshot(during).contains("private-epoch.example"))
        try catalog.removeWindow(id: secondWindow.id)
        let survivor = try catalog.newTab(in: firstSpace.key, url: catalogURL("https://private-epoch.example/still"))
        XCTAssertTrue(survivor.session.browsingContext.websiteDataStore === store)
        XCTAssertNil(catalog.space(secondSpace.key))
        try catalog.removeWindow(id: firstWindow.id)
        XCTAssertNil(catalog.space(firstSpace.key))
        let reopenedSpace = catalog.makePrivateSpace()
        _ = try catalog.addWindow(showing: reopenedSpace.key)
        let reopened = try catalog.newTab(in: reopenedSpace.key, url: catalogURL("https://private-epoch.example/fresh"))
        XCTAssertFalse(reopened.session.browsingContext === epoch)
        XCTAssertFalse(reopened.session.browsingContext.websiteDataStore === store)
        XCTAssertFalse(reopened.session.browsingContext.websiteDataStore.isPersistent)
        XCTAssertFalse(
            reopened.session.browsingContext.websiteDataStore === ProfileDataStores.websiteDataStore(for: personal)
        )
        let snapshot = try assertValidSnapshot(catalog)
        XCTAssertEqual(snapshot.windows.map(\.id), [normalWindow.id])
        XCTAssertEqual(snapshot.spaces[0].tabs.map(\.url), [catalogURL("https://normal.example/")])
        XCTAssertFalse(try encodedSnapshot(snapshot).contains("private-epoch.example"))

        let groupID = UUID()
        let grouped = quietCatalog(library: LibrarySpaceCatalog(
            profiles: [BrowserProfile(id: personal, name: "Personal")],
            groups: [BrowserTabGroup(id: groupID, profileID: personal, name: "Other")],
            appearances: []
        ))
        let profile = try XCTUnwrap(grouped.profile(id: personal))
        let unbound = grouped.makePrivateSpace()
        let groupedNormal = try grouped.addWindow(showing: profile.defaultSpace.key)
        try grouped.show(space: profile.namedSpaces[0].key, in: groupedNormal.id)
        try grouped.removeWindow(id: groupedNormal.id)
        XCTAssertNotNil(grouped.space(unbound.key))
        let shown = grouped.makePrivateSpace()
        let privateWindow = try grouped.addWindow(showing: shown.key)
        let shownTab = try grouped.newTab(in: shown.key, url: catalogURL("https://private-epoch.example/shown"))
        let shownEpoch = shownTab.session.browsingContext
        let shownStore = shownEpoch.websiteDataStore
        XCTAssertFalse(shownStore.isPersistent)
        XCTAssertFalse(shownStore === ProfileDataStores.websiteDataStore(for: personal))
        let unboundTab = try grouped.newTab(in: unbound.key, url: catalogURL("https://private-epoch.example/unbound"))
        XCTAssertTrue(unboundTab.session.browsingContext === shownEpoch)
        XCTAssertTrue(unboundTab.session.browsingContext.websiteDataStore === shownStore)
        try grouped.removeWindow(id: privateWindow.id)
        XCTAssertNil(grouped.space(shown.key))
        XCTAssertNil(grouped.space(unbound.key))
        XCTAssertThrowsError(try grouped.addWindow(showing: unbound.key)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .spaceNotFound)
        }
        let freshSpace = grouped.makePrivateSpace()
        _ = try grouped.addWindow(showing: freshSpace.key)
        let fresh = try grouped.newTab(in: freshSpace.key, url: catalogURL("https://private-epoch.example/fresh"))
        XCTAssertFalse(fresh.session.browsingContext === shownEpoch)
        XCTAssertFalse(fresh.session.browsingContext.websiteDataStore === shownStore)
        XCTAssertFalse(fresh.session.browsingContext.websiteDataStore.isPersistent)
        let dropped = try assertValidSnapshot(grouped)
        XCTAssertTrue(dropped.windows.isEmpty)
        XCTAssertTrue(dropped.spaces.isEmpty)
        XCTAssertFalse(try encodedSnapshot(dropped).contains("private-epoch.example"))

        let pointed = quietCatalog()
        let pointedNormal = try XCTUnwrap(pointed.profile(id: personal)?.defaultSpace)
        let pointedPrivate = pointed.makePrivateSpace()
        let pointedWindow = try pointed.addWindow(showing: pointedPrivate.key)
        let pointedTab = try pointed.newTab(in: pointedPrivate.key, url: catalogURL("https://private-epoch.example/orphan"))
        let pointedEpoch = pointedTab.session.browsingContext
        let pointedStore = pointedEpoch.websiteDataStore
        let pointedUnbound = pointed.makePrivateSpace()
        let pointedUnboundTab = try pointed.newTab(
            in: pointedUnbound.key,
            url: catalogURL("https://private-epoch.example/also")
        )
        XCTAssertTrue(pointedUnboundTab.session.browsingContext.websiteDataStore === pointedStore)
        try pointed.show(space: pointedNormal.key, in: pointedWindow.id)
        XCTAssertEqual(pointed.window(id: pointedWindow.id)?.space, pointedNormal.key)
        XCTAssertNil(pointed.space(pointedPrivate.key))
        XCTAssertNil(pointed.space(pointedUnbound.key))
        let afterShow = pointed.makePrivateSpace()
        _ = try pointed.addWindow(showing: afterShow.key)
        let after = try pointed.newTab(in: afterShow.key, url: catalogURL("https://private-epoch.example/after-show"))
        XCTAssertFalse(after.session.browsingContext === pointedEpoch)
        XCTAssertFalse(after.session.browsingContext.websiteDataStore === pointedStore)
        XCTAssertFalse(after.session.browsingContext.websiteDataStore.isPersistent)
        let ended = try assertValidSnapshot(pointed)
        XCTAssertEqual(ended.windows.map(\.id), [pointedWindow.id])
        XCTAssertFalse(try encodedSnapshot(ended).contains("private-epoch.example"))

        let sibling = quietCatalog()
        let siblingNormal = try XCTUnwrap(sibling.profile(id: personal)?.defaultSpace)
        let first = sibling.makePrivateSpace()
        let second = sibling.makePrivateSpace()
        let firstHeld = try sibling.addWindow(showing: first.key)
        let secondHeld = try sibling.addWindow(showing: second.key)
        let firstHeldTab = try sibling.newTab(in: first.key, url: catalogURL("https://private-epoch.example/first"))
        let secondHeldTab = try sibling.newTab(in: second.key, url: catalogURL("https://private-epoch.example/second"))
        let shared = firstHeldTab.session.browsingContext.websiteDataStore
        XCTAssertTrue(secondHeldTab.session.browsingContext.websiteDataStore === shared)
        let moved = sibling.makePrivateSpace()
        try sibling.show(space: moved.key, in: firstHeld.id)
        XCTAssertNil(sibling.space(first.key))
        XCTAssertEqual(sibling.window(id: firstHeld.id)?.space, moved.key)
        XCTAssertTrue(secondHeldTab.session.browsingContext.websiteDataStore === shared)
        try sibling.show(space: siblingNormal.key, in: firstHeld.id)
        XCTAssertNil(sibling.space(moved.key))
        XCTAssertEqual(sibling.window(id: firstHeld.id)?.space, siblingNormal.key)
        XCTAssertEqual(sibling.window(id: secondHeld.id)?.space, second.key)
        XCTAssertNotNil(sibling.space(second.key))
        XCTAssertTrue(secondHeldTab.session.browsingContext.websiteDataStore === shared)
        XCTAssertThrowsError(try sibling.show(space: siblingNormal.key, in: secondHeld.id)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .spaceOccupied(by: firstHeld.id))
        }
        XCTAssertEqual(sibling.window(id: secondHeld.id)?.space, second.key)
        XCTAssertTrue(secondHeldTab.session.browsingContext.websiteDataStore === shared)
        let kept = try assertValidSnapshot(sibling)
        XCTAssertEqual(kept.windows.map(\.id), [firstHeld.id])
        XCTAssertFalse(try encodedSnapshot(kept).contains("private-epoch.example"))
    }

    private func assertRestoreRefusesWhenPrivateTabsExceedTheCap() throws {
        let personal = BrowserProfile.personalID
        let catalog = quietCatalog()
        let normalSpace = try XCTUnwrap(catalog.profile(id: personal)?.defaultSpace)
        let kept = try catalog.newTab(in: normalSpace.key, url: catalogURL("https://kept.example/"))
        let keptSession = kept.session
        let privateSpace = catalog.makePrivateSpace()
        let privateWindow = try catalog.addWindow(showing: privateSpace.key)
        let privateTab = try catalog.newTab(in: privateSpace.key, url: catalogURL("https://private-cap.example/"))
        let privateSession = privateTab.session
        let privateStore = privateSession.browsingContext.websiteDataStore
        let fullTabs = try (0..<SessionSnapshot2.maximumTabCount).map { index in
            try Session2Tab(id: UUID(), url: catalogURL("https://cap.example/\(index)"))
        }
        let before = try assertValidSnapshot(catalog)
        XCTAssertThrowsError(try catalog.apply(try tabsSnapshot(fullTabs), library: LibrarySpaceCatalog.personalOnly)) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyTabs)
        }
        XCTAssertEqual(try assertValidSnapshot(catalog), before)
        XCTAssertTrue(kept.session === keptSession)
        XCTAssertTrue(privateTab.session === privateSession)
        XCTAssertEqual(privateSpace.tabs.map(\.id), [privateTab.id])
        XCTAssertEqual(catalog.window(id: privateWindow.id)?.space, privateSpace.key)
        let fitting = Array(fullTabs.dropLast())
        try catalog.apply(try tabsSnapshot(fitting), library: LibrarySpaceCatalog.personalOnly)
        let restored = try assertValidSnapshot(catalog)
        XCTAssertEqual(restored.spaces.first?.tabs.count, fitting.count)
        XCTAssertEqual(restored.spaces.first?.tabs.map(\.id), fitting.map(\.id))
        XCTAssertTrue(privateTab.session === privateSession)
        XCTAssertTrue(privateSession.browsingContext.websiteDataStore === privateStore)
        XCTAssertEqual(privateSpace.tabs.map(\.id), [privateTab.id])
        XCTAssertEqual(catalog.window(id: privateWindow.id)?.space, privateSpace.key)
        XCTAssertFalse(try encodedSnapshot(restored).contains("private-cap.example"))
        XCTAssertFalse(try encodedSnapshot(restored).contains("kept.example"))
    }

    private func assertPrivatePersistenceRejects(
        _ workspace: BrowserWorkspace,
        unchangedIDs: [UUID],
        epoch: BrowsingContext
    ) throws {
        let probeID = UUID()
        let space = Session2SpaceRef.default(profileID: SessionSnapshot2.personalProfileID)
        let tab = try Session2Tab(id: probeID, url: URL(string: "https://probe.invalid/private"))
        let state = try Session2SpaceState(
            space: space,
            tabs: [tab],
            pinnedTabs: [],
            selectedTabID: probeID,
            splits: []
        )
        let probe = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: space)],
            spaces: [state],
            essentials: []
        )
        var captureError: WorkspaceError?
        do {
            _ = try workspace.captureSnapshot()
        } catch let error as WorkspaceError {
            captureError = error
        }
        XCTAssertEqual(captureError, .privatePersistence)
        var restoreError: WorkspaceError?
        do {
            try workspace.restore(snapshot: probe)
        } catch let error as WorkspaceError {
            restoreError = error
        }
        XCTAssertEqual(restoreError, .privatePersistence)
        XCTAssertEqual(workspace.controllers.map(\.session.id), unchangedIDs)
        XCTAssertFalse(workspace.controllers.contains { $0.session.id == probeID })
        XCTAssertTrue(workspace.browsingContext === epoch)
    }

    private func assertRejected<T>(_ body: @autoclosure () throws -> T) throws {
        do {
            _ = try body()
            XCTFail("expected suspension")
        } catch let error as WorkspaceError {
            XCTAssertEqual(error, .suspended)
        }
    }

    private func ownedWorkspace(
        mode: BrowsingMode,
        library: BrowserLibraryController? = nil,
        privateURL: URL? = nil
    ) -> BrowserWorkspace {
        let workspace = BrowserWorkspace(mode: mode, library: library) { id, url in
            BrowserSession(
                id: id,
                committedURL: url ?? privateURL,
                browsingContext: BrowsingContext(mode: mode),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }
        workspaces.append(workspace)
        return workspace
    }

    private func setCookie(_ store: WKHTTPCookieStore, name: String, value: String, domain: String) async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: name,
            .value: value,
            .domain: domain,
            .path: "/"
        ]))
        let done = expectation(description: "set \(name) \(value)")
        done.assertForOverFulfill = false
        store.setCookie(cookie) { done.fulfill() }
        await fulfillment(of: [done], timeout: 3)
    }

    private func cookies(_ store: WKHTTPCookieStore, name: String, domain: String) async throws -> [HTTPCookie] {
        let done = expectation(description: "read \(name)")
        done.assertForOverFulfill = false
        var found: [HTTPCookie] = []
        store.getAllCookies { cookies in
            found = cookies.filter { $0.name == name && ($0.domain == domain || $0.domain == ".\(domain)") }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        return found
    }

    private func deleteOwnedCookies(store: WKHTTPCookieStore, name: String, domain: String) async {
        let done = expectation(description: "delete \(name)")
        done.assertForOverFulfill = false
        store.getAllCookies { cookies in
            let owned = cookies.filter { $0.name == name && ($0.domain == domain || $0.domain == ".\(domain)") }
            guard !owned.isEmpty else {
                done.fulfill()
                return
            }
            var remaining = owned.count
            for cookie in owned {
                store.delete(cookie) {
                    remaining -= 1
                    if remaining == 0 { done.fulfill() }
                }
            }
        }
        await fulfillment(of: [done], timeout: 3)
    }

    private func fileURL(_ name: String) throws -> URL {
        try XCTUnwrap(root).appendingPathComponent(name)
    }

    private func observe(_ expectation: XCTestExpectation, until predicate: @escaping @MainActor () -> Bool) {
        let task = Task { @MainActor [weak expectation] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !Task.isCancelled, ContinuousClock.now < deadline {
                if predicate() {
                    expectation?.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        observationTasks.append(task)
    }

    private func heldCloseStays(_ workspace: BrowserWorkspace) {
        let count = workspace.controllers.count
        let identities = workspace.controllers.map(\.session.id)
        workspace.controllers.first?.window?.performClose(nil)
        XCTAssertEqual(workspace.controllers.count, count)
        XCTAssertEqual(workspace.controllers.map(\.session.id), identities)
    }

    private func until(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<25 {
            if predicate() { return }
            await settle()
        }
        if !predicate() { throw Unmet(description: description) }
    }

    private func settle(_ turns: Int = 1) async {
        for _ in 0..<turns {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func waitUntil(_ description: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if predicate() { return }
            await Task.yield()
        }
        if !predicate() { throw Unmet(description: description) }
    }

    private func closeOwnedWorkspaces() async {
        let open = workspaces
        workspaces = []
        for workspace in open {
            workspace.closeAll(recordClosedTabs: false)
        }
        await settle(2)
    }

    private func historyOperations(
        record: @escaping @MainActor (URL, String, Date, UUID) async throws -> Void
    ) -> BrowserLibraryController.Operations {
        BrowserLibraryController.Operations(
            recordVisit: record,
            updateTitle: { _, _, _ in },
            history: { _, _, _ in [] },
            clearHistory: { _ in }
        )
    }

    private func admit(_ library: BrowserLibraryController, sessionID: UUID, url: URL) {
        library.recordCommitted(
            sessionID: sessionID,
            navigationID: UUID(),
            url: url,
            date: Date(timeIntervalSince1970: 1_700_000_100),
            privacy: .normal
        )
    }

    private func quietCatalog(library: LibrarySpaceCatalog = .personalOnly) -> SpaceCatalog {
        SpaceCatalog(library: library) { id, url, context in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: context,
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }
    }

    private func catalogURL(_ string: String) -> URL {
        URL(string: string)!
    }

    private func tabsSnapshot(_ tabs: [Session2Tab]) throws -> SessionSnapshot2 {
        try SessionSnapshot2(
            windows: [],
            spaces: [
                try Session2SpaceState(
                    space: .default(profileID: BrowserProfile.personalID),
                    tabs: tabs,
                    pinnedTabs: [],
                    selectedTabID: tabs[0].id,
                    splits: []
                ),
            ],
            essentials: []
        )
    }

    @discardableResult
    private func assertValidSnapshot(_ catalog: SpaceCatalog) throws -> SessionSnapshot2 {
        let snapshot = try catalog.snapshot()
        let decoded = try SessionSnapshot2.decoded(from: try snapshot.encodedData())
        XCTAssertEqual(decoded, snapshot)
        return snapshot
    }

    private func encodedSnapshot(_ snapshot: SessionSnapshot2) throws -> String {
        String(decoding: try snapshot.encodedData(), as: UTF8.self)
    }
}

@MainActor
private final class Flow {
    var pipeline: SessionSavePipelineOf<SessionSnapshot2>!
    var markers: [String] = []
    var snapshots: [SessionSnapshot2] = []
    var editSubmits = 0
    var flushes = 0
    var clears = 0
}
