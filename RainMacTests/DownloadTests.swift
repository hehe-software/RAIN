// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// File downloads against a loopback fixture. The destination is a temporary directory.
@MainActor
final class DownloadTests: XCTestCase {
    private var root: URL!
    private var destination: URL!
    private var store: BrowserLibraryStore!
    private var server: DownloadServer?
    private var sessions: [BrowserSession] = []
    private var savedPersistence: DownloadPersistence?
    private var savedEngine: AdblockEngine?
    private var savedSuppress = false
    private var savedWithhold = false
    private var savedTimeout: TimeInterval = 5
    private var savedAsk = false
    private var askWasSet = false
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        try await super.setUp()
        DownloadCoordinator.shared.testing = true
        savedPersistence = DownloadCoordinator.shared.persistence
        savedEngine = EngineStore.shared.engineOverride
        savedSuppress = EngineStore.shared.suppressEnginesForTesting
        savedWithhold = EngineStore.shared.withholdEnginesForTesting
        savedTimeout = DownloadShieldGate.readinessTimeout
        EngineStore.shared.withholdEnginesForTesting = false
        askWasSet = TestHostIsolation.defaults.object(forKey: DownloadSettings.askWhereToSaveKey) != nil
        savedAsk = DownloadSettings.askWhereToSave
        DownloadSettings.askWhereToSave = false
        EngineStore.shared.engineOverride = nil
        EngineStore.shared.suppressEnginesForTesting = true
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        SiteShields.install(MemorySiteShieldSettingsStore())
        DownloadCoordinator.shared.resetForTesting()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-downloads-\(UUID().uuidString)", isDirectory: true)
        destination = root.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let database = root.appendingPathComponent("library.sqlite")
        store = try await BrowserLibraryStore.open(at: database)
        DownloadCoordinator.shared.destinationDirectoryOverride = destination
        DownloadCoordinator.shared.confirmDownload = { prompt in
            XCTFail("unexpected download prompt: \(prompt)")
            return false
        }
        installPersistence()
    }

    override func tearDown() async throws {
        DownloadCoordinator.shared.confirmDownload = { _ in false }
        for window in windows {
            window.contentView = nil
            window.close()
        }
        windows.removeAll()
        for session in sessions {
            session.close()
        }
        sessions = []
        server?.stop()
        server = nil
        DownloadCoordinator.shared.resetForTesting()
        DownloadCoordinator.shared.persistence = savedPersistence
        DownloadCoordinator.shared.testing = false
        EngineStore.shared.engineOverride = savedEngine
        EngineStore.shared.suppressEnginesForTesting = savedSuppress
        EngineStore.shared.withholdEnginesForTesting = savedWithhold
        DownloadShieldGate.readinessTimeout = savedTimeout
        if askWasSet {
            DownloadSettings.askWhereToSave = savedAsk
        } else {
            TestHostIsolation.defaults.removeObject(forKey: DownloadSettings.askWhereToSaveKey)
        }
        DownloadSettings.folderBookmark = nil
        BrowserRuntime.holdResponseConversionsForTesting = false
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        SiteShields.install(MemorySiteShieldSettingsStore())
        store = nil
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try await super.tearDown()
    }

    func testAttachmentDownloadsToTheInjectedDirectory() async throws {
        executionTimeAllowance = 600
        XCTAssertTrue(
            DownloadCoordinator.shared.list.items.isEmpty,
            "the transfer started with a non-empty list"
        )
        let body = Data("rain-attachment".utf8)
        let server = try startServer()
        server.set(
            "/files/report.bin",
            status: 200,
            filename: ".report.bin",
            body: body,
            hold: false,
            mime: "text/plain",
            attachment: true
        )
        let url = try url("/files/report.bin")
        let session = try await download(url)
        let item = try await waitForTerminal()
        guard case .completed = item.phase else {
            XCTFail("expected completed, got \(item.phase)")
            return
        }
        let file = try XCTUnwrap(item.destination)
        XCTAssertEqual(file.lastPathComponent, "report.bin")
        assertInside(file)
        XCTAssertEqual(try Data(contentsOf: file), body)
        let quarantine = quarantineText(file)
        XCTAssertTrue(quarantine?.contains("Rain") == true, "quarantine was \(quarantine ?? "missing")")
        let row = try await waitForRow(named: "report.bin")
        XCTAssertEqual(row.state, BrowserLibraryStore.DownloadRecord.completed)
        XCTAssertEqual(row.sourceURL, url)
        XCTAssertTrue(row.destinationPath?.hasSuffix("report.bin") == true)
        XCTAssertNil(row.error)
        let before = DownloadCoordinator.shared.list.items.count
        server.set(
            "/inline.txt",
            status: 200,
            filename: "inline.txt",
            body: Data("visible text".utf8),
            hold: false,
            mime: "text/plain",
            attachment: false
        )
        let inline = openSession(isPrivate: false)
        try await load(inline, try self.url("/inline.txt"))
        let settled = await waitUntil { inline.runtime?.webView.isLoading == false }
        XCTAssertTrue(settled, "inline response did not settle")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(DownloadCoordinator.shared.list.items.count, before)
        XCTAssertFalse(names().contains("inline.txt"))
        _ = session
        XCTAssertTrue(
            DownloadCoordinator.shared.list.items.contains { $0.name == "report.bin" && $0.phase == .completed },
            "the completed transfer was missing from the list"
        )

        try await isolateDownload()
        try await collisionUsesANumberedName()
        try await isolateDownload()
        try await caseInsensitiveNamesStayDistinct()
        try await isolateDownload()
        try await unconfirmedSaveKeepsAFileThatAppearsLater()
        try await isolateDownload()
        try await retryStartsOverAndQuarantinesTheFile()
        try await isolateDownload()
        try await removeDropsTheListEntryAndKeepsTheFile()
    }

    /// Before the fix a `download` link's `.download` answer waited forever on WebKit's failed
    /// Safe Browsing lookup, a zip the page built (`blob:`, `data:`) was cancelled by Rain, and a
    /// response conversion WebKit parked left the tab loading with no file. Runs on the production
    /// path: the saved Downloads folder (no override) and a live Shields gate.
    func testZipDownloadsStartFromLinksPageBuiltFilesAndParkedConversions() async throws {
        executionTimeAllowance = 600
        let zip = Data((0..<4096).map { UInt8($0 % 251) })
        let server = try startServer()
        func page(_ body: String) -> Data {
            Data("""
            <!doctype html><style>html,body{margin:0;height:100%}</style>\(body)
            """.utf8)
        }
        server.set("/link.html", status: 200, filename: "", body: page(#"<a id="x" href="/files/link.zip" download="named.zip">zip</a>"#), hold: false, mime: "text/html", attachment: false)
        server.set("/files/link.zip", status: 200, filename: "", body: zip, hold: false, mime: "application/zip", attachment: false)
        // Built in the page and revoked at once, as many sites do after `a.click()`.
        server.set("/blob.html", status: 200, filename: "", body: page("""
        <script>function save(){var b=new Blob([new Uint8Array(\(zip.count)).map(function(_,i){return i%251})],{type:'application/zip'});
        var a=document.createElement('a');a.href=URL.createObjectURL(b);a.download='client.zip';a.click();URL.revokeObjectURL(a.href);}</script>
        """), hold: false, mime: "text/html", attachment: false)
        let dataZip = "data:application/zip;base64,\(zip.base64EncodedString())"
        server.set("/data.html", status: 200, filename: "", body: page(#"<a id="x" href="\#(dataZip)" download="data.zip">zip</a>"#), hold: false, mime: "text/html", attachment: false)
        server.set("/files/parked.zip", status: 200, filename: "parked.zip", body: zip, hold: false, mime: "application/zip", attachment: true)

        DownloadCoordinator.shared.destinationDirectoryOverride = nil
        DownloadSettings.folderBookmark = DownloadFolder.bookmarkData(for: destination)
        EngineStore.shared.suppressEnginesForTesting = false
        EngineStore.shared.engineOverride = try XCTUnwrap(AdblockEngine(rules: "/never-matches-anything\n"))
        try await installNeutralRules()
        let log = PromptLog()
        log.allow = true
        DownloadCoordinator.shared.confirmDownload = { prompt in
            log.prompts.append(prompt)
            // A person takes a moment; a page's blob address must outlive the question.
            try? await Task.sleep(nanoseconds: 500_000_000)
            return log.allow
        }
        let list = DownloadCoordinator.shared.list
        let starts = list.started
        // A footer, so the Library button's own reading of the state is checked too.
        let footer = SidebarFooterView(frame: NSRect(x: 0, y: 0, width: 260, height: 44))
        let libraryButton = try XCTUnwrap(footer.subviews.first { $0.identifier?.rawValue == "sidebar.library" })
        var seen = Set<UUID>()
        func saved(_ name: String) async throws -> DownloadItem {
            func fresh() -> DownloadItem? {
                DownloadCoordinator.shared.list.items.first { $0.name == name && !seen.contains($0.id) }
            }
            let done = await waitUntil(timeout: 15) { fresh()?.isTerminal == true }
            XCTAssertTrue(done, "\(name) never finished; rows=\(DownloadCoordinator.shared.list.items.map { "\($0.name) \($0.phase)" }) prompts=\(log.prompts)")
            let item = try XCTUnwrap(fresh())
            seen.insert(item.id)
            XCTAssertEqual(item.phase, .completed, name)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(item.destination)), zip, name)
            return item
        }

        // A real click on a `download` link: no prompt, one request, the file saved.
        let links = openSession(isPrivate: false)
        let window = host(links)
        try await load(links, try url("/link.html"))
        _ = await waitUntil { links.webView?.isLoading == false && links.webView?.url?.path == "/link.html" }
        click(in: window)
        _ = try await links.webView?.evaluateJavaScript("document.getElementById('x').click()")
        _ = try await saved("link.zip")
        XCTAssertEqual(log.prompts, [])
        XCTAssertEqual(server.hits("/files/link.zip"), 1)
        // The zip lands in milliseconds, so the start pulses the
        // Library glyph and the landed file holds its done dot.
        XCTAssertEqual(list.started, starts + 1)
        XCTAssertEqual(list.badge, .done)
        let told = await waitUntil(timeout: 2) { libraryButton.accessibilityValue() as? String == "Download finished" }
        XCTAssertTrue(told, "the Library button said \(String(describing: libraryButton.accessibilityValue()))")

        // A zip the page built, from a script: the page's site is asked, and the file is saved.
        let built = openSession(isPrivate: false)
        _ = host(built)
        try await load(built, try url("/blob.html"))
        _ = await waitUntil { built.webView?.isLoading == false && built.webView?.url?.path == "/blob.html" }
        _ = try await built.webView?.evaluateJavaScript("save()")
        // WebKit names a file without a server name after its type; the attribute isn't readable.
        let blob = try await saved("Unknown.zip")
        XCTAssertEqual(log.prompts, ["Allow downloads from 127.0.0.1?"])
        XCTAssertEqual(blob.sourceURL.scheme, "blob")
        XCTAssertEqual(list.started, starts + 2)

        // A data address: the quarantine record names the page, not the bytes.
        let inline = openSession(isPrivate: false)
        let inlineWindow = host(inline)
        try await load(inline, try url("/data.html"))
        _ = await waitUntil { inline.webView?.isLoading == false && inline.webView?.url?.path == "/data.html" }
        click(in: inlineWindow)
        _ = try await inline.webView?.evaluateJavaScript("document.getElementById('x').click()")
        let data = try await saved("Unknown 2.zip")
        let quarantine = quarantineText(try XCTUnwrap(data.destination)) ?? ""
        XCTAssertFalse(quarantine.contains("base64"), quarantine)
        XCTAssertEqual(list.started, starts + 3)

        // A conversion WebKit parks: after the timeout the tab stops loading and Rain fetches the
        // file itself; the late conversion is cancelled, so one click saves one file.
        DownloadCoordinator.parkedConversionTimeout = 0.5
        DownloadCoordinator.doneHold = 1
        BrowserRuntime.holdResponseConversionsForTesting = true
        let parked = openSession(isPrivate: false)
        try await load(parked, try url("/files/parked.zip"))
        _ = try await saved("parked.zip")
        XCTAssertEqual(list.badge, .done)
        // A download refused at once (protection not ready) pulses too, but it has no ring, so
        // the done dot stays.
        DownloadCoordinator.shared.refuse(url: try url("/files/refused.zip"), isPrivate: false, originURL: nil,
                                          protection: DownloadProtection(), reason: DownloadShieldGate.notReadyMessage)
        XCTAssertEqual(list.started, starts + 5)
        XCTAssertEqual(list.badge, .done)
        XCTAssertEqual(server.hits("/files/parked.zip"), 2)
        let settled = await waitUntil { parked.webView?.isLoading == false }
        XCTAssertTrue(settled, "the parked tab kept loading")
        // Stop before the timeout leaves the conversion to WebKit: Rain fetches nothing itself.
        server.set("/files/stopped.zip", status: 200, filename: "stopped.zip", body: zip, hold: false, mime: "application/zip", attachment: true)
        let stopped = openSession(isPrivate: false)
        try await load(stopped, try url("/files/stopped.zip"))
        let armed = await waitUntil { stopped.runtime?.heldConversionCountForTesting == 1 }
        XCTAssertTrue(armed)
        stopped.stop()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(server.hits("/files/stopped.zip"), 1)
        XCTAssertFalse(DownloadCoordinator.shared.list.items.contains { $0.name.hasPrefix("stopped") })
        BrowserRuntime.holdResponseConversionsForTesting = false
        parked.runtime?.releaseHeldConversionsForTesting()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(DownloadCoordinator.shared.list.items.filter { $0.name.hasPrefix("parked") }.count, 1)
        XCTAssertEqual(names().filter { $0.hasPrefix("parked") }, ["parked.zip"])
        // One pulse per click: neither the parked click's late conversion nor Stop adds one.
        XCTAssertEqual(list.started, starts + 5)
        let released = await waitUntil(timeout: 5) { list.badge == .none }
        XCTAssertTrue(released, "the done dot stayed past its hold")
        let quiet = await waitUntil(timeout: 2) { libraryButton.accessibilityValue() as? String == "" }
        XCTAssertTrue(quiet)
        _ = footer
    }

    private func collisionUsesANumberedName() async throws {
        let server = try startServer()
        let body = Data("one".utf8)
        server.set("/one.bin", status: 200, filename: "name.ext", body: body, hold: false)
        server.set("/two.bin", status: 200, filename: "name.ext", body: Data("two".utf8), hold: false)
        _ = try await download(try url("/one.bin"))
        let first = try await waitForTerminal()
        guard case .completed = first.phase else {
            XCTFail("first download did not finish: \(first.phase)")
            return
        }
        XCTAssertEqual(first.destination?.lastPathComponent, "name.ext")
        let session = openSession(isPrivate: false)
        try await load(session, try url("/two.bin"))
        let secondReady = await waitUntil {
            DownloadCoordinator.shared.list.items.contains {
                $0.destination?.lastPathComponent == "name 2.ext" && $0.isTerminal
            }
        }
        XCTAssertTrue(secondReady, "names: \(names())")
        let second = try XCTUnwrap(DownloadCoordinator.shared.list.items.first {
            $0.destination?.lastPathComponent == "name 2.ext"
        })
        guard case .completed = second.phase else {
            XCTFail("second download did not finish: \(second.phase)")
            return
        }
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(second.destination)), Data("two".utf8))
        XCTAssertEqual(Set(names()), ["name.ext", "name 2.ext"])
    }

    func testPathTraversalStaysInsideTheDirectory() async throws {
        executionTimeAllowance = 60
        let server = try startServer()
        server.set("/files/payload", status: 200, filename: "../../evil", body: Data("contained".utf8), hold: false)
        _ = try await download(try url("/files/payload"))
        let item = try await waitForTerminal()
        guard case .completed = item.phase else {
            XCTFail("expected completed, got \(item.phase)")
            return
        }
        let file = try XCTUnwrap(item.destination)
        assertInside(file)
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path, destination.standardizedFileURL.path)
        XCTAssertFalse(file.lastPathComponent.contains("/"))
        XCTAssertFalse(file.lastPathComponent.hasPrefix("."))
        // The sanitizer flattens a raw traversal. WebKit may rewrite `../../evil` to `_.._evil` first.
        XCTAssertEqual(DownloadFilename.sanitized("../../evil"), "evil")
        let placed = try XCTUnwrap(DownloadFilename.fileURL(name: "evil", in: destination))
        XCTAssertEqual(placed.deletingLastPathComponent().standardizedFileURL.path, destination.standardizedFileURL.path)
        XCTAssertTrue(file.lastPathComponent == "evil" || file.lastPathComponent == "_.._evil", file.lastPathComponent)
        let parent = destination.deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("evil").path))
        XCTAssertEqual(try Data(contentsOf: file), Data("contained".utf8))
    }

    private func cancelMidTransferLeavesNoFile() async throws {
        let server = try startServer()
        server.set("/slow.bin", status: 200, filename: "slow.bin", body: Data(repeating: 0x61, count: 64 * 1024), hold: true)
        _ = try await download(try url("/slow.bin"))
        let started = await waitUntil {
            guard let item = DownloadCoordinator.shared.list.items.first else { return false }
            if item.receivedBytes > 0 { return true }
            guard let url = item.stagingURL else { return false }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return size > 0
        }
        XCTAssertTrue(started, "transfer did not start; items=\(DownloadCoordinator.shared.list.items.map { "\($0.name) \($0.phase) bytes=\($0.receivedBytes)" })")
        let item = try XCTUnwrap(DownloadCoordinator.shared.list.items.first)
        let staging = item.stagingURL
        DownloadCoordinator.shared.cancel(id: item.id)
        let cancelled = await waitUntil { item.phase == .cancelled }
        XCTAssertTrue(cancelled, "phase stayed \(item.phase)")
        XCTAssertEqual(names(), [])
        XCTAssertTrue(stagingNames().isEmpty)
        if let staging {
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        }
        XCTAssertFalse(DownloadCoordinator.shared.list.items.contains { $0.phase == .completed })
        XCTAssertNil(item.destination)
    }

    private func serverErrorFailsWithoutAFile() async throws {
        let server = try startServer()
        server.set("/error.bin", status: 500, filename: "error.bin", body: Data("nope".utf8), hold: false)
        _ = try await download(try url("/error.bin"))
        let failed = await waitUntil {
            if case .failed = DownloadCoordinator.shared.list.items.first?.phase { return true }
            return false
        }
        let item = try XCTUnwrap(DownloadCoordinator.shared.list.items.first)
        guard case .failed(let text) = item.phase else {
            XCTFail("expected failure, loading=\(failed) phase=\(item.phase) names=\(names())")
            return
        }
        XCTAssertTrue(text.contains("500"), text)
        XCTAssertEqual(names(), [])
        XCTAssertNil(item.destination)
        let row = try await waitForRow(named: "error.bin")
        XCTAssertEqual(row.state, BrowserLibraryStore.DownloadRecord.failed)
        XCTAssertNil(row.destinationPath)
        XCTAssertFalse(row.error?.isEmpty ?? true)
    }

    private func privateDownloadSavesTheFileAndSkipsTheDatabase() async throws {
        let writes = WriteCount()
        let store = try XCTUnwrap(self.store)
        DownloadCoordinator.shared.persistence = DownloadPersistence(
            record: { record in
                writes.value += 1
                try await store.recordDownload(record, privacy: .normal)
            },
            list: { try await store.downloads() },
            remove: { id in try await store.removeDownload(id: id, privacy: .normal) }
        )
        let server = try startServer()
        server.set("/files/private.bin", status: 200, filename: "private.bin", body: Data("secret".utf8), hold: false)
        _ = try await download(try url("/files/private.bin"), isPrivate: true)
        let item = try await waitForTerminal()
        guard case .completed = item.phase else {
            XCTFail("expected completed, got \(item.phase)")
            return
        }
        let file = try XCTUnwrap(item.destination)
        assertInside(file)
        XCTAssertEqual(try Data(contentsOf: file), Data("secret".utf8))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(writes.value, 0)
        let rows = try await store.downloads()
        XCTAssertTrue(rows.isEmpty)
    }

    private func blockedURLIsNotDownloaded() async throws {
        let engine = try XCTUnwrap(AdblockEngine(rules: "/blocked.bin\n"))
        EngineStore.shared.suppressEnginesForTesting = false
        EngineStore.shared.engineOverride = engine
        let server = try startServer()
        server.set("/blocked.bin", status: 200, filename: "blocked.bin", body: Data("nope".utf8), hold: false)
        let session = openSession(isPrivate: false)
        try await load(session, try url("/blocked.bin"))
        let settled = await waitUntil(timeout: 15) {
            session.runtime?.webView.isLoading == false
        }
        XCTAssertTrue(settled, "navigation did not settle")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(DownloadCoordinator.shared.list.items.isEmpty)
        XCTAssertEqual(names(), [])
    }

    func testSubframeAttachmentAsksBeforeSaving() async throws {
        executionTimeAllowance = 600
        let body = Data("secret-bytes".utf8)
        let server = try startServer()
        server.set(
            "/secret.txt",
            status: 200,
            filename: "secret.txt",
            body: body,
            hold: false,
            mime: "text/plain",
            attachment: true
        )
        let page = Data("<!doctype html><iframe src=\"/secret.txt\"></iframe>".utf8)
        server.set(
            "/page.html",
            status: 200,
            filename: "page.html",
            body: page,
            hold: false,
            mime: "text/html",
            attachment: false
        )
        let log = PromptLog()
        DownloadCoordinator.shared.confirmDownload = { prompt in
            log.prompts.append(prompt)
            return log.allow
        }
        let session = openSession(isPrivate: false)
        try await load(session, try url("/page.html?n=1"))
        let asked = await waitUntil { log.prompts.count >= 1 }
        XCTAssertTrue(asked, "iframe attachment did not ask")
        XCTAssertEqual(log.prompts, ["Allow downloads from 127.0.0.1?"])
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(DownloadCoordinator.shared.list.items.isEmpty)
        XCTAssertEqual(names(), [])

        log.allow = true
        log.prompts.removeAll()
        try await load(session, try url("/page.html?n=2"))
        let saved = try await waitForTerminal()
        guard case .completed = saved.phase else {
            XCTFail("expected completed after Allow, got \(saved.phase)")
            return
        }
        let file = try XCTUnwrap(saved.destination)
        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertEqual(log.prompts, ["Allow downloads from 127.0.0.1?"])

        log.prompts.removeAll()
        try await load(session, try url("/page.html?n=3"))
        let remembered = await waitUntil {
            DownloadCoordinator.shared.list.items.filter {
                if case .completed = $0.phase { return true }
                return false
            }.count >= 2
        }
        XCTAssertTrue(remembered, "remembered Allow did not save; prompts=\(log.prompts)")
        XCTAssertTrue(log.prompts.isEmpty)

        log.allow = false
        log.prompts.removeAll()
        let privateSession = openSession(isPrivate: true)
        try await load(privateSession, try url("/page.html?n=4"))
        let privateAsked = await waitUntil { !log.prompts.isEmpty }
        XCTAssertTrue(privateAsked, "private window did not ask")
        XCTAssertEqual(log.prompts.first, "Allow downloads from 127.0.0.1?")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(names().filter { $0.contains("secret") }.count, 2)

        try await isolateDownload()
        try await scriptedClickAsksAndARealClickSaves()
        try await isolateDownload()
        try await restoredTabAttachmentAsksBeforeSaving()
        try await isolateDownload()
        try await privateDownloadSavesTheFileAndSkipsTheDatabase()
    }

    private func retryBeforeTheEngineLoadsDoesNotFetchABlockedURL() async throws {
        let server = try startServer()
        server.set("/blocked.bin", status: 500, filename: "blocked.bin", body: Data("nope".utf8), hold: false)
        _ = try await download(try url("/blocked.bin"))
        let item = try await waitForTerminal()
        guard case .failed = item.phase else {
            XCTFail("expected a failed row to retry, got \(item.phase)")
            return
        }
        let seen = server.hits("/blocked.bin")
        XCTAssertGreaterThan(seen, 0)
        item.originWebView = nil
        EngineStore.shared.engineOverride = try XCTUnwrap(AdblockEngine(rules: "/blocked.bin\n"))
        EngineStore.shared.suppressEnginesForTesting = false
        EngineStore.shared.withholdEnginesForTesting = true
        DownloadShieldGate.readinessTimeout = 0
        DownloadCoordinator.shared.retry(id: item.id)
        let settled = await waitUntil { item.isTerminal }
        XCTAssertTrue(settled, "retry did not finish; phase=\(item.phase)")
        guard case .failed(let text) = item.phase else {
            XCTFail("expected protection to refuse the retry, got \(item.phase)")
            return
        }
        XCTAssertEqual(text, DownloadShieldGate.notReadyMessage)
        XCTAssertEqual(server.hits("/blocked.bin"), seen)
        XCTAssertNil(item.destination)
        XCTAssertEqual(names(), [])
    }

    private func privateShieldsBlockARedirectTarget() async throws {
        try await installNeutralRules()
        var off = SiteShieldSettings.defaults(for: "127.0.0.1")
        off.shieldsEnabled = false
        SiteShields.setShields(off, forHost: "127.0.0.1")
        let session = openSession(isPrivate: true)
        var on = SiteShieldSettings.defaults(for: "127.0.0.1")
        on.shieldsEnabled = true
        SiteShields.setShields(on, forHost: "127.0.0.1", context: session.browsingContext)
        EngineStore.shared.engineOverride = try XCTUnwrap(AdblockEngine(rules: "/blocked.bin\n"))
        EngineStore.shared.suppressEnginesForTesting = false
        EngineStore.shared.withholdEnginesForTesting = false
        let server = try startServer()
        let target = "http://127.0.0.1:\(server.port)/blocked.bin"
        server.set(
            "/go.bin",
            status: 302,
            filename: "go.bin",
            body: Data(),
            hold: false,
            mime: "text/plain",
            attachment: false,
            redirect: target
        )
        server.set("/blocked.bin", status: 200, filename: "blocked.bin", body: Data("nope".utf8), hold: false)
        var prompted = false
        DownloadCoordinator.shared.confirmDownload = { _ in
            prompted = true
            return true
        }
        let ready = await waitUntil { session.runtime?.protectionReady == true }
        XCTAssertTrue(ready, "protection rules did not attach")
        session.downloadLinkedFile(at: try url("/go.bin"))
        let settled = await waitUntil(timeout: 15) {
            DownloadCoordinator.shared.list.items.contains { $0.isTerminal }
        }
        XCTAssertTrue(settled, "redirect download did not finish; hits go=\(server.hits("/go.bin")) blocked=\(server.hits("/blocked.bin"))")
        let item = try XCTUnwrap(DownloadCoordinator.shared.list.items.first { $0.isTerminal })
        guard case .failed(let text) = item.phase else {
            XCTFail("expected the redirect to be blocked, got \(item.phase)")
            return
        }
        XCTAssertTrue(text.localizedCaseInsensitiveContains("blocked"), text)
        XCTAssertGreaterThan(server.hits("/go.bin"), 0)
        XCTAssertEqual(server.hits("/blocked.bin"), 0)
        XCTAssertNil(item.destination)
        XCTAssertEqual(names(), [])
        XCTAssertFalse(prompted)
    }

    private func scriptedClickAsksAndARealClickSaves() async throws {
        let body = Data("clicked-bytes".utf8)
        let server = try startServer()
        server.set(
            "/files/note.txt",
            status: 200,
            filename: "note.txt",
            body: body,
            hold: false,
            mime: "text/plain",
            attachment: true
        )
        let scripted = Data("""
        <!doctype html><a id="dl" href="/files/note.txt">file</a>
        <script>setTimeout(function(){ document.getElementById("dl").click(); }, 250);</script>
        """.utf8)
        server.set(
            "/scripted.html",
            status: 200,
            filename: "scripted.html",
            body: scripted,
            hold: false,
            mime: "text/html",
            attachment: false
        )
        let manual = Data(#"<!doctype html><a id="dl" href="/files/note.txt">file</a>"#.utf8)
        server.set(
            "/manual.html",
            status: 200,
            filename: "manual.html",
            body: manual,
            hold: false,
            mime: "text/html",
            attachment: false
        )
        let log = PromptLog()
        DownloadCoordinator.shared.confirmDownload = { prompt in
            log.prompts.append(prompt)
            return false
        }
        let session = openSession(isPrivate: false)
        try await load(session, try url("/scripted.html"))
        let asked = await waitUntil { !log.prompts.isEmpty }
        XCTAssertTrue(asked, "scripted click did not ask")
        XCTAssertTrue(
            log.prompts.allSatisfy { $0 == "Allow downloads from 127.0.0.1?" },
            "prompts=\(log.prompts)"
        )
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(DownloadCoordinator.shared.list.items.isEmpty)
        XCTAssertEqual(names(), [])

        log.prompts.removeAll()
        let window = host(session)
        try await load(session, try url("/manual.html"))
        let settled = await waitUntil {
            session.webView?.isLoading == false && session.webView?.url?.path == "/manual.html"
        }
        XCTAssertTrue(settled, "manual page did not commit")
        click(in: window)
        XCTAssertTrue(DownloadUserGesture.isRecent(in: window))
        let webView = try XCTUnwrap(session.webView)
        _ = try await webView.evaluateJavaScript("document.getElementById('dl').click()")
        let item = try await waitForTerminal()
        guard case .completed = item.phase else {
            XCTFail("expected the real click to save, got \(item.phase); prompts=\(log.prompts)")
            return
        }
        let file = try XCTUnwrap(item.destination)
        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertTrue(log.prompts.isEmpty, "real click asked: \(log.prompts)")
    }

    func testRestoredIframeRetryKeepsTheParentShields() async throws {
        executionTimeAllowance = 600
        try await installNeutralRules()
        var parent = SiteShieldSettings.defaults(for: "127.0.0.1")
        parent.shieldsEnabled = true
        parent.adsLevel = .aggressive
        SiteShields.setShields(parent, forHost: "127.0.0.1")
        var child = SiteShieldSettings.defaults(for: "localhost")
        child.shieldsEnabled = false
        child.adsLevel = .standard
        SiteShields.setShields(child, forHost: "localhost")
        EngineStore.shared.engineOverride = try XCTUnwrap(AdblockEngine(rules: "/blocked.bin\n"))
        EngineStore.shared.suppressEnginesForTesting = false
        EngineStore.shared.withholdEnginesForTesting = false
        let server = try startServer()
        let childURL = try url("/child.bin", host: "localhost")
        let parentPage = Data("<!doctype html><p>parent</p>".utf8)
        server.set(
            "/parent.html",
            status: 200,
            filename: "parent.html",
            body: parentPage,
            hold: false,
            mime: "text/html",
            attachment: false
        )
        server.set("/child.bin", status: 500, filename: "child.bin", body: Data("nope".utf8), hold: false)
        server.set("/blocked.bin", status: 200, filename: "blocked.bin", body: Data("secret".utf8), hold: false)
        let log = PromptLog()
        DownloadCoordinator.shared.confirmDownload = { prompt in
            log.prompts.append(prompt)
            return true
        }
        let session = openSession(isPrivate: false)
        try await load(session, try url("/parent.html"))
        let committed = await waitUntil {
            session.webView?.isLoading == false && session.webView?.url?.path == "/parent.html"
        }
        XCTAssertTrue(committed, "parent page did not commit")
        let webView = try XCTUnwrap(session.webView)
        let iframe = "<iframe src=\"\(childURL.absoluteString)\"></iframe>"
        _ = try await webView.evaluateJavaScript(
            "document.body.insertAdjacentHTML('beforeend', '\(iframe)')"
        )
        let failed = try await waitForTerminal()
        guard case .failed(let firstError) = failed.phase else {
            XCTFail("expected the iframe download to fail, got \(failed.phase); prompts=\(log.prompts)")
            return
        }
        XCTAssertFalse(firstError.localizedCaseInsensitiveContains("blocked"), firstError)
        XCTAssertEqual(failed.sourceURL.host, "localhost")
        XCTAssertTrue(failed.protection.settings.shieldsEnabled)
        XCTAssertEqual(failed.protection.settings.host, "127.0.0.1")
        XCTAssertEqual(failed.protection.settings.adsLevel, .aggressive)
        XCTAssertFalse(SiteShields.resolved(for: childURL, context: nil).shieldsEnabled)
        XCTAssertEqual(log.prompts, ["Allow downloads from localhost?"])
        let row = try await waitForRow(named: failed.name)
        XCTAssertEqual(row.initiatingHost, "127.0.0.1")
        XCTAssertEqual(row.shieldsEnabled, true)
        XCTAssertEqual(row.adsLevel, SiteShieldSettings.AdsLevel.aggressive.rawValue)
        let blockedBefore = server.hits("/blocked.bin")
        let target = try url("/blocked.bin", host: "localhost").absoluteString
        server.set(
            "/child.bin",
            status: 302,
            filename: "child.bin",
            body: Data(),
            hold: false,
            mime: "text/plain",
            attachment: false,
            redirect: target
        )
        await DownloadCoordinator.shared.restoreSavedDownloadsForTesting()
        let restored = try XCTUnwrap(DownloadCoordinator.shared.list.items.first { $0.id == failed.id })
        XCTAssertEqual(restored.protection.settings.host, "127.0.0.1")
        XCTAssertTrue(restored.protection.settings.shieldsEnabled)
        XCTAssertEqual(restored.protection.settings.adsLevel, .aggressive)
        XCTAssertTrue(restored.protection.blockingEnabled)
        DownloadCoordinator.shared.retry(id: restored.id)
        let settled = await waitUntil(timeout: 15) { restored.isTerminal }
        XCTAssertTrue(settled, "retry did not finish; phase=\(restored.phase)")
        guard case .failed(let text) = restored.phase else {
            XCTFail("expected the restored retry to stay blocked, got \(restored.phase)")
            return
        }
        XCTAssertTrue(text.localizedCaseInsensitiveContains("blocked"), text)
        XCTAssertEqual(server.hits("/blocked.bin"), blockedBefore)
        XCTAssertNil(restored.destination)
        XCTAssertEqual(names(), [])

        try await isolateDownload()
        try await blockedURLIsNotDownloaded()
        try await isolateDownload()
        try await retryBeforeTheEngineLoadsDoesNotFetchABlockedURL()
        try await isolateDownload()
        try await privateShieldsBlockARedirectTarget()
        try await isolateDownload()
        try await olderDownloadRowRetriesWithShieldsOn()
    }

    private func olderDownloadRowRetriesWithShieldsOn() async throws {
        var off = SiteShieldSettings.defaults(for: "127.0.0.1")
        off.shieldsEnabled = false
        off.adsLevel = .aggressive
        SiteShields.setShields(off, forHost: "127.0.0.1")
        let source = try XCTUnwrap(URL(string: "http://127.0.0.1/old.bin"))
        try await store.recordDownload(
            BrowserLibraryStore.DownloadRecord(
                id: UUID(),
                name: "old.bin",
                sourceURL: source,
                destinationPath: nil,
                destinationBookmark: nil,
                date: Date(),
                state: BrowserLibraryStore.DownloadRecord.failed,
                error: "stopped",
                initiatingHost: nil,
                shieldsEnabled: nil,
                adsLevel: nil
            ),
            privacy: .normal
        )
        await DownloadCoordinator.shared.restoreSavedDownloadsForTesting()
        let item = try XCTUnwrap(DownloadCoordinator.shared.list.items.first { $0.name == "old.bin" })
        XCTAssertTrue(item.protection.blockingEnabled)
        XCTAssertTrue(item.protection.settings.shieldsEnabled)
        XCTAssertEqual(item.protection.settings.adsLevel, .standard)
        XCTAssertFalse(SiteShields.resolved(for: source, context: nil).shieldsEnabled)
    }

    private func retryStartsOverAndQuarantinesTheFile() async throws {
        let server = try startServer()
        server.set("/again.bin", status: 500, filename: "again.bin", body: Data("nope".utf8), hold: false)
        _ = try await download(try url("/again.bin"))
        let item = try await waitForTerminal()
        guard case .failed = item.phase else {
            XCTFail("expected the first try to fail, got \(item.phase)")
            return
        }
        // A run with nothing saved leaves no done dot, and a retry continues the row it was asked
        // from, so it doesn't pulse again (mac-download-feedback).
        let list = DownloadCoordinator.shared.list
        XCTAssertEqual(list.badge, .none)
        let starts = list.started
        let body = Data("started-over".utf8)
        server.set("/again.bin", status: 200, filename: "again.bin", body: body, hold: false)
        DownloadCoordinator.shared.retry(id: item.id)
        let settled = await waitUntil { item.isTerminal }
        XCTAssertTrue(settled, "retry did not finish; phase=\(item.phase)")
        guard case .completed = item.phase else {
            XCTFail("expected a completed retry, got \(item.phase)")
            return
        }
        XCTAssertEqual(list.started, starts)
        XCTAssertEqual(list.badge, .done)
        let file = try XCTUnwrap(item.destination)
        XCTAssertEqual(file.lastPathComponent, "again.bin")
        XCTAssertEqual(try Data(contentsOf: file), body)
        let quarantine = quarantineText(file)
        XCTAssertTrue(quarantine?.contains("Rain") == true, "quarantine was \(quarantine ?? "missing")")
    }

    private func failedTransferKeepsTheExistingFile() async throws {
        let existing = destination.appendingPathComponent("report.bin")
        try Data("keep".utf8).write(to: existing)
        let server = try startServer()
        server.set(
            "/report.bin",
            status: 200,
            filename: "report.bin",
            body: Data("new-bytes".utf8),
            hold: false,
            failAfterBody: true
        )
        _ = try await download(try url("/report.bin"))
        let item = try await waitForTerminal()
        guard case .failed = item.phase else {
            XCTFail("expected the transfer to fail, got \(item.phase)")
            return
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertEqual(names(), ["report.bin"])
        XCTAssertNil(item.destination)
        XCTAssertTrue(stagingNames().isEmpty)
    }

    private func replaceKeepsTheOriginalWhenTheTransferFails() async throws {
        let existing = destination.appendingPathComponent("report.bin")
        try Data("keep".utf8).write(to: existing)
        DownloadCoordinator.shared.chooseDestination = { _, _ in existing }
        let server = try startServer()
        server.set(
            "/replace.bin",
            status: 200,
            filename: "report.bin",
            body: Data("new-bytes".utf8),
            hold: false,
            failAfterBody: true
        )
        _ = try await download(try url("/replace.bin"))
        let item = try await waitForTerminal()
        guard case .failed = item.phase else {
            XCTFail("expected the replacement transfer to fail, got \(item.phase)")
            return
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertEqual(names(), ["report.bin"])
        XCTAssertNil(item.destination)
        XCTAssertTrue(stagingNames().isEmpty)
    }

    private func caseInsensitiveNamesStayDistinct() async throws {
        let server = try startServer()
        let body = Data(repeating: 0x62, count: 32 * 1024)
        server.set("/lower.bin", status: 200, filename: "report.bin", body: body, hold: true)
        server.set("/upper.bin", status: 200, filename: "REPORT.bin", body: body, hold: true)
        _ = try await download(try url("/lower.bin"))
        let second = openSession(isPrivate: false)
        try await load(second, try url("/upper.bin"))
        let ready = await waitUntil {
            DownloadCoordinator.shared.list.items.compactMap(\.finalURL).count >= 2
        }
        let finals = DownloadCoordinator.shared.list.items.compactMap { $0.finalURL?.lastPathComponent }
        XCTAssertTrue(ready, "reserved names: \(finals)")
        XCTAssertEqual(finals.count, 2, "\(finals)")
        XCTAssertEqual(Set(finals.map { $0.lowercased() }).count, 2, "\(finals)")
    }

    private func removeDropsTheListEntryAndKeepsTheFile() async throws {
        let body = Data("stay".utf8)
        let server = try startServer()
        server.set("/stay.bin", status: 200, filename: "stay.bin", body: body, hold: false)
        _ = try await download(try url("/stay.bin"))
        let item = try await waitForTerminal()
        guard case .completed = item.phase else {
            XCTFail("expected completed, got \(item.phase)")
            return
        }
        let file = try XCTUnwrap(item.destination)
        _ = try await waitForRow(named: "stay.bin")
        DownloadCoordinator.shared.remove(id: item.id)
        XCTAssertTrue(DownloadCoordinator.shared.list.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), body)
        var empty = false
        for _ in 0..<40 {
            if try await store.downloads().isEmpty {
                empty = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(empty, "database row remained")
        XCTAssertEqual(try Data(contentsOf: file), body)
    }

    func testCancelBeforeFinishStaysCancelled() async throws {
        executionTimeAllowance = 600
        let server = try startServer()
        server.set("/slow.bin", status: 200, filename: "slow.bin", body: Data(repeating: 0x63, count: 64 * 1024), hold: true)
        _ = try await download(try url("/slow.bin"))
        let started = await waitUntil {
            guard let item = DownloadCoordinator.shared.list.items.first else { return false }
            return item.transfer != nil && item.stagingURL != nil
        }
        XCTAssertTrue(started, "transfer was not bound")
        let item = try XCTUnwrap(DownloadCoordinator.shared.list.items.first)
        let staging = try XCTUnwrap(item.stagingURL)
        let transfer = try XCTUnwrap(item.transfer)
        DownloadCoordinator.shared.cancel(id: item.id)
        DownloadCoordinator.shared.downloadDidFinish(transfer)
        XCTAssertEqual(item.phase, .cancelled)
        XCTAssertNil(item.destination)
        // Removal is awaited, not asserted synchronously: WebKit's networking process
        // materializes the staging file, and under load it can do so after the
        // coordinator's discard in finish(). WebKit's cancel teardown then removes it.
        let stagingRemoved = await waitUntil(timeout: 5) {
            !FileManager.default.fileExists(atPath: staging.path)
        }
        XCTAssertTrue(stagingRemoved, "staging file remained at \(staging.path)")
        XCTAssertEqual(names(), [])
        DownloadCoordinator.shared.downloadDidFinish(transfer)
        XCTAssertEqual(item.phase, .cancelled)
        XCTAssertNil(item.destination)

        try await isolateDownload()
        try await cancelMidTransferLeavesNoFile()
        try await isolateDownload()
        try await serverErrorFailsWithoutAFile()
        try await isolateDownload()
        try await failedTransferKeepsTheExistingFile()
        try await isolateDownload()
        try await replaceKeepsTheOriginalWhenTheTransferFails()
        try await isolateDownload()
        try await retryAfterRelaunchCanBeCancelled()
    }

    private func restoredTabAttachmentAsksBeforeSaving() async throws {
        let body = Data("restored-attachment".utf8)
        let server = try startServer()
        server.set(
            "/files/restored.bin",
            status: 200,
            filename: "restored.bin",
            body: body,
            hold: false,
            mime: "text/plain",
            attachment: true
        )
        let log = PromptLog()
        DownloadCoordinator.shared.confirmDownload = { prompt in
            log.prompts.append(prompt)
            return false
        }
        let session = BrowserSession(
            committedURL: try url("/files/restored.bin"),
            browsingContext: BrowsingContext(mode: .normal),
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            }
        )
        sessions.append(session)
        session.activate()
        let asked = await waitUntil { !log.prompts.isEmpty }
        XCTAssertTrue(asked, "restored attachment did not ask; prompts=\(log.prompts)")
        XCTAssertEqual(log.prompts, ["Allow downloads from 127.0.0.1?"])
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(DownloadCoordinator.shared.list.items.isEmpty)
        XCTAssertEqual(names(), [])
    }

    private func retryAfterRelaunchCanBeCancelled() async throws {
        let server = try startServer()
        server.set("/error.bin", status: 500, filename: "error.bin", body: Data("nope".utf8), hold: false)
        _ = try await download(try url("/error.bin"))
        let failed = try await waitForTerminal()
        guard case .failed = failed.phase else {
            XCTFail("expected a failed row to restore, got \(failed.phase)")
            return
        }
        _ = try await waitForRow(named: "error.bin")
        await DownloadCoordinator.shared.restoreSavedDownloadsForTesting()
        let item = try XCTUnwrap(DownloadCoordinator.shared.list.items.first { $0.name == "error.bin" })
        guard case .failed = item.phase else {
            XCTFail("expected the restored row to stay failed, got \(item.phase)")
            return
        }
        DownloadCoordinator.shared.retry(id: item.id)
        DownloadCoordinator.shared.cancel(id: item.id)
        XCTAssertEqual(item.phase, .cancelled)
        DownloadCoordinator.shared.remove(id: item.id)
        XCTAssertFalse(DownloadCoordinator.shared.list.items.contains { $0.id == item.id })
        var gone = false
        for _ in 0..<40 {
            if try await store.downloads().isEmpty {
                gone = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(gone, "cancelled row remained in the database")
    }

    private func unconfirmedSaveKeepsAFileThatAppearsLater() async throws {
        let body = Data("fresh-bytes".utf8)
        let occupant = Data("occupant".utf8)
        let chosen = destination.appendingPathComponent("name.ext")
        let server = try startServer()
        server.set(
            "/held.ext",
            status: 200,
            filename: "name.ext",
            body: body,
            hold: false,
            deferBody: true
        )
        var chose = false
        DownloadCoordinator.shared.chooseDestination = { _, folder in
            chose = true
            return folder.appendingPathComponent("name.ext")
        }
        _ = try await download(try url("/held.ext"))
        let started = await waitUntil {
            chose && DownloadCoordinator.shared.list.items.first?.stagingURL != nil
        }
        XCTAssertTrue(started, "save did not return; items=\(DownloadCoordinator.shared.list.items.map(\.phase))")
        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path))
        try occupant.write(to: chosen)
        server.finishHeld()
        let item = try await waitForTerminal()
        guard case .completed = item.phase else {
            XCTFail("expected completed, got \(item.phase)")
            return
        }
        XCTAssertEqual(try Data(contentsOf: chosen), occupant)
        let saved = try XCTUnwrap(item.destination)
        XCTAssertEqual(saved.lastPathComponent, "name 2.ext")
        XCTAssertEqual(try Data(contentsOf: saved), body)
        XCTAssertEqual(names(), ["name 2.ext", "name.ext"])
    }

    /// Clears the shared list and destination between steps that cannot share a download.
    private func isolateDownload() async throws {
        for session in sessions {
            session.close()
        }
        sessions = []
        server?.stop()
        server = nil
        DownloadCoordinator.shared.resetForTesting()
        DownloadCoordinator.shared.testing = true
        DownloadCoordinator.shared.destinationDirectoryOverride = destination
        DownloadCoordinator.shared.confirmDownload = { prompt in
            XCTFail("unexpected download prompt: \(prompt)")
            return false
        }
        installPersistence()
        if let store {
            for row in try await store.downloads() {
                try await store.removeDownload(id: row.id, privacy: .normal)
            }
        }
        EngineStore.shared.engineOverride = nil
        EngineStore.shared.suppressEnginesForTesting = true
        EngineStore.shared.withholdEnginesForTesting = false
        DownloadShieldGate.readinessTimeout = 5
        SiteShields.install(MemorySiteShieldSettingsStore())
        DownloadSettings.askWhereToSave = false
        if let files = try? FileManager.default.contentsOfDirectory(
            at: destination,
            includingPropertiesForKeys: nil
        ) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func installPersistence() {
        let store = store!
        DownloadCoordinator.shared.persistence = DownloadPersistence(
            record: { try await store.recordDownload($0, privacy: .normal) },
            list: { try await store.downloads() },
            remove: { try await store.removeDownload(id: $0, privacy: .normal) }
        )
    }

    private func startServer() throws -> DownloadServer {
        let server = try DownloadServer()
        self.server = server
        return server
    }

    private func url(_ path: String, host: String = "127.0.0.1") throws -> URL {
        try XCTUnwrap(URL(string: "http://\(host):\(try XCTUnwrap(server).port)\(path)"))
    }

    private func host(_ session: BrowserSession) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.webView
        WindowOrdering.orderFrontRegardless(window)
        windows.append(window)
        return window
    }

    private func click(in window: NSWindow) {
        XCTAssertNotEqual(window.windowNumber, 0)
        let location = NSPoint(x: 12, y: 12)
        func mouse(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type,
                location: location,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        }
        guard let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp) else {
            XCTFail("could not build a click")
            return
        }
        window.sendEvent(down)
        window.sendEvent(up)
    }

    private func download(_ url: URL, isPrivate: Bool = false) async throws -> BrowserSession {
        let session = openSession(isPrivate: isPrivate)
        try await load(session, url)
        return session
    }

    private func openSession(isPrivate: Bool) -> BrowserSession {
        let session = BrowserSession(
            browsingContext: BrowsingContext(mode: isPrivate ? .privateBrowsing : .normal),
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            }
        )
        sessions.append(session)
        session.activate()
        return session
    }

    private func load(_ session: BrowserSession, _ url: URL) async throws {
        let ready = await waitUntil { session.runtime?.protectionReady == true }
        XCTAssertTrue(ready, "protection rules did not attach")
        session.addressText = url.absoluteString
        session.submitAddress()
    }

    private func waitForTerminal(timeout: Double = 20) async throws -> DownloadItem {
        let found = await waitUntil(timeout: timeout) {
            DownloadCoordinator.shared.list.items.contains { $0.isTerminal }
        }
        XCTAssertTrue(found, "no terminal download; \(DownloadCoordinator.shared.list.items.map { "\($0.name) \($0.phase)" })")
        return try XCTUnwrap(DownloadCoordinator.shared.list.items.first { $0.isTerminal })
    }

    private func waitForRow(named name: String) async throws -> BrowserLibraryStore.DownloadRecord {
        for _ in 0..<80 {
            if let row = try await store.downloads().first(where: { $0.name == name }) {
                return row
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let rows = try await store.downloads()
        XCTFail("missing row \(name); rows=\(rows.map(\.name))")
        throw MissingRow()
    }

    private func waitUntil(timeout: Double = 20, _ predicate: () -> Bool) async -> Bool {
        let attempts = Int(timeout / 0.05)
        for _ in 0..<attempts {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return predicate()
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()
    }

    private func stagingNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? [])
            .filter { $0.hasPrefix(".rain-") && $0.hasSuffix(".download") }
    }

    private func installNeutralRules() async throws {
        let directory = root.appendingPathComponent("rules", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        let json = """
        [{"trigger":{"url-filter":"rain-download-test-never"},"action":{"type":"block"}}]
        """
        let list: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: "rain-download-test", encodedContentRuleList: json) { list, error in
                if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(throwing: error ?? MissingRow())
                }
            }
        }
        RuleListStore.shared.installForTesting(standard: [list])
    }

    private func assertInside(_ file: URL) {
        let folder = destination.standardizedFileURL.path
        let path = file.standardizedFileURL.path
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        XCTAssertTrue(path.hasPrefix(prefix), path)
    }

    private func quarantineText(_ file: URL) -> String? {
        file.withUnsafeFileSystemRepresentation { path -> String? in
            guard let path else { return nil }
            let size = getxattr(path, "com.apple.quarantine", nil, 0, 0, 0)
            guard size > 0 else { return nil }
            var buffer = [UInt8](repeating: 0, count: size)
            let read = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return getxattr(path, "com.apple.quarantine", base, raw.count, 0, 0)
            }
            guard read > 0 else { return nil }
            return String(decoding: buffer.prefix(read), as: UTF8.self)
        }
    }
}

private struct MissingRow: Error {}

private final class WriteCount: @unchecked Sendable {
    var value = 0
}

private final class PromptLog: @unchecked Sendable {
    var prompts: [String] = []
    var allow = false
}

/// One loopback origin. A held route sends its body and then keeps the socket open.
private final class DownloadServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var hitCounts: [String: Int] = [:]
    private var clients: [Int32] = []
    private var stopped = false
    private var finishHeldConnections = false

    struct Route {
        var status: Int
        var filename: String
        var body: Data
        var hold: Bool
        var mime: String
        var attachment: Bool
        var redirect: String?
        var failAfterBody: Bool
        /// Headers go out immediately. The body follows `finishHeld()`, so the bytes stay exact.
        var deferBody: Bool
    }

    func set(
        _ path: String,
        status: Int,
        filename: String,
        body: Data,
        hold: Bool,
        mime: String = "application/octet-stream",
        attachment: Bool = true,
        redirect: String? = nil,
        failAfterBody: Bool = false,
        deferBody: Bool = false
    ) {
        lock.lock()
        routes[path] = Route(
            status: status,
            filename: filename,
            body: body,
            hold: hold,
            mime: mime,
            attachment: attachment,
            redirect: redirect,
            failAfterBody: failAfterBody,
            deferBody: deferBody
        )
        lock.unlock()
    }

    func hits(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return hitCounts[path] ?? 0
    }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EPERM)
        }
        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        self.fd = fd
        port = UInt16(bigEndian: boundAddress.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    /// Completes sockets that are waiting out a held body.
    func finishHeld() {
        lock.lock()
        finishHeldConnections = true
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        let open = clients
        clients.removeAll()
        lock.unlock()
        if already { return }
        for client in open {
            shutdown(client, SHUT_RDWR)
            close(client)
        }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    private func serve() {
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { return }
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            lock.lock()
            let doneAfter = stopped
            if !doneAfter {
                clients.append(client)
            }
            lock.unlock()
            if doneAfter {
                close(client)
                return
            }
            Thread { [weak self] in self?.handle(client) }.start()
        }
    }

    private func handle(_ client: Int32) {
        defer { finish(client) }
        var yes: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        let request = readRequest(client)
        let path = requestPath(request)
        lock.lock()
        hitCounts[path, default: 0] += 1
        let route = routes[path]
        lock.unlock()
        guard let route else {
            _ = writeAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        if let redirect = route.redirect {
            let header = [
                "HTTP/1.1 \(route.status) Found",
                "Location: \(redirect)",
                "Content-Length: 0",
                "Cache-Control: no-store",
                "Connection: close",
                "",
                "",
            ].joined(separator: "\r\n")
            _ = writeAll(client, Data(header.utf8))
            return
        }
        let length = route.failAfterBody ? route.body.count + 100_000 : (route.hold ? route.body.count + 2_000_000 : route.body.count)
        let reason = route.status == 500 ? "Internal Server Error" : "OK"
        var lines = [
            "HTTP/1.1 \(route.status) \(reason)",
            "Content-Type: \(route.mime)",
            "Content-Length: \(length)",
        ]
        if route.attachment {
            lines.append("Content-Disposition: attachment; filename=\"\(route.filename)\"")
        }
        lines.append("Cache-Control: no-store")
        lines.append("Connection: close")
        lines.append("")
        lines.append("")
        let header = lines.joined(separator: "\r\n")
        if route.deferBody {
            guard writeAll(client, Data(header.utf8)) else { return }
            while true {
                lock.lock()
                let done = stopped
                let finish = finishHeldConnections
                lock.unlock()
                if done { return }
                if finish { break }
                usleep(20_000)
            }
            _ = writeAll(client, route.body)
            return
        }
        guard writeAll(client, Data(header.utf8) + route.body) else { return }
        if route.failAfterBody { return }
        guard route.hold else { return }
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { return }
            usleep(50_000)
        }
    }

    private func finish(_ client: Int32) {
        lock.lock()
        let known = clients.contains(client)
        clients.removeAll { $0 == client }
        lock.unlock()
        if known {
            close(client)
        }
    }

    private func readRequest(_ client: Int32) -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 8192 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
            if data.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func requestPath(_ request: String) -> String {
        let line = request.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        let target = String(parts[1])
        if let query = target.firstIndex(of: "?") {
            return String(target[..<query])
        }
        return target
    }

    private func writeAll(_ client: Int32, _ data: Data) -> Bool {
        var sent = 0
        let bytes = [UInt8](data)
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return write(client, base.advanced(by: sent), bytes.count - sent)
            }
            if count <= 0 { return false }
            sent += count
        }
        return true
    }
}
