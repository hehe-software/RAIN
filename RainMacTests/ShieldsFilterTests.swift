// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class ShieldsFilterTests: XCTestCase {
    private var directory: URL!
    private var browserRoot: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-shields-\(UUID().uuidString)", isDirectory: true)
        browserRoot = directory.appendingPathComponent("Browser", isDirectory: true)
        try FileManager.default.createDirectory(at: browserRoot, withIntermediateDirectories: true)
        BrowserFilterStorage.rootOverride = browserRoot
        clearCustomLists()
        LiveContentRules.shared.clearPublishedGeneration()
        RuleListStore.shared.resetForTesting()
        ContentRuleListIO.suppressLookUp = []
        CompiledRuleIndex.failNextSave = false
        FilterCompiler.failNextListCompile = []
        FilterCompiler.blockFloorOverride = nil
        EngineStore.shared.beforePublish = nil
        EngineStore.shared.beforeCorrection = nil
        EngineStore.shared.beforeAssign = nil
        EngineStore.shared.engineOverride = nil
        StubHTTP.lock.lock()
        StubHTTP.handler = nil
        StubHTTP.lock.unlock()
    }

    override func tearDownWithError() throws {
        if let browserRoot {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: browserRoot.path)
            try? FileManager.default.setAttributes(
                [.immutable: false, .posixPermissions: 0o644],
                ofItemAtPath: AdblockResources.recordURL.path
            )
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644],
                ofItemAtPath: AdblockResources.corruptRecordURL.path
            )
        }
        clearCustomLists()
        BrowserFilterStorage.rootOverride = nil
        ContentRuleListIO.storeOverride = nil
        ContentRuleListIO.suppressLookUp = []
        CompiledRuleIndex.failNextSave = false
        FilterCompiler.failNextListCompile = []
        FilterCompiler.blockFloorOverride = nil
        EngineStore.shared.beforePublish = nil
        EngineStore.shared.beforeCorrection = nil
        EngineStore.shared.beforeAssign = nil
        EngineStore.shared.engineOverride = nil
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        StubHTTP.lock.lock()
        StubHTTP.handler = nil
        StubHTTP.lock.unlock()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testVerifyAcceptsASignatureAndRejectsTampering() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let resources = Self.resourcePayload("alpha")

        let verified = try AdblockResources.verify(
            document: try Self.signed(resources, key: key, version: 7),
            publicKeyBase64: publicKey
        )
        XCTAssertEqual(verified.version, 7)
        XCTAssertEqual(verified.payload, resources)

        var tampered = try JSONSerialization.jsonObject(with: try Self.signed(resources, key: key, version: 7)) as! [String: Any]
        tampered["payload"] = Self.resourcePayload("tampered").base64EncodedString()
        XCTAssertThrowsError(
            try AdblockResources.verify(
                document: try JSONSerialization.data(withJSONObject: tampered),
                publicKeyBase64: publicKey
            )
        ) { XCTAssertEqual($0 as? AdblockResources.VerifyError, .badSignature) }

        let other = Curve25519.Signing.PrivateKey()
        XCTAssertThrowsError(
            try AdblockResources.verify(document: try Self.signed(resources, key: other, version: 7), publicKeyBase64: publicKey)
        ) { XCTAssertEqual($0 as? AdblockResources.VerifyError, .badSignature) }

        let notResources = Data(#"{"name":"x"}"#.utf8)
        XCTAssertThrowsError(
            try AdblockResources.verify(document: try Self.signed(notResources, key: key, version: 7), publicKeyBase64: publicKey)
        ) { XCTAssertEqual($0 as? AdblockResources.VerifyError, .invalidResources) }

        XCTAssertThrowsError(
            try AdblockResources.verify(document: Data("garbage".utf8), publicKeyBase64: publicKey)
        ) { XCTAssertEqual($0 as? AdblockResources.VerifyError, .malformedDocument) }
    
        try stepEmbeddedKeyAndBundleAreValid()
}

    private func stepMismatchedLegacyPairIsRemovedAtStartup() async throws {
        try resetFilterSandbox()
        let payload = Self.resourcePayload("legacy-payload-v5")
        try payload.write(to: AdblockResources.storedURL, options: .atomic)
        let meta = AdblockResourcesMeta(version: 3, etag: "\"v3\"", fetched: Date(timeIntervalSince1970: 10), bytes: payload.count)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(meta).write(to: AdblockResources.metaURL, options: .atomic)

        let coordinator = BrowserFilterCoordinator()
        coordinator.startCriticalOverride = {}
        await coordinator.start()
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.storedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.metaURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let current = try XCTUnwrap(AdblockResources.currentJSON())
        XCTAssertEqual(current, bundled)
        XCTAssertFalse(current.contains("legacy-payload-v5"))
    }

    private func stepEmbeddedKeyAndBundleAreValid() throws {
        try resetFilterSandbox()
        let raw = try XCTUnwrap(Data(base64Encoded: AdblockResources.publicKeyBase64))
        XCTAssertNoThrow(try Curve25519.Signing.PublicKey(rawRepresentation: raw))
        let bundle = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertTrue(AdblockResources.isResourceLibrary(Data(bundle.utf8)))
    }

    func testValidFeedIsStoredAndTamperKeepsThePreviousLibrary() async throws {
        executionTimeAllowance = 180
        try await stepMismatchedLegacyPairIsRemovedAtStartup()
        try await stepAbsentRecordUsesBundledLibraryWithoutAVersionFloor()
        try await stepValidFeedIsStoredAndTamperKeepsThePreviousLibrary()
        try await stepLowerVersionIsRejectedAndEqualVersionIsAccepted()
        try await stepNotModifiedUpdatesFreshnessWithoutReplacingPayload()
        try await stepMetadataWriteFailureRejectsALaterLowerVersion()
    }

    private func stepValidFeedIsStoredAndTamperKeepsThePreviousLibrary() async throws {
        try resetFilterSandbox()
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let first = Self.resourcePayload("first-library")
        let second = Self.resourcePayload("second-library")
        setHandler { _ in
            (200, ["ETag": "\"v1\""], try Self.signed(first, key: key, version: 3))
        }
        let feed = makeFeed(publicKey: publicKey)
        let changed = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(changed)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, first)

        setHandler { _ in
            var document = try JSONSerialization.jsonObject(with: try Self.signed(first, key: key, version: 4)) as! [String: Any]
            document["payload"] = second.base64EncodedString()
            return (200, [:], try JSONSerialization.data(withJSONObject: document))
        }
        let kept = await feed.refreshIfStale(hours: 0)
        XCTAssertFalse(kept)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, first)
    }

    private func stepLowerVersionIsRejectedAndEqualVersionIsAccepted() async throws {
        try resetFilterSandbox()
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let current = Self.resourcePayload("version-five")
        let older = Self.resourcePayload("version-four")
        let same = Self.resourcePayload("version-five-again")
        setHandler { _ in (200, ["ETag": "\"five\""], try Self.signed(current, key: key, version: 5)) }
        let feed = makeFeed(publicKey: publicKey)
        let acceptedCurrent = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(acceptedCurrent)

        setHandler { _ in (200, [:], try Self.signed(older, key: key, version: 4)) }
        let rejectedOlder = await feed.refreshIfStale(hours: 0)
        XCTAssertFalse(rejectedOlder)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, current)

        setHandler { _ in (200, ["ETag": "\"five-b\""], try Self.signed(same, key: key, version: 5)) }
        let acceptedSame = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(acceptedSame)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, same)
    }

    private func stepNotModifiedUpdatesFreshnessWithoutReplacingPayload() async throws {
        try resetFilterSandbox()
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let payload = Self.resourcePayload("fresh")
        setHandler { _ in (200, ["ETag": "\"keep\""], try Self.signed(payload, key: key, version: 2)) }
        let feed = makeFeed(publicKey: publicKey)
        let stored = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(stored)

        let stale = Date(timeIntervalSince1970: 1_700_000_000)
        var record = try XCTUnwrap(AdblockResourceRecord.read())
        record.fetched = stale
        try record.encoded().write(to: AdblockResources.recordURL, options: .atomic)

        setHandler { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"keep\"")
            return (304, [:], Data())
        }
        let notModified = await feed.refreshIfStale(hours: 0)
        XCTAssertFalse(notModified)
        let updated = try XCTUnwrap(AdblockResourceRecord.read())
        XCTAssertEqual(updated.payload, payload)
        XCTAssertGreaterThan(updated.fetched, stale)
        XCTAssertEqual(updated.version, 2)
    }

    func testKillSwitchRemovesTheStoredLibrary() async throws {
        executionTimeAllowance = 180
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let payload = Self.resourcePayload("remote-library")
        setHandler { _ in (200, [:], try Self.signed(payload, key: key, version: 1)) }
        let enabled = EnabledFlag(true)
        let keyed = makeFeed(publicKey: publicKey, enabled: { enabled.value })
        let installed = await keyed.refreshIfStale(hours: 0)
        XCTAssertTrue(installed)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, payload)

        enabled.value = false
        let removed = await keyed.refreshIfStale(hours: 0)
        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)
    
        try await stepAcceptedConfigTurnsTheKillSwitchOff()
        try await stepKillSwitchDuringInFlightFeedStaysRemoved()
        try await stepFailedConfigFetchKeepsTheLastDocument()
        try await stepFailedRecordDeleteLeavesDisabledConfigAndBundledEngines()
}

    private func stepAcceptedConfigTurnsTheKillSwitchOff() async throws {
        try resetFilterSandbox()
        let payload = Self.resourcePayload("config-library")
        try writeLibraryRecord(payload, version: 4)
        try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: true)))
        XCTAssertTrue(RainConfiguration.resourcesEnabled)

        try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: false)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertFalse(RainConfiguration.resourcesEnabled)
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)
    }

    private func stepFailedRecordDeleteLeavesDisabledConfigAndBundledEngines() async throws {
        try resetFilterSandbox()
        let marker = "delete-failure-marker"
        let page = try await publishRemoteEngine(marker: marker)
        defer { EngineStore.shared.resetForTesting() }
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: AdblockResources.recordURL.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: AdblockResources.recordURL.path)
        }
        do {
            try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: false)))
            XCTFail("record delete succeeded")
        } catch ResourceLibraryError.removalFailed {
        }
        XCTAssertEqual(RainConfiguration.storedDocument()?.resources?.enabled, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertEqual(AdblockResources.currentJSON(), page.bundled)
        let script = try injectedScript(EngineStore.shared.engine(for: .standard), page: page.url)
        XCTAssertFalse(script.contains(marker))
        XCTAssertTrue(script.contains("syntheticMarker"))
    }

    private func stepFailedConfigFetchKeepsTheLastDocument() async throws {
        try resetFilterSandbox()
        try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: true)))
        setHandler { _ in (500, [:], Data("nope".utf8)) }
        await RainConfiguration.refresh(session: stubSession())
        XCTAssertEqual(RainConfiguration.storedDocument()?.resources?.enabled, true)

        setHandler { _ in (200, [:], Data(#"{"resources":{"enabled":"no"}}"#.utf8)) }
        await RainConfiguration.refresh(session: stubSession())
        XCTAssertEqual(RainConfiguration.storedDocument()?.resources?.enabled, true)
    }

    func testBundledEngineAndCurrentLibrary() throws {
        executionTimeAllowance = 120
        let page = try XCTUnwrap(URL(string: "https://example.com/synthetic"))
        let engineURL = try XCTUnwrap(BrowserFilterStorage.bundledEngineURL())
        let engineData = try Data(contentsOf: engineURL)
        let bundledEngine = try XCTUnwrap(AdblockEngine(serialized: engineData))
        let bundledJSON = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertTrue(bundledEngine.useResources(json: bundledJSON))
        let shipped = try XCTUnwrap(bundledEngine.cosmeticResources(for: page))
        XCTAssertFalse(shipped.hideSelectors.isEmpty)

        let marker = "feed-library-marker"
        let template = """
        // name: set-constant
        // aliases: set
        (function(){try{/*\(marker)*/var chain="{{1}}";}catch(e){}})();
        """
        let content = Data(template.utf8).base64EncodedString()
        let feedJSON = """
        {"format":2,"resources":[{"name":"set-constant.js","aliases":["set.js"],"kind":"template","content":"\(content)"}]}
        """
        try writeLibraryRecord(Data(feedJSON.utf8), version: 8)
        let current = try XCTUnwrap(AdblockResources.currentJSON())
        XCTAssertEqual(current, feedJSON)
        let decodedBody = String(decoding: try XCTUnwrap(Data(base64Encoded: content)), as: UTF8.self)
        XCTAssertTrue(decodedBody.contains(marker))

        let rules = """
        example.com##.synthetic-ad
        example.com##+js(set, syntheticMarker, undefined)
        """
        let fed = try XCTUnwrap(AdblockEngine(rules: rules))
        XCTAssertTrue(fed.useResources(json: current))
        let fedCosmetics = try XCTUnwrap(fed.cosmeticResources(for: page))
        XCTAssertTrue(fedCosmetics.hideSelectors.contains(".synthetic-ad"))
        XCTAssertTrue(fedCosmetics.injectedScript.contains(marker))
        XCTAssertTrue(fedCosmetics.injectedScript.contains("syntheticMarker"))

        // Stored legacy arrays and v2 libraries with unsafe placeholders fall back.
        let legacyArray = """
        [{"name":"set-constant.js","aliases":["set.js"],"kind":"template","content":"\(content)"}]
        """
        let legacyContent = Data(template.replacingOccurrences(of: "\"{{1}}\"", with: "'{{1}}'").utf8)
            .base64EncodedString()
        let unsafeV2 = feedJSON.replacingOccurrences(of: content, with: legacyContent)
        for invalidLibrary in [legacyArray, unsafeV2] {
            try writeLibraryRecord(Data(invalidLibrary.utf8), version: 8)
            XCTAssertEqual(AdblockResources.currentJSON(), bundledJSON)
        }

        XCTAssertTrue(try AdblockResources.removeStoredLibrary())
        let fallback = try XCTUnwrap(AdblockResources.currentJSON())
        XCTAssertFalse(fallback.contains(marker))
        XCTAssertEqual(fallback, bundledJSON)
        let bundledScriptEngine = try XCTUnwrap(AdblockEngine(rules: rules))
        XCTAssertTrue(bundledScriptEngine.useResources(json: fallback))
        let bundledScript = try XCTUnwrap(bundledScriptEngine.cosmeticResources(for: page)).injectedScript
        XCTAssertFalse(bundledScript.contains(marker))
        XCTAssertTrue(bundledScript.contains("syntheticMarker"))
    
        let exceptionList = """
        ||ads.example^
        @@||ads.example/allowed.js^
        ##.banner
        """
        let convertedException = ContentBlockerConverter.convert(listText: exceptionList)
        XCTAssertNotNil(convertedException)
        XCTAssertGreaterThanOrEqual(convertedException?.ruleCount ?? 0, 2)
        XCTAssertFalse(ContentBlockerConverter.engineVersion.isEmpty)
        let blockedPage = URL(string: "https://news.example/story")!
        let blockedURL = URL(string: "https://ads.example/x.js")!
        let allowedURL = URL(string: "https://ads.example/allowed.js")!
        let exceptionEngine = AdblockEngine(rules: exceptionList)
        XCTAssertEqual(exceptionEngine?.shouldBlock(url: blockedURL, sourceURL: blockedPage, type: .script), true)
        XCTAssertEqual(exceptionEngine?.shouldBlock(url: allowedURL, sourceURL: blockedPage, type: .script), false)
        let exceptionBytes = exceptionEngine?.serialized()
        let restoredException = exceptionBytes.flatMap { AdblockEngine(serialized: $0) }
        XCTAssertEqual(restoredException?.shouldBlock(url: blockedURL, sourceURL: blockedPage, type: .script), true)
        XCTAssertEqual(restoredException?.shouldBlock(url: allowedURL, sourceURL: blockedPage, type: .script), false)

        let standardPayload = CosmeticPayload.build(for: page, engine: bundledEngine)
        XCTAssertFalse(standardPayload.standardSelectors.isEmpty)
        XCTAssertTrue(standardPayload.aggressiveSelectors.isEmpty)
        let aggressivePayload = CosmeticPayload.build(for: page, engine: bundledEngine, hideFirstPartyContent: true)
        XCTAssertTrue(aggressivePayload.standardSelectors.isEmpty)
        XCTAssertFalse(aggressivePayload.aggressiveSelectors.isEmpty)
        let blank = CosmeticPayload.build(for: URL(string: "about:blank")!, engine: bundledEngine)
        XCTAssertTrue(blank.hideSelectors.isEmpty)
        XCTAssertTrue(blank.injectedScript.isEmpty)
        let missingEngine = CosmeticPayload.build(for: page, engine: nil)
        XCTAssertTrue(missingEngine.hideSelectors.isEmpty)
        XCTAssertTrue(missingEngine.injectedScript.isEmpty)
        if let schemeless = URL(string: "example.com") {
            XCTAssertNil(schemeless.scheme)
            let unresolved = CosmeticPayload.build(for: schemeless, engine: bundledEngine)
            XCTAssertTrue(unresolved.hideSelectors.isEmpty)
        }
}



    private func stepPageFinishBeforeStartDoesNotRefresh() async throws {
        try resetFilterSandbox()
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [])
        coordinator.configRefresh = {}
        coordinator.noteSelectedPageDidFinish()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(coordinator.startEntryCount, 0)
        XCTAssertNil(CompiledRuleIndex.load())
    }

    func testRestoredTabDoesNotRequestBeforeRulesAttach() async throws {
        executionTimeAllowance = 120
        let store = try isolatedRuleStore()
        let current = try await compileBlock(identifier: "rain.current.blocked", filter: "blocked-by-current")
        let loaderRule = try await compileBlock(identifier: "rain.loader.blocked", filter: "blocked-by-loader")
        let html = """
        <!doctype html><html><body>
        <script src="/blocked-by-current.js"></script>
        <script src="/blocked-by-loader.js"></script>
        <script src="/allowed.js"></script>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html)
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let pause = Pause()
        let session = BrowserSession(
            committedURL: page,
            rulesLoader: { _ in
                await pause.wait()
                return [loaderRule]
            },
            webViewFactory: sizedWebView
        )
        defer { session.close() }
        session.activate()
        await pause.waitUntilEntered()
        XCTAssertEqual(server.count("/page"), 0)
        XCTAssertEqual(server.count("/blocked-by-current.js"), 0)
        XCTAssertEqual(server.count("/allowed.js"), 0)
        LiveContentRules.shared.replace([current])
        pause.resume()
        let allowed = await waitForCount(server, path: "/allowed.js")
        let settled = await waitUntilSettled(try XCTUnwrap(session.webView))
        XCTAssertTrue(settled)
        XCTAssertGreaterThanOrEqual(server.count("/page"), 1)
        XCTAssertEqual(server.count("/blocked-by-current.js"), 0)
        XCTAssertGreaterThan(server.count("/blocked-by-loader.js"), 0)
        XCTAssertGreaterThanOrEqual(allowed, 1)
        _ = store
    }

    func testListRefreshReplacesRulesWithoutBlockingTheLoad() async throws {
        executionTimeAllowance = 180
        let store = try isolatedRuleStore()
        let initial = try await compileBlock(identifier: "rain.mac.baseline.holding", filter: "old-blocked")
        let listText = "/old-blocked.js\n/new-blocked.js\n"
        let converted = try XCTUnwrap(ContentBlockerConverter.convert(listText: listText))
        XCTAssertGreaterThan(converted.ruleCount, 0)
        let html = "<!doctype html><html><body>held</body></html>"
        let server = try FixtureServer(documentHTML: html, holdPath: "/document")
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/document"))
        let session = BrowserSession(
            committedURL: page,
            rulesLoader: { _ in [initial] },
            webViewFactory: sizedWebView
        )
        defer { session.close() }
        session.activate()
        let seen = await server.waitUntilHeld()
        XCTAssertTrue(seen, "the tab never requested the fixture")
        XCTAssertFalse(server.didRespond)

        let listURL = try XCTUnwrap(URL(string: "https://fixture.example/list.txt"))
        setHandler { request in
            if request.url?.host == "fixture.example" {
                return (200, [:], Data(listText.utf8))
            }
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [
            listEntry(id: "fixture-list", url: listURL),
        ])
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        let replacementsBefore = session.runtime?.contentRuleReplacementCount ?? 0
        await coordinator.updateNow()
        XCTAssertFalse(server.didRespond)
        XCTAssertTrue(server.clientStillConnected(), "the in-flight load was closed")
        let replacements = session.runtime?.contentRuleReplacementCount ?? 0
        XCTAssertGreaterThan(replacements, replacementsBefore)

        server.completeHeld(body: """
        <!doctype html><html><body>done
        <script src="/old-blocked.js"></script>
        <script src="/new-blocked.js"></script>
        <script src="/allowed.js"></script>
        </body></html>
        """)
        let responded = await server.waitUntilResponded()
        XCTAssertTrue(responded)
        let webView = try XCTUnwrap(session.webView)
        let settled = await waitUntilSettled(webView)
        XCTAssertTrue(settled)
        let ready = try await webView.evaluateJavaScript("document.readyState") as? String
        XCTAssertEqual(ready, "complete")
        let allowed = await waitForCount(server, path: "/allowed.js")
        XCTAssertGreaterThanOrEqual(server.count("/document"), 1)
        XCTAssertEqual(server.count("/old-blocked.js"), 0)
        XCTAssertEqual(server.count("/new-blocked.js"), 0)
        XCTAssertGreaterThanOrEqual(allowed, 1)
        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertFalse(index.identifiers.isEmpty)
        XCTAssertGreaterThan(LiveContentRules.shared.lastListCount, 0)
        _ = store
    }

    func testPartialRefreshKeepsEasyPrivacyBlocking() async throws {
        executionTimeAllowance = 600
        let store = try isolatedRuleStore()
        let bundled = try shippedBaselineDirectory()
        let gate = ProtectionGate(resourceDirectory: bundled, ruleStore: store)
        let baselines = try await gate.load()
        XCTAssertEqual(baselines.count, 2)
        let privacyID = "rain.easyprivacy.0.kept"
        let bundledPrivacy = try XCTUnwrap(ProtectionGate.installedBaselineIdentifier(name: "easyprivacy"))
        let privacy = try await compileBlock(identifier: privacyID, filter: "privacy-marker")
        let seeded = CompiledRuleIndex(
            identifiers: [privacyID],
            byList: ["easyprivacy": [privacyID]],
            fingerprint: nil
        )
        try seeded.save()
        let html = """
        <!doctype html><html><body>
        <script src="/privacy-marker.js"></script>
        <script src="/allowed.js"></script>
        </body></html>
        """
        let probeHTML = """
        <!doctype html><html><body>
        <script src="/track.js?a=1&amp;ev=pageview&amp;x=1"></script>
        <script src="/allowed-after.js"></script>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html, pages: ["/probe": probeHTML])
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = BrowserSession(
            committedURL: page,
            rulesLoader: { _ in [privacy] },
            webViewFactory: sizedWebView
        )
        defer { session.close() }
        session.activate()
        let loaded = await waitForCount(server, path: "/page")
        let allowedBefore = await waitForCount(server, path: "/allowed.js")
        XCTAssertGreaterThanOrEqual(loaded, 1)
        XCTAssertEqual(server.count("/privacy-marker.js"), 0, "bundled privacy rule did not block before refresh")
        XCTAssertGreaterThanOrEqual(allowedBefore, 1)
        let settled = await waitUntilSettled(try XCTUnwrap(session.webView))
        XCTAssertTrue(settled)

        let easyListURL = try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        setHandler { request in
            if request.url == easyListURL {
                return (200, [:], Data("||example.test^\n".utf8))
            }
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [
            listEntry(id: "easylist", url: easyListURL),
            listEntry(id: "easyprivacy", url: easyPrivacyURL),
        ])
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        await coordinator.updateNow()

        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(index.byList["easyprivacy"], [bundledPrivacy])
        XCTAssertFalse(index.byList["easylist"]?.isEmpty ?? true)
        XCTAssertGreaterThanOrEqual(LiveContentRules.shared.lastListCount, 2)
        let webView = try XCTUnwrap(session.webView)
        let probe = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/probe"))
        webView.load(URLRequest(url: probe))
        let allowedAfter = await waitForCount(server, path: "/allowed-after.js")
        let probeLoaded = await waitForCount(server, path: "/probe")
        let detail = "replacements=\(session.runtime?.contentRuleReplacementCount ?? -1) lists=\(LiveContentRules.shared.lastListCount) probe=\(probeLoaded) track=\(server.count("/track.js"))"
        XCTAssertGreaterThanOrEqual(probeLoaded, 1, detail)
        XCTAssertEqual(server.count("/track.js"), 0, detail)
        XCTAssertGreaterThanOrEqual(allowedAfter, 1, detail)
        _ = store
    
        try await stepFirstRefreshKeepsBundledPrivacyWhenEasyPrivacyFails()
        try await stepCosmeticEasyPrivacyRefreshKeepsThePrivacyBlock()
        try await stepCachedCosmeticEasyPrivacyUsesBundledBaseline()
}

    private func stepKillSwitchDuringInFlightFeedStaysRemoved() async throws {
        try resetFilterSandbox()
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let stored = Self.resourcePayload("stored-library")
        let later = Self.resourcePayload("later-library")
        setHandler { _ in (200, [:], try Self.signed(stored, key: key, version: 2)) }
        let feed = makeFeed(publicKey: publicKey, enabled: { RainConfiguration.resourcesEnabled })
        let installed = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(installed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))

        let hold = RequestHold()
        defer { hold.releaseWaiter() }
        setHandler { _ in
            hold.blockUntilReleased()
            return (200, [:], try Self.signed(later, key: key, version: 3))
        }
        let refresh = Task { await feed.refreshIfStale(hours: 0) }
        let entered = await hold.waitUntilEntered()
        XCTAssertTrue(entered)
        try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: false)))
        hold.releaseWaiter()
        let changed = await refresh.value
        XCTAssertFalse(changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)
    }

    private func stepMetadataWriteFailureRejectsALaterLowerVersion() async throws {
        try resetFilterSandbox()
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let current = Self.resourcePayload("version-five")
        let higher = Self.resourcePayload("version-six")
        let later = Self.resourcePayload("version-seven")
        let lower = Self.resourcePayload("version-four")
        let writes = MetaWrites()
        let feed = makeFeed(publicKey: publicKey, writeBytes: { data, url in
            if writes.next() == 2 {
                throw MetaWriteFailure()
            }
            try data.write(to: url, options: .atomic)
        })
        setHandler { _ in (200, ["ETag": "\"five\""], try Self.signed(current, key: key, version: 5)) }
        let accepted = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(accepted)
        let storedV5 = try Data(contentsOf: AdblockResources.recordURL)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, current)
        XCTAssertEqual(AdblockResourceRecord.read()?.version, 5)

        setHandler { _ in (200, [:], try Self.signed(higher, key: key, version: 6)) }
        let failed = await feed.refreshIfStale(hours: 0)
        XCTAssertFalse(failed)
        XCTAssertEqual(try Data(contentsOf: AdblockResources.recordURL), storedV5)

        setHandler { _ in (200, [:], try Self.signed(later, key: key, version: 7)) }
        let recovered = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(recovered)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, later)
        XCTAssertEqual(AdblockResourceRecord.read()?.version, 7)
        let storedV7 = try Data(contentsOf: AdblockResources.recordURL)
        let writesBeforeReject = writes.value

        setHandler { _ in (200, [:], try Self.signed(lower, key: key, version: 4)) }
        let rejected = await feed.refreshIfStale(hours: 0)
        XCTAssertFalse(rejected)
        XCTAssertEqual(writes.value, writesBeforeReject)
        XCTAssertEqual(try Data(contentsOf: AdblockResources.recordURL), storedV7)
        XCTAssertEqual(AdblockResourceRecord.read()?.version, 7)
    }

    private func stepLookupMissKeepsTheCompleteGeneration() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        let easyID = "rain.easylist.0.kept"
        let privacyID = "rain.easyprivacy.0.kept"
        _ = try await compileBlock(identifier: easyID, filter: "easy-marker")
        _ = try await compileBlock(identifier: privacyID, filter: "privacy-marker")
        let seeded = CompiledRuleIndex(
            identifiers: [easyID, privacyID],
            byList: ["easylist": [easyID], "easyprivacy": [privacyID]],
            fingerprint: "seed"
        )
        try seeded.save()
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [
            listEntry(id: "easylist", url: try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))),
            listEntry(id: "easyprivacy", url: try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))),
        ])
        coordinator.configRefresh = {}
        coordinator.refreshCompileOverride = { true }
        await coordinator.updateNow()
        let published = Set(LiveContentRules.shared.publishedLists?.map(\.identifier) ?? [])
        XCTAssertEqual(published, Set([easyID, privacyID]))
        let generation = RuleListStore.shared.generation
        let replacements = LiveContentRules.shared.replacementCount
        ContentRuleListIO.suppressLookUp = [privacyID]
        await coordinator.updateNow()
        XCTAssertEqual(RuleListStore.shared.generation, generation)
        XCTAssertEqual(LiveContentRules.shared.replacementCount, replacements)
        XCTAssertEqual(Set(LiveContentRules.shared.publishedLists?.map(\.identifier) ?? []), published)
        XCTAssertEqual(Set(RuleListStore.shared.lists.map(\.identifier)), published)
        _ = store
    }

    private func stepIndexWriteFailureKeepsBothListsResolvable() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        let easyID = "rain.easylist.0.kept"
        let privacyID = "rain.easyprivacy.0.kept"
        _ = try await compileBlock(identifier: easyID, filter: "easy-marker")
        _ = try await compileBlock(identifier: privacyID, filter: "privacy-marker")
        let seeded = CompiledRuleIndex(
            identifiers: [easyID, privacyID],
            byList: ["easylist": [easyID], "easyprivacy": [privacyID]],
            fingerprint: nil
        )
        try seeded.save()
        let text = "/fresh-blocked.js\n"
        try text.write(to: BrowserFilterStorage.listTextURL("easylist"), atomically: true, encoding: .utf8)
        CompiledRuleIndex.failNextSave = true
        defer { CompiledRuleIndex.failNextSave = false }
        let compiled = await FilterCompiler.shared.compile(entries: [
            listEntry(id: "easylist", url: try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))),
            listEntry(id: "easyprivacy", url: try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))),
        ])
        XCTAssertFalse(compiled)
        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(Set(index.identifiers), Set([easyID, privacyID]))
        for identifier in index.identifiers {
            let resolved = await ContentRuleListIO.lookUp(identifier: identifier)
            XCTAssertNotNil(resolved, identifier)
        }
        _ = store
    }

    private func stepFirstRefreshKeepsBundledPrivacyWhenEasyPrivacyFails() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        let bundled = try shippedBaselineDirectory()
        let gate = ProtectionGate(resourceDirectory: bundled, ruleStore: store)
        let baselines = try await gate.load()
        XCTAssertEqual(baselines.count, 2)
        XCTAssertNil(CompiledRuleIndex.load())
        let privacyID = try XCTUnwrap(ProtectionGate.installedBaselineIdentifier(name: "easyprivacy"))

        let easyListURL = try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        setHandler { request in
            if request.url == easyListURL {
                return (200, [:], Data("||example.test^\n".utf8))
            }
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [
            listEntry(id: "easylist", url: easyListURL),
            listEntry(id: "easyprivacy", url: easyPrivacyURL),
        ])
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        await coordinator.updateNow()
        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(index.byList["easyprivacy"], [privacyID])
        XCTAssertFalse(index.byList["easylist"]?.isEmpty ?? true)
        let published = Set(LiveContentRules.shared.publishedLists?.map(\.identifier) ?? [])
        XCTAssertTrue(published.contains(privacyID))
        XCTAssertGreaterThanOrEqual(published.count, 2)

        let html = "<!doctype html><html><body>ready</body></html>"
        let probeHTML = """
        <!doctype html><html><body>
        <script src="/track.js?a=1&amp;ev=pageview&amp;x=1"></script>
        <script src="/allowed.js"></script>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html, pages: ["/probe": probeHTML])
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = BrowserSession(
            committedURL: page,
            rulesLoader: { _ in [] },
            webViewFactory: sizedWebView
        )
        defer { session.close() }
        session.activate()
        let loaded = await waitForCount(server, path: "/page")
        XCTAssertGreaterThanOrEqual(loaded, 1)
        let webView = try XCTUnwrap(session.webView)
        let probe = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/probe"))
        webView.load(URLRequest(url: probe))
        let allowed = await waitForCount(server, path: "/allowed.js")
        let probeLoaded = await waitForCount(server, path: "/probe")
        let detail = "probe=\(probeLoaded) allowed=\(allowed) track=\(server.count("/track.js")) lists=\(published)"
        XCTAssertGreaterThanOrEqual(probeLoaded, 1, detail)
        XCTAssertEqual(server.count("/track.js"), 0, detail)
        XCTAssertGreaterThanOrEqual(allowed, 1, detail)
    }

    private func stepKillSwitchDuringEngineConstructionPublishesBundledResources() async throws {
        try resetFilterSandbox()
        EngineStore.shared.resetForTesting()
        let gate = PublishGate()
        defer {
            gate.release()
            EngineStore.shared.beforePublish = nil
            EngineStore.shared.resetForTesting()
        }
        let marker = "feed-library-marker-epoch"
        let template = """
        // name: set-constant
        // aliases: set
        (function(){try{/*\(marker)*/var chain="{{1}}";}catch(e){}})();
        """
        let content = Data(template.utf8).base64EncodedString()
        let remote = """
        {"format":2,"resources":[{"name":"set-constant.js","aliases":["set.js"],"kind":"template","content":"\(content)"}]}
        """
        try writeLibraryRecord(Data(remote.utf8), version: 8)
        let rules = "example.com##+js(set, syntheticMarker, undefined)\n"
        let built = try XCTUnwrap(AdblockEngine(rules: rules))
        let bytes = try XCTUnwrap(built.serialized())
        try bytes.write(to: BrowserFilterStorage.engineURL, options: .atomic)
        let page = try XCTUnwrap(URL(string: "https://example.com/synthetic"))
        let remoteEngine = try XCTUnwrap(AdblockEngine(serialized: bytes))
        XCTAssertTrue(remoteEngine.useResources(json: remote))
        let remoteScript = try XCTUnwrap(remoteEngine.cosmeticResources(for: page)).injectedScript
        XCTAssertTrue(remoteScript.contains(marker))
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let bundledEngine = try XCTUnwrap(AdblockEngine(serialized: bytes))
        XCTAssertTrue(bundledEngine.useResources(json: bundled))
        let bundledScript = try XCTUnwrap(bundledEngine.cosmeticResources(for: page)).injectedScript
        XCTAssertFalse(bundledScript.contains(marker))
        XCTAssertTrue(bundledScript.contains("syntheticMarker"))

        EngineStore.shared.beforePublish = { await gate.enter() }
        let load = Task { await EngineStore.shared.loadCritical(.standard) }
        await gate.waitUntilEntered()
        try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: false)))
        gate.release()
        await load.value
        let published = try XCTUnwrap(EngineStore.shared.engine(for: .standard))
        let script = try XCTUnwrap(published.cosmeticResources(for: page)).injectedScript
        XCTAssertFalse(script.contains(marker))
        XCTAssertTrue(script.contains("syntheticMarker"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)
    }

    private func stepCosmeticEasyPrivacyRefreshKeepsThePrivacyBlock() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        let bundled = try shippedBaselineDirectory()
        let gate = ProtectionGate(resourceDirectory: bundled, ruleStore: store)
        let baselines = try await gate.load()
        XCTAssertEqual(baselines.count, 2)
        let privacyID = try XCTUnwrap(ProtectionGate.installedBaselineIdentifier(name: "easyprivacy"))
        let privacyBaseline = try XCTUnwrap(ProtectionGate.bundledBlockActionCount(name: "easyprivacy"))

        let easyListURL = try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        setHandler { request in
            if request.url == easyListURL {
                return (200, [:], Data("||example.test^\n".utf8))
            }
            if request.url == easyPrivacyURL {
                return (200, [:], Data("example.com##.ad\n".utf8))
            }
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [
            listEntry(id: "easylist", url: easyListURL),
            listEntry(id: "easyprivacy", url: easyPrivacyURL),
        ])
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        await coordinator.updateNow()

        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(index.byList["easyprivacy"], [privacyID])
        let message = try XCTUnwrap(FilterCompiler.State.shared.lastError)
        XCTAssertTrue(message.contains("rejected easyprivacy blocks=0 baseline=\(privacyBaseline)"), message)
        let published = Set(LiveContentRules.shared.publishedLists?.map(\.identifier) ?? [])
        XCTAssertTrue(published.contains(privacyID))

        let html = "<!doctype html><html><body>ready</body></html>"
        let probeHTML = """
        <!doctype html><html><body>
        <script src="/track.js?a=1&amp;ev=pageview&amp;x=1"></script>
        <script src="/allowed.js"></script>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html, pages: ["/probe": probeHTML])
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = BrowserSession(
            committedURL: page,
            rulesLoader: { _ in [] },
            webViewFactory: sizedWebView
        )
        defer { session.close() }
        session.activate()
        let loaded = await waitForCount(server, path: "/page")
        XCTAssertGreaterThanOrEqual(loaded, 1)
        let webView = try XCTUnwrap(session.webView)
        let probe = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/probe"))
        webView.load(URLRequest(url: probe))
        let allowed = await waitForCount(server, path: "/allowed.js")
        let probeLoaded = await waitForCount(server, path: "/probe")
        let detail = "probe=\(probeLoaded) allowed=\(allowed) track=\(server.count("/track.js")) lists=\(published)"
        XCTAssertGreaterThanOrEqual(probeLoaded, 1, detail)
        XCTAssertEqual(server.count("/track.js"), 0, detail)
        XCTAssertGreaterThanOrEqual(allowed, 1, detail)
        _ = store
    }

    private func stepCachedCosmeticEasyPrivacyUsesBundledBaseline() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        let bundled = try shippedBaselineDirectory()
        let gate = ProtectionGate(resourceDirectory: bundled, ruleStore: store)
        let baselines = try await gate.load()
        XCTAssertEqual(baselines.count, 2)
        let privacyBaseline = try XCTUnwrap(ProtectionGate.installedBaselineIdentifier(name: "easyprivacy"))
        let privacyBlocks = try XCTUnwrap(ProtectionGate.bundledBlockActionCount(name: "easyprivacy"))

        let privacyText = "example.com##.ad\n"
        let easyText = "||example.test^\n"
        try writeFreshList("easyprivacy", text: privacyText)
        try writeFreshList("easylist", text: easyText)
        let converted = try XCTUnwrap(ContentBlockerConverter.convert(listText: privacyText))
        XCTAssertEqual(FilterCompiler.countBlockActions(converted.json), 0)
        let cosmeticID = "rain.easyprivacy.0.cosmetic"
        try await ContentRuleListIO.compile(identifier: cosmeticID, json: converted.json)
        let easyID = "rain.easylist.0.cached"
        _ = try await compileBlock(identifier: easyID, filter: "only-this-easylist-marker")

        let easyListURL = try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        let lists = [
            listEntry(id: "easylist", url: easyListURL),
            listEntry(id: "easyprivacy", url: easyPrivacyURL),
        ]
        let fingerprint = FilterCompiler.shared.sourceFingerprint(entries: lists)
        let seeded = CompiledRuleIndex(
            identifiers: [easyID, cosmeticID],
            byList: ["easylist": [easyID], "easyprivacy": [cosmeticID]],
            fingerprint: fingerprint,
            listStats: nil,
            compiledAt: Date(timeIntervalSince1970: 10)
        )
        try seeded.save()

        let hits = URLHits()
        setHandler { request in
            hits.add(request.url)
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: lists)
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        await coordinator.refreshIfStale()

        XCTAssertFalse(hits.contains(easyListURL))
        XCTAssertFalse(hits.contains(easyPrivacyURL))
        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(index.byList["easyprivacy"], [privacyBaseline])
        XCTAssertEqual(index.listStats?["easyprivacy"]?.blockActions, privacyBlocks)
        let published = Set(LiveContentRules.shared.publishedLists?.map(\.identifier) ?? [])
        XCTAssertTrue(published.contains(privacyBaseline))
        XCTAssertFalse(published.contains(cosmeticID))

        let html = "<!doctype html><html><body>ready</body></html>"
        let probeHTML = """
        <!doctype html><html><body>
        <script src="/track.js?a=1&amp;ev=pageview&amp;x=1"></script>
        <script src="/allowed.js"></script>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html, pages: ["/probe": probeHTML])
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = BrowserSession(
            committedURL: page,
            rulesLoader: { _ in [] },
            webViewFactory: sizedWebView
        )
        defer { session.close() }
        session.activate()
        let loaded = await waitForCount(server, path: "/page")
        XCTAssertGreaterThanOrEqual(loaded, 1)
        let webView = try XCTUnwrap(session.webView)
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/probe"))))
        let allowed = await waitForCount(server, path: "/allowed.js")
        let probeLoaded = await waitForCount(server, path: "/probe")
        let detail = "probe=\(probeLoaded) allowed=\(allowed) track=\(server.count("/track.js")) lists=\(published)"
        XCTAssertGreaterThanOrEqual(probeLoaded, 1, detail)
        XCTAssertEqual(server.count("/track.js"), 0, detail)
        XCTAssertGreaterThanOrEqual(allowed, 1, detail)
        _ = store
    }

    private func stepRejectedDownloadDoesNotRebuildEngines() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        let easyBlocks = try XCTUnwrap(ProtectionGate.bundledBlockActionCount(name: "easylist"))
        let privacyBlocks = try XCTUnwrap(ProtectionGate.bundledBlockActionCount(name: "easyprivacy"))
        let easyID = "rain.easylist.0.kept"
        let privacyID = "rain.easyprivacy.0.kept"
        _ = try await compileBlock(identifier: easyID, filter: "easy-marker")
        _ = try await compileBlock(identifier: privacyID, filter: "privacy-marker")
        let seeded = CompiledRuleIndex(
            identifiers: [easyID, privacyID],
            byList: ["easylist": [easyID], "easyprivacy": [privacyID]],
            fingerprint: nil,
            listStats: [
                "easylist": ListStat(sourceRules: 1, safariRules: easyBlocks, groups: 1, blockActions: easyBlocks),
                "easyprivacy": ListStat(sourceRules: 1, safariRules: privacyBlocks, groups: 1, blockActions: privacyBlocks),
            ]
        )
        try seeded.save()
        let marker = Data("engine-before-rejection".utf8)
        try marker.write(to: BrowserFilterStorage.engineURL, options: .atomic)
        let easyListURL = try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        setHandler { request in
            if request.url == easyListURL {
                return (200, [:], Data("||example.test^\n".utf8))
            }
            if request.url == easyPrivacyURL {
                return (200, [:], Data("example.com##.ad\n".utf8))
            }
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [
            listEntry(id: "easylist", url: easyListURL),
            listEntry(id: "easyprivacy", url: easyPrivacyURL),
        ])
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        await coordinator.updateNow()
        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(index.byList["easylist"], [easyID])
        XCTAssertEqual(index.byList["easyprivacy"], [privacyID])
        // A rejected generation must not record this source, or the next identical refresh skips the rebuild.
        XCTAssertNil(index.fingerprint)
        XCTAssertEqual(try Data(contentsOf: BrowserFilterStorage.engineURL), marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: BrowserFilterStorage.engineAggressiveURL.path))
        _ = store
    }

    private func stepUnreadableRequiredListTextKeepsCurrentEngines() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        let privacyBlocks = try XCTUnwrap(ProtectionGate.bundledBlockActionCount(name: "easyprivacy"))
        let privacyID = "rain.easyprivacy.0.kept"
        _ = try await compileBlock(identifier: privacyID, filter: "privacy-marker")
        let seeded = CompiledRuleIndex(
            identifiers: [privacyID],
            byList: ["easyprivacy": [privacyID]],
            fingerprint: nil,
            listStats: [
                "easyprivacy": ListStat(sourceRules: 1, safariRules: privacyBlocks, groups: 1, blockActions: privacyBlocks),
            ]
        )
        try seeded.save()
        let marker = Data("engine-before-read-failure".utf8)
        try marker.write(to: BrowserFilterStorage.engineURL, options: .atomic)
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        let customURL = try XCTUnwrap(URL(string: "https://fixture.example/custom.txt"))
        setHandler { request in
            if request.url == easyPrivacyURL {
                // Not valid UTF-8: reading the stored list text fails.
                return (200, [:], Data([0xFE, 0xFF, 0x00, 0x41]))
            }
            if request.url == customURL {
                return (200, [:], Data("||tracker.example^\n".utf8))
            }
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: [
            listEntry(id: "easyprivacy", url: easyPrivacyURL),
            listEntry(id: "custom", url: customURL),
        ])
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        await coordinator.updateNow()
        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(index.byList["easyprivacy"], [privacyID])
        // An unreadable required list must not record this source, or the next identical refresh skips the rebuild.
        XCTAssertNil(index.fingerprint)
        XCTAssertEqual(try Data(contentsOf: BrowserFilterStorage.engineURL), marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: BrowserFilterStorage.engineAggressiveURL.path))
        _ = store
    }

    /// `mac-filter-refresh` (3d.5): a launch with day-old lists downloads nothing and still publishes
    /// the compiled lists. The background check refreshes them once the launch has settled and the Mac
    /// is cool and on AC power; battery waits up to 3 days. A list whose server always fails costs one
    /// request per launch and is retried every 6 hours, on battery too, and never makes a launch
    /// download the rest. A missing or week-old list still downloads at launch. One clock drives the
    /// coordinator, the downloader and the scriptlet feed.
    func testListRefreshRunsFromTheBackgroundCheckNotTheLaunch() async throws {
        executionTimeAllowance = 240
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        defer {
            FilterCompiler.blockFloorOverride = nil
            EngineStore.shared.resetForTesting()
        }
        FilterCompiler.blockFloorOverride = ["easylist": 1, "easyprivacy": 1]
        let clock = TestClock(Date())
        try writeLibraryRecord(Self.resourcePayload("background-check"), version: 1)
        let easyListURL = try XCTUnwrap(URL(string: "https://fixture.example/easylist.txt"))
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        let deadURL = try XCTUnwrap(URL(string: "https://fixture.example/dead.txt"))
        let lists = [
            listEntry(id: "easylist", url: easyListURL),
            listEntry(id: "easyprivacy", url: easyPrivacyURL),
            listEntry(id: "dead", url: deadURL),
        ]
        let bodies = ListBodies([easyListURL: "||ads.example^\n", easyPrivacyURL: "||tracker.example^\n"])
        let hits = URLHits()
        setHandler { request in
            hits.add(request.url)
            guard let url = request.url, let body = bodies[url] else { return (500, [:], Data()) }
            return (200, [:], Data(body.utf8))
        }
        let conditions = ConditionsBox()
        let tick = CheckBox()
        func launch() async -> BrowserFilterCoordinator {
            let coordinator = BrowserFilterCoordinator()
            coordinator.catalogOverride = FilterListCatalog(version: 1, lists: lists)
            coordinator.downloader = FilterListDownloader(session: stubSession(), now: { clock.now })
            coordinator.resourcesFeed = AdblockResourcesFeed(
                session: stubSession(),
                resourcesEnabled: { true },
                now: { clock.now }
            )
            coordinator.configRefresh = {}
            coordinator.now = { clock.now }
            coordinator.refreshConditions = { conditions.value }
            coordinator.armBackgroundChecks = { check in
                tick.check = check
                return nil
            }
            LiveContentRules.shared.clearPublishedGeneration()
            RuleListStore.shared.resetForTesting()
            hits.removeAll()
            await coordinator.launchRefresh()
            return coordinator
        }
        func check(systemDefers: Bool = false) async throws -> FilterRefreshPolicy.Decision {
            hits.removeAll()
            let check = try XCTUnwrap(tick.check)
            return await check(systemDefers)
        }
        func published() -> Set<String> {
            Set(LiveContentRules.shared.publishedLists?.map(\.identifier) ?? [])
        }
        let feedURL = AdblockResources.feedURL

        // First launch: nothing downloaded yet, so the launch downloads, compiles and publishes.
        // The dead list answers 500 every time.
        // The check holds its coordinator weakly, as the app's shared one lives for the process.
        var running = await launch()
        XCTAssertTrue(hits.contains(easyListURL))
        XCTAssertTrue(hits.contains(easyPrivacyURL))
        XCTAssertTrue(hits.contains(deadURL))
        XCTAssertFalse(hits.contains(feedURL), "a fresh library waits")
        let first = try XCTUnwrap(CompiledRuleIndex.load())
        let firstEasy = try XCTUnwrap(first.byList["easylist"])
        let firstPrivacy = try XCTUnwrap(first.byList["easyprivacy"])
        XCTAssertTrue(published().isSuperset(of: firstEasy + firstPrivacy))

        // A day later: the launch tries only the dead list, which has no text, skips the compile and
        // still publishes the lists.
        clock.advance(25 * 60 * 60)
        bodies[easyListURL] = "||ads.example^\n||ads-changed.example^\n"
        running = await launch()
        XCTAssertFalse(hits.contains(easyListURL))
        XCTAssertFalse(hits.contains(easyPrivacyURL))
        XCTAssertTrue(hits.contains(deadURL), "a list with no text is tried at launch")
        XCTAssertFalse(hits.contains(feedURL))
        XCTAssertEqual(CompiledRuleIndex.load()?.compiledAt, first.compiledAt, "the launch compiled")
        XCTAssertTrue(published().isSuperset(of: firstEasy + firstPrivacy), "the launch left the lists unpublished")

        // The check waits out the launch, the system's deferral, a hot Mac and battery power.
        clock.advance(2 * 60)
        let quiet = try await check()
        XCTAssertEqual(quiet, .wait(.launchQuiet))
        clock.advance(10 * 60)
        let deferred = try await check(systemDefers: true)
        XCTAssertEqual(deferred, .wait(.systemDefers))
        conditions.value = .init(onBattery: false, lowPowerMode: false, thermal: .serious)
        let hot = try await check()
        XCTAssertEqual(hot, .wait(.thermal))
        conditions.value = .init(onBattery: true, lowPowerMode: false, thermal: .fair)
        let battery = try await check()
        XCTAssertEqual(battery, .wait(.battery))
        XCTAssertFalse(hits.contains(easyListURL), "a waiting check downloaded")

        // On AC power the check downloads, rebuilds only the changed list and publishes it.
        conditions.value = .init()
        let refreshed = try await check()
        XCTAssertEqual(refreshed, .refresh)
        XCTAssertTrue(hits.contains(easyListURL))
        XCTAssertTrue(hits.contains(easyPrivacyURL))
        XCTAssertTrue(hits.contains(feedURL), "the library follows the lists")
        let second = try XCTUnwrap(CompiledRuleIndex.load())
        let secondEasy = try XCTUnwrap(second.byList["easylist"])
        XCTAssertNotEqual(secondEasy, firstEasy)
        XCTAssertEqual(second.byList["easyprivacy"], firstPrivacy)
        XCTAssertTrue(published().isSuperset(of: secondEasy + firstPrivacy))

        // An hour later the lists are fresh and the dead list waits. 6 hours after its failure it
        // alone is tried again, on battery too: it has no rules at all.
        clock.advance(60 * 60)
        let fresh = try await check()
        XCTAssertEqual(fresh, .notDue)
        XCTAssertFalse(hits.contains(easyListURL))
        XCTAssertFalse(hits.contains(deadURL))
        clock.advance(5 * 60 * 60)
        conditions.value = .init(onBattery: true, lowPowerMode: false, thermal: .nominal)
        let retry = try await check()
        XCTAssertEqual(retry, .refreshWithoutText)
        XCTAssertTrue(hits.contains(deadURL))
        XCTAssertFalse(hits.contains(easyListURL))
        // A day on EasyList is due too, but on battery only the dead list is tried.
        clock.advance(19 * 60 * 60)
        let batteryRetry = try await check()
        XCTAssertEqual(batteryRetry, .refreshWithoutText)
        XCTAssertTrue(hits.contains(deadURL))
        XCTAssertFalse(hits.contains(easyListURL))
        XCTAssertFalse(hits.contains(feedURL))

        // Battery gives way after 3 days.
        clock.advance(3 * 24 * 60 * 60)
        conditions.value = .init(onBattery: true, lowPowerMode: true, thermal: .nominal)
        let overdue = try await check()
        XCTAssertEqual(overdue, .refresh)
        XCTAssertTrue(hits.contains(easyListURL))

        // Once the dead list answers, the next launch fetches it alone and compiles it.
        bodies[deadURL] = "||dead-recovered.example^\n"
        clock.advance(60 * 60)
        running = await launch()
        XCTAssertTrue(hits.contains(deadURL))
        XCTAssertFalse(hits.contains(easyListURL))
        XCTAssertNotNil(CompiledRuleIndex.load()?.byList["dead"])

        // After a week away the launch downloads again.
        clock.advance(8 * 24 * 60 * 60)
        running = await launch()
        XCTAssertTrue(hits.contains(easyListURL))
        XCTAssertTrue(hits.contains(easyPrivacyURL))
        XCTAssertTrue(hits.contains(feedURL))
        _ = (store, running)
    }

    func testTransientRequiredListFailureThenIdenticalBytesRebuildsEngines() async throws {
        executionTimeAllowance = 300
        try await stepTransientRequiredListFailureThenIdenticalBytesRebuildsEngines()
        try await stepTransientRequiredListFailureThenNotModifiedRebuildsEngines()
        try await stepUnchangedListIsReusedAndAChangedListRebuilds()
        try await stepRejectedDownloadDoesNotRebuildEngines()
        try await stepUnreadableRequiredListTextKeepsCurrentEngines()
        try await stepLookupMissKeepsTheCompleteGeneration()
        try await stepIndexWriteFailureKeepsBothListsResolvable()
        try await stepPageFinishBeforeStartDoesNotRefresh()
        try await stepCustomListAndLocaleGate()
    }

    private func stepTransientRequiredListFailureThenIdenticalBytesRebuildsEngines() async throws {
        try resetFilterSandbox()
        try await assertTransientRequiredListFailureRebuildsEngines(.identicalBytes)
    }

    private func stepTransientRequiredListFailureThenNotModifiedRebuildsEngines() async throws {
        try resetFilterSandbox()
        try await assertTransientRequiredListFailureRebuildsEngines(.notModified)
    }

    /// A required list fails once, then the same bytes succeed. The failed attempt must not
    /// record the source fingerprint, or HTTP 304 and an identical download both skip the rebuild.
    private func assertTransientRequiredListFailureRebuildsEngines(_ recovery: RecoveryRefresh) async throws {
        let store = try isolatedRuleStore()
        defer {
            FilterCompiler.failNextListCompile = []
            FilterCompiler.blockFloorOverride = nil
            EngineStore.shared.resetForTesting()
        }
        FilterCompiler.blockFloorOverride = ["easyprivacy": 1]
        let privacyID = "rain.easyprivacy.0.kept"
        _ = try await compileBlock(identifier: privacyID, filter: "privacy-marker")
        let seeded = CompiledRuleIndex(
            identifiers: [privacyID],
            byList: ["easyprivacy": [privacyID]],
            fingerprint: nil,
            listStats: [
                "easyprivacy": ListStat(sourceRules: 1, safariRules: 1, groups: 1, blockActions: 1),
            ]
        )
        try seeded.save()
        let marker = Data("engine-before-transient-failure".utf8)
        try marker.write(to: BrowserFilterStorage.engineURL, options: .atomic)
        let easyPrivacyURL = try XCTUnwrap(URL(string: "https://fixture.example/easyprivacy.txt"))
        let lists = [listEntry(id: "easyprivacy", url: easyPrivacyURL)]
        let body = Data("||tracker.example^\n".utf8)
        let attempts = AttemptCount()
        setHandler { request in
            guard request.url == easyPrivacyURL else { return (500, [:], Data()) }
            attempts.count += 1
            if attempts.count == 1 {
                return (200, ["ETag": "\"ep\""], body)
            }
            switch recovery {
            case .identicalBytes:
                return (200, ["ETag": "\"ep\""], body)
            case .notModified:
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"ep\"")
                return (304, [:], Data())
            }
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = FilterListCatalog(version: 1, lists: lists)
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}

        FilterCompiler.failNextListCompile = ["easyprivacy"]
        await coordinator.updateNow()
        let failed = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(failed.byList["easyprivacy"], [privacyID])
        XCTAssertNil(failed.fingerprint)
        XCTAssertEqual(try Data(contentsOf: BrowserFilterStorage.listTextURL("easyprivacy")), body)
        XCTAssertEqual(try Data(contentsOf: BrowserFilterStorage.engineURL), marker)
        let sourceFingerprint = FilterCompiler.shared.sourceFingerprint(entries: lists)

        await coordinator.updateNow()
        XCTAssertEqual(try Data(contentsOf: BrowserFilterStorage.listTextURL("easyprivacy")), body)
        let index = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(index.fingerprint, sourceFingerprint)
        XCTAssertNotEqual(index.byList["easyprivacy"], [privacyID])
        let rebuilt = try Data(contentsOf: BrowserFilterStorage.engineURL)
        XCTAssertNotEqual(rebuilt, marker)
        let engine = try XCTUnwrap(AdblockEngine(serialized: rebuilt))
        let page = try XCTUnwrap(URL(string: "https://news.example/"))
        let tracker = try XCTUnwrap(URL(string: "https://tracker.example/pixel.js"))
        XCTAssertTrue(engine.shouldBlock(url: tracker, sourceURL: page, type: .script))
        _ = store
    }

    /// An unchanged refresh leaves the engine file alone. A changed list rebuilds the engine,
    /// and an unchanged list keeps its compiled rule list. Bug 3d.4: the rule list key hashed
    /// the converted JSON, whose resource-type arrays come out in a new order on every
    /// conversion, so one changed list made WebKit recompile every list.
    private func stepUnchangedListIsReusedAndAChangedListRebuilds() async throws {
        try resetFilterSandbox()
        let store = try isolatedRuleStore()
        defer { EngineStore.shared.resetForTesting() }
        let stableText = """
        ||ads-one.example^$script,image,stylesheet,xmlhttprequest
        ||ads-two.example^$image,script,font,media,stylesheet
        @@||fine.example^$image,stylesheet,script,font
        ||ads-three.example^$third-party,script,image,stylesheet,subdocument

        """
        try writeFreshList("fixture-stable", text: stableText)
        try writeFreshList("fixture-changing", text: "||tracker-a.example^$script,image,stylesheet\n")
        let lists = [
            listEntry(id: "fixture-stable", url: try XCTUnwrap(URL(string: "https://fixture.example/stable.txt"))),
            listEntry(id: "fixture-changing", url: try XCTUnwrap(URL(string: "https://fixture.example/changing.txt"))),
        ]
        let wroteFirst = await FilterCompiler.shared.compile(entries: lists)
        XCTAssertTrue(wroteFirst)
        let first = try XCTUnwrap(CompiledRuleIndex.load())
        let stableIDs = try XCTUnwrap(first.byList["fixture-stable"])
        XCTAssertFalse(stableIDs.isEmpty)
        let marker = Data("engine-after-first-compile".utf8)
        try marker.write(to: BrowserFilterStorage.engineURL, options: .atomic)

        let wroteUnchanged = await FilterCompiler.shared.compile(entries: lists)
        XCTAssertFalse(wroteUnchanged)
        XCTAssertEqual(try Data(contentsOf: BrowserFilterStorage.engineURL), marker)

        try writeFreshList(
            "fixture-changing",
            text: "||tracker-a.example^$script,image,stylesheet\n||tracker-b.example^$script,image,font\n"
        )
        let wroteChanged = await FilterCompiler.shared.compile(entries: lists)
        XCTAssertTrue(wroteChanged)
        let changed = try XCTUnwrap(CompiledRuleIndex.load())
        XCTAssertEqual(changed.byList["fixture-stable"], stableIDs, "an unchanged list was recompiled")
        XCTAssertNotEqual(changed.byList["fixture-changing"], first.byList["fixture-changing"])
        let rebuilt = try Data(contentsOf: BrowserFilterStorage.engineURL)
        XCTAssertNotEqual(rebuilt, marker)
        let engine = try XCTUnwrap(AdblockEngine(serialized: rebuilt))
        let page = try XCTUnwrap(URL(string: "https://news.example/"))
        let tracker = try XCTUnwrap(URL(string: "https://tracker-b.example/pixel.js"))
        XCTAssertTrue(engine.shouldBlock(url: tracker, sourceURL: page, type: .script))
        _ = store
    }

    private func stepAbsentRecordUsesBundledLibraryWithoutAVersionFloor() async throws {
        try resetFilterSandbox()
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertFalse(AdblockResources.quarantineExists())
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)

        let key = Curve25519.Signing.PrivateKey()
        let payload = Self.resourcePayload("absent-v1")
        setHandler { _ in (200, [:], try Self.signed(payload, key: key, version: 1)) }
        let feed = makeFeed(publicKey: key.publicKey.rawRepresentation.base64EncodedString())
        let accepted = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(accepted)
        XCTAssertEqual(AdblockResourceRecord.read()?.version, 1)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, payload)
        XCTAssertFalse(AdblockResources.quarantineExists())
        XCTAssertEqual(AdblockResources.currentJSON(), String(data: payload, encoding: .utf8))
    }

    private func stepUnreadableRecordIsQuarantinedAndUsesBundledVersionFloor() async throws {
        try resetFilterSandbox()
        let garbage = Data("not-a-record".utf8)
        try garbage.write(to: AdblockResources.recordURL, options: .atomic)
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertEqual(try Data(contentsOf: AdblockResources.corruptRecordURL), garbage)
        XCTAssertNil(AdblockResourceRecord.read())

        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let below = Self.resourcePayload("below-floor")
        let floor = Self.resourcePayload("floor")
        setHandler { _ in
            (200, [:], try Self.signed(below, key: key, version: AdblockResources.bundledVersion - 1))
        }
        let feed = makeFeed(publicKey: publicKey)
        let rejected = await feed.refreshIfStale(hours: 0)
        XCTAssertFalse(rejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertEqual(try Data(contentsOf: AdblockResources.corruptRecordURL), garbage)
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)
        XCTAssertNil(AdblockResourceRecord.read())

        setHandler { _ in
            (200, [:], try Self.signed(floor, key: key, version: AdblockResources.bundledVersion))
        }
        let accepted = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(accepted)
        XCTAssertEqual(AdblockResourceRecord.read()?.version, AdblockResources.bundledVersion)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, floor)
        XCTAssertEqual(try Data(contentsOf: AdblockResources.corruptRecordURL), garbage)
    }

    func testUnreadableRecordReadFailureIsQuarantinedAndUsesBundledFloor() async throws {
        executionTimeAllowance = 120
        let payload = Self.resourcePayload("read-failure-record")
        try writeLibraryRecord(payload, version: 3)
        let stored = try Data(contentsOf: AdblockResources.recordURL)
        // A record that cannot be read (not merely undecodable). Renaming it for
        // quarantine only needs the directory, so 000 permissions exercise the path.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: AdblockResources.recordURL.path)
        defer {
            for url in [AdblockResources.recordURL, AdblockResources.corruptRecordURL] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            }
        }

        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        XCTAssertNil(AdblockResourceRecord.read())
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertTrue(AdblockResources.quarantineExists())
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: AdblockResources.corruptRecordURL.path)
        XCTAssertEqual(try Data(contentsOf: AdblockResources.corruptRecordURL), stored)
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)

        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let below = Self.resourcePayload("read-failure-below-floor")
        setHandler { _ in
            (200, [:], try Self.signed(below, key: key, version: AdblockResources.bundledVersion - 1))
        }
        let feed = makeFeed(publicKey: publicKey)
        let rejected = await feed.refreshIfStale(hours: 0)
        XCTAssertFalse(rejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
        XCTAssertEqual(try Data(contentsOf: AdblockResources.corruptRecordURL), stored)
        XCTAssertEqual(AdblockResources.currentJSON(), bundled)
        XCTAssertNil(AdblockResourceRecord.read())

        let floor = Self.resourcePayload("read-failure-floor")
        setHandler { _ in
            (200, [:], try Self.signed(floor, key: key, version: AdblockResources.bundledVersion))
        }
        let accepted = await feed.refreshIfStale(hours: 0)
        XCTAssertTrue(accepted)
        XCTAssertEqual(AdblockResourceRecord.read()?.version, AdblockResources.bundledVersion)
        XCTAssertEqual(AdblockResourceRecord.read()?.payload, floor)
        XCTAssertTrue(AdblockResources.quarantineExists())
    
        try await stepUnreadableRecordIsQuarantinedAndUsesBundledVersionFloor()
}

    func testDisableCorrectsPublishedEnginesWhileReplacementIsPending() async throws {
        executionTimeAllowance = 240
        let marker = "pending-replacement-marker"
        let page = try await publishRemoteEngine(marker: marker)
        let correction = PublishGate()
        let assignment = PublishGate()
        let once = OneShot()
        defer {
            correction.release()
            assignment.release()
            EngineStore.shared.beforeCorrection = nil
            EngineStore.shared.beforeAssign = nil
            EngineStore.shared.resetForTesting()
        }
        EngineStore.shared.beforeCorrection = { await correction.enter() }
        EngineStore.shared.beforeAssign = {
            if once.fired { return }
            once.fired = true
            await assignment.enter()
        }
        let acceptTask = Task {
            try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: false)))
        }
        await correction.waitUntilEntered()
        XCTAssertEqual(RainConfiguration.storedDocument()?.resources?.enabled, false)
        let original = try XCTUnwrap(EngineStore.shared.engine(for: .standard))
        XCTAssertTrue(try injectedScript(original, page: page.url).contains(marker))

        let candidate = try candidateEngine()
        let replacement = Task {
            await EngineStore.shared.replace(standard: candidate, aggressive: candidate)
        }
        await assignment.waitUntilEntered()
        correction.release()
        try await acceptTask.value
        XCTAssertTrue(EngineStore.shared.engine(for: .standard) === original)
        let corrected = try injectedScript(original, page: page.url)
        XCTAssertFalse(corrected.contains(marker))
        XCTAssertTrue(corrected.contains("syntheticMarker"))
        assignment.release()
        await replacement.value
        let published = try injectedScript(EngineStore.shared.engine(for: .standard), page: page.url)
        XCTAssertFalse(published.contains(marker))
        XCTAssertTrue(published.contains("syntheticMarker"))
        XCTAssertEqual(AdblockResources.currentJSON(), page.bundled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AdblockResources.recordURL.path))
    
        try await stepPendingReplacementDoesNotPublishAStaleLibrary()
        try await stepKillSwitchDuringEngineConstructionPublishesBundledResources()
}

    private func stepPendingReplacementDoesNotPublishAStaleLibrary() async throws {
        try resetFilterSandbox()
        let marker = "stale-assignment-marker"
        let page = try await publishRemoteEngine(marker: marker)
        let assignment = PublishGate()
        let once = OneShot()
        defer {
            assignment.release()
            EngineStore.shared.beforeAssign = nil
            EngineStore.shared.resetForTesting()
        }
        EngineStore.shared.beforeAssign = {
            if once.fired { return }
            once.fired = true
            await assignment.enter()
        }
        let original = try XCTUnwrap(EngineStore.shared.engine(for: .standard))
        let candidate = try candidateEngine()
        let replacement = Task {
            await EngineStore.shared.replace(standard: candidate, aggressive: candidate)
        }
        await assignment.waitUntilEntered()
        XCTAssertTrue(try injectedScript(original, page: page.url).contains(marker))
        try await RainConfiguration.accept(RainConfigDocument(resources: .init(enabled: false)))
        XCTAssertTrue(EngineStore.shared.engine(for: .standard) === original)
        let corrected = try injectedScript(original, page: page.url)
        XCTAssertFalse(corrected.contains(marker))
        XCTAssertTrue(corrected.contains("syntheticMarker"))
        XCTAssertEqual(RainConfiguration.storedDocument()?.resources?.enabled, false)
        assignment.release()
        await replacement.value
        let published = try injectedScript(EngineStore.shared.engine(for: .standard), page: page.url)
        XCTAssertFalse(published.contains(marker))
        XCTAssertTrue(published.contains("syntheticMarker"))
        XCTAssertEqual(AdblockResources.currentJSON(), page.bundled)
    }

    private func clearCustomLists() {
        for entry in FilterListPreferences.customEntries() {
            FilterListPreferences.removeCustom(id: entry.id)
        }
        FilterListPreferences.customURLs = []
    }

    private func resetFilterSandbox() throws {
        let fm = FileManager.default
        if let browserRoot {
            try? fm.setAttributes(
                [.immutable: false, .posixPermissions: 0o644],
                ofItemAtPath: AdblockResources.recordURL.path
            )
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: AdblockResources.corruptRecordURL.path)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: browserRoot.path)
            try? fm.removeItem(at: browserRoot)
            try fm.createDirectory(at: browserRoot, withIntermediateDirectories: true)
        }
        if let directory {
            try? fm.removeItem(at: directory.appendingPathComponent("config.json"))
        }
        clearCustomLists()
        LiveContentRules.shared.clearPublishedGeneration()
        RuleListStore.shared.resetForTesting()
        ContentRuleListIO.storeOverride = nil
        ContentRuleListIO.suppressLookUp = []
        CompiledRuleIndex.failNextSave = false
        FilterCompiler.failNextListCompile = []
        FilterCompiler.blockFloorOverride = nil
        EngineStore.shared.resetForTesting()
        StubHTTP.lock.lock()
        StubHTTP.handler = nil
        StubHTTP.lock.unlock()
    }

    /// Custom and locale-gated catalog rows participate in the same refresh as a shipped list.
    /// A locale the user does not match is not downloaded. Removing a custom list deletes its file.
    private func stepCustomListAndLocaleGate() async throws {
        try resetFilterSandbox()
        let code = Locale.current.language.languageCode?.identifier.lowercased() ?? ""
        XCTAssertFalse(code.isEmpty, "this Mac has no language code; the locale gate cannot be checked")
        let customURL = URL(string: "https://fixture.example/lists/custom.txt")!
        let hostOnly = URL(string: "https://lists.example")!
        let fileURL = URL(fileURLWithPath: "/tmp/rain-custom-list.txt")
        let regionalURL = URL(string: "https://fixture.example/regional.txt")!
        let excludedURL = URL(string: "https://fixture.example/de.txt")!
        let aggressiveURL = URL(string: "https://fixture.example/aggro.txt")!
        let staleURL = URL(string: "https://fixture.example/stale.txt")!
        FilterListPreferences.addCustomURL(customURL)
        FilterListPreferences.addCustomURL(customURL)
        XCTAssertEqual(FilterListPreferences.customURLs.count, 1)
        FilterListPreferences.addCustomURL(hostOnly)
        FilterListPreferences.addCustomURL(fileURL)
        let titled = FilterListPreferences.customEntries()
        XCTAssertEqual(titled.first { $0.url == hostOnly }?.title, "lists.example")
        XCTAssertEqual(titled.first { $0.url == fileURL }?.title, fileURL.absoluteString)
        XCTAssertEqual(titled.first { $0.url == customURL }?.title, "fixture.example/lists/custom.txt")
        FilterListPreferences.removeCustom(id: FilterListPreferences.customID(for: hostOnly))
        FilterListPreferences.removeCustom(id: FilterListPreferences.customID(for: fileURL))

        func entry(
            _ id: String,
            _ url: URL,
            level: FilterListEntry.Level = .standard,
            locales: [String]? = nil,
            enabled: Bool = true
        ) -> FilterListEntry {
            FilterListEntry(
                id: id,
                title: id,
                url: url,
                defaultEnabled: enabled,
                level: level,
                locales: locales,
                updateHours: 24
            )
        }

        let excluded = entry("de-only", excludedURL, locales: ["zz-never"])
        let regional = entry("regional", regionalURL, locales: [code])
        let base = FilterListCatalog(version: 1, lists: [
            excluded,
            regional,
            entry("aggro", aggressiveURL, level: .aggressive),
            entry("custom-stale", staleURL),
            entry("off", excludedURL, enabled: false),
        ])
        XCTAssertTrue(excluded.isRegional)
        let merged = base.includingCustomLists()
        XCTAssertFalse(merged.lists.contains { $0.id == "custom-stale" })
        XCTAssertEqual(merged.lists.filter(\.isCustom).map(\.url), [customURL])
        let standard = merged.enabledEntries(locale: .current, level: .standard, overrides: [:])
        XCTAssertFalse(standard.contains { $0.id == "aggro" || $0.id == "de-only" || $0.id == "off" })
        XCTAssertTrue(standard.contains { $0.id == "regional" })
        XCTAssertTrue(standard.contains { $0.isCustom })
        let forcedOff = merged.enabledEntries(
            locale: .current,
            level: .aggressive,
            overrides: ["regional": false]
        )
        XCTAssertFalse(forcedOff.contains { $0.id == "regional" })
        XCTAssertTrue(forcedOff.contains { $0.id == "aggro" })
        XCTAssertFalse(merged.isEnabled(regional, locale: .current, overrides: ["regional": false]))
        XCTAssertTrue(merged.isEnabled(regional, locale: .current, overrides: [:]))
        let turnedOff = entry("off", excludedURL, enabled: false)
        XCTAssertFalse(merged.isEnabled(turnedOff, locale: .current, overrides: [:]))

        let exact = Locale(identifier: "fr-CA")
        let exactToken = exact.identifier.lowercased()
        let probes = FilterListCatalog(version: 1, lists: [
            entry("exact", regionalURL, locales: [exactToken]),
            entry("blank", regionalURL, locales: [""]),
        ])
        XCTAssertEqual(
            probes.enabledEntries(locale: exact, level: .standard, overrides: [:]).map(\.id),
            ["exact"]
        )
        let traditional = Locale(identifier: "zh-Hant_TW")
        let ident = traditional.identifier.lowercased()
        let language = traditional.language.languageCode?.identifier.lowercased() ?? ""
        if let underscore = ident.firstIndex(of: "_") {
            let head = String(ident[..<underscore])
            if head != language, ident.hasPrefix(head + "_") {
                let prefixed = FilterListCatalog(version: 1, lists: [
                    entry("han", regionalURL, locales: [head]),
                ])
                XCTAssertEqual(
                    prefixed.enabledEntries(locale: traditional, level: .standard, overrides: [:]).map(\.id),
                    ["han"]
                )
            }
        }

        let store = try isolatedRuleStore()
        let hits = URLHits()
        setHandler { request in
            hits.add(request.url)
            let allowed = [customURL, regionalURL, aggressiveURL]
            if allowed.contains(where: { $0 == request.url }) {
                return (200, [:], Data("||tracker.example^\n".utf8))
            }
            return (500, [:], Data())
        }
        let coordinator = BrowserFilterCoordinator()
        coordinator.catalogOverride = merged
        coordinator.downloader = FilterListDownloader(session: stubSession())
        coordinator.resourcesFeed = AdblockResourcesFeed(session: stubSession(), resourcesEnabled: { true })
        coordinator.configRefresh = {}
        await coordinator.updateNow()
        XCTAssertFalse(hits.contains(excludedURL))
        XCTAssertFalse(hits.contains(staleURL))
        XCTAssertTrue(hits.contains(regionalURL))
        XCTAssertTrue(hits.contains(aggressiveURL))
        XCTAssertTrue(hits.contains(customURL))
        let customID = FilterListPreferences.customID(for: customURL)
        let listFile = BrowserFilterStorage.listTextURL(customID)
        XCTAssertTrue(fmFileExists(listFile))
        var overrides = FilterListPreferences.overrides
        overrides[customID] = false
        FilterListPreferences.overrides = overrides
        FilterListPreferences.removeCustom(id: customID)
        XCTAssertNil(FilterListPreferences.overrides[customID])
        XCTAssertFalse(fmFileExists(listFile))
        XCTAssertTrue(FilterListPreferences.customEntries().isEmpty)
        _ = store
    }

    private func fmFileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func shippedBaselineDirectory() throws -> URL {
        let root = try XCTUnwrap(Bundle.main.resourceURL)
        let candidates = [
            root.appendingPathComponent("Browser/Resources/first-run"),
            root.appendingPathComponent("Resources/first-run"),
            root.appendingPathComponent("first-run"),
        ]
        return try XCTUnwrap(candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("easylist.json").path)
                && FileManager.default.fileExists(atPath: $0.appendingPathComponent("easyprivacy.json").path)
        })
    }

    private func writeFreshList(_ id: String, text: String) throws {
        try text.write(to: BrowserFilterStorage.listTextURL(id), atomically: true, encoding: .utf8)
        let meta = FilterListMeta(etag: nil, lastModified: nil, fetched: Date(), bytes: text.utf8.count)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(meta).write(to: BrowserFilterStorage.listMetaURL(id), options: .atomic)
    }

    private func writeLibraryRecord(_ payload: Data, version: Int) throws {
        let record = AdblockResourceRecord(
            version: version,
            etag: nil,
            fetched: Date(),
            bytes: payload.count,
            payload: payload
        )
        try record.encoded().write(to: AdblockResources.recordURL, options: .atomic)
    }

    private func remoteLibrary(_ marker: String) -> String {
        let template = """
        // name: set-constant
        // aliases: set
        (function(){try{/*\(marker)*/var chain="{{1}}";}catch(e){}})();
        """
        let content = Data(template.utf8).base64EncodedString()
        return """
        {"format":2,"resources":[{"name":"set-constant.js","aliases":["set.js"],"kind":"template","content":"\(content)"}]}
        """
    }

    private func publishRemoteEngine(marker: String) async throws -> (url: URL, bundled: String) {
        EngineStore.shared.resetForTesting()
        let remote = remoteLibrary(marker)
        try writeLibraryRecord(Data(remote.utf8), version: 9)
        let rules = "example.com##+js(set, syntheticMarker, undefined)\n"
        let built = try XCTUnwrap(AdblockEngine(rules: rules))
        let bytes = try XCTUnwrap(built.serialized())
        try bytes.write(to: BrowserFilterStorage.engineURL, options: .atomic)
        let page = try XCTUnwrap(URL(string: "https://example.com/synthetic"))
        await EngineStore.shared.loadCritical(.standard)
        let script = try injectedScript(EngineStore.shared.engine(for: .standard), page: page)
        XCTAssertTrue(script.contains(marker))
        let bundled = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        return (page, bundled)
    }

    private func injectedScript(_ engine: AdblockEngine?, page: URL) throws -> String {
        try XCTUnwrap(try XCTUnwrap(engine).cosmeticResources(for: page)).injectedScript
    }

    private func candidateEngine() throws -> AdblockEngine {
        try XCTUnwrap(AdblockEngine(rules: "example.com##+js(set, syntheticMarker, undefined)\n"))
    }

    private nonisolated static func resourcePayload(_ marker: String) -> Data {
        let content = Data(marker.utf8).base64EncodedString()
        let json = """
        {"format":2,"resources":[{"name":"marker.js","aliases":["marker"],"kind":"template","content":"\(content)"}]}
        """
        return Data(json.utf8)
    }

    private nonisolated static func signed(
        _ payload: Data,
        key: Curve25519.Signing.PrivateKey,
        version: Int
    ) throws -> Data {
        let document: [String: Any] = [
            "version": version,
            "payload": payload.base64EncodedString(),
            "signature": try key.signature(for: payload).base64EncodedString(),
        ]
        return try JSONSerialization.data(withJSONObject: document)
    }

    private func stubSession() -> URLSession {
        let configuration = RainNetwork.ephemeralConfiguration()
        configuration.protocolClasses = [StubHTTP.self]
        return URLSession(configuration: configuration)
    }

    private func setHandler(_ handler: @escaping (URLRequest) throws -> (Int, [String: String], Data)) {
        StubHTTP.lock.lock()
        StubHTTP.handler = handler
        StubHTTP.lock.unlock()
    }

    private func makeFeed(
        publicKey: String,
        enabled: @escaping @Sendable () -> Bool = { true },
        writeBytes: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) -> AdblockResourcesFeed {
        AdblockResourcesFeed(
            session: stubSession(),
            resourcesEnabled: enabled,
            verifyKey: publicKey,
            writeBytes: writeBytes
        )
    }

    private func isolatedRuleStore() throws -> WKContentRuleListStore {
        let storeURL = browserRoot.appendingPathComponent("rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        let store = try XCTUnwrap(WKContentRuleListStore(url: storeURL))
        ContentRuleListIO.storeOverride = store
        return store
    }

    private func compileBlock(identifier: String, filter: String) async throws -> WKContentRuleList {
        let json = #"[{"trigger":{"url-filter":"\#(filter)"},"action":{"type":"block"}}]"#
        try await ContentRuleListIO.compile(identifier: identifier, json: json)
        let list = await ContentRuleListIO.lookUp(identifier: identifier)
        return try XCTUnwrap(list)
    }

    private func listEntry(id: String, url: URL) -> FilterListEntry {
        FilterListEntry(
            id: id,
            title: id,
            url: url,
            defaultEnabled: true,
            level: .standard,
            locales: nil,
            updateHours: 24
        )
    }

    private func sizedWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    }

    private func waitForCount(_ server: FixtureServer, path: String, minimum: Int = 1) async -> Int {
        var count = 0
        for _ in 0..<80 {
            count = server.count(path)
            if count >= minimum { return count }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return count
    }

    private func waitUntilSettled(_ webView: WKWebView) async -> Bool {
        for _ in 0..<80 {
            if !webView.isLoading, webView.url != nil { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }
}

private enum RecoveryRefresh {
    case identicalBytes
    case notModified
}

private final class AttemptCount: @unchecked Sendable {
    var count = 0
}

private final class EnabledFlag: @unchecked Sendable {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

private final class StubHTTP: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        Self.lock.unlock()
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (status, headers, body) = try handler(request)
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class URLHits: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func removeAll() {
        lock.lock()
        urls.removeAll()
        lock.unlock()
    }

    func add(_ url: URL?) {
        guard let url else { return }
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    func contains(_ url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return urls.contains(url)
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class ListBodies: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [URL: String]

    init(_ bodies: [URL: String]) { self.bodies = bodies }

    subscript(url: URL) -> String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return bodies[url]
        }
        set {
            lock.lock()
            bodies[url] = newValue
            lock.unlock()
        }
    }
}

@MainActor
private final class ConditionsBox {
    var value = FilterRefreshPolicy.Conditions()
}

@MainActor
private final class CheckBox {
    var check: FilterRefreshSchedule.Check?
}

private final class OneShot: @unchecked Sendable {
    var fired = false
}

private final class PublishGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var didEnter = false
    private var released = false

    func enter() async {
        lock.lock()
        didEnter = true
        let waiter = enteredContinuation
        enteredContinuation = nil
        let already = released
        lock.unlock()
        waiter?.resume()
        if already { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
                return
            }
            releaseContinuation = continuation
            lock.unlock()
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if didEnter {
                lock.unlock()
                continuation.resume()
                return
            }
            enteredContinuation = continuation
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        released = true
        let continuation = releaseContinuation
        releaseContinuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

private final class Pause: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var didEnter = false

    func wait() async {
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            lock.lock()
            didEnter = true
            let waiter = enteredContinuation
            enteredContinuation = nil
            lock.unlock()
            waiter?.resume()
            entered.resume()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if didEnter {
                lock.unlock()
                continuation.resume()
                return
            }
            enteredContinuation = continuation
            lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        opened = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    private var opened = false
}

private final class RecorderBox {
    var rulesReturned = false
    var loadedAfterRules = false
    weak var webView: RecordingWebView?
}

private final class RecordingWebView: WKWebView {
    var loads: [URL] = []
    var onLoad: (() -> Void)?

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url { loads.append(url) }
        onLoad?()
        return nil
    }
}

private struct MetaWriteFailure: Error {}

private final class MetaWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class RequestHold: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private var didEnter = false
    private var released = false

    func blockUntilReleased() {
        lock.lock()
        if released {
            lock.unlock()
            return
        }
        didEnter = true
        lock.unlock()
        entered.signal()
        release.wait()
    }

    func waitUntilEntered() async -> Bool {
        for _ in 0..<200 {
            lock.lock()
            let ready = didEnter
            lock.unlock()
            if ready { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    func releaseWaiter() {
        lock.lock()
        let already = released
        released = true
        lock.unlock()
        if !already { release.signal() }
    }
}

/// Loopback fixture. `holdPath` keeps that response open until `completeHeld`.
private final class FixtureServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private let documentHTML: String
    private let holdPath: String?
    private let release = DispatchSemaphore(value: 0)
    private var counts: [String: Int] = [:]
    private var stopped = false
    private var heldClient: Int32 = -1
    private var responded = false
    private var heldSeen = false
    private var released = false
    private var heldBody = ""

    var didRespond: Bool {
        lock.lock()
        defer { lock.unlock() }
        return responded
    }

    private let pages: [String: String]

    init(documentHTML: String, holdPath: String? = nil, pages: [String: String] = [:]) throws {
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
        self.documentHTML = documentHTML
        self.pages = pages
        self.holdPath = holdPath
        port = UInt16(bigEndian: boundAddress.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    func count(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[path] ?? 0
    }

    func waitUntilHeld() async -> Bool {
        for _ in 0..<200 {
            lock.lock()
            let ready = heldSeen
            lock.unlock()
            if ready { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    func waitUntilResponded() async -> Bool {
        for _ in 0..<100 {
            if didRespond { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    func clientStillConnected() -> Bool {
        lock.lock()
        let fd = heldClient
        lock.unlock()
        guard fd >= 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: 1)
        let count = recv(fd, &buffer, 1, MSG_PEEK | MSG_DONTWAIT)
        if count == 0 { return false }
        if count < 0, errno != EAGAIN, errno != EWOULDBLOCK { return false }
        return true
    }

    func completeHeld(body: String) {
        lock.lock()
        heldBody = body
        released = true
        lock.unlock()
        release.signal()
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        let client = heldClient
        lock.unlock()
        if already { return }
        release.signal()
        if client >= 0 { close(client) }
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
            Thread { [weak self] in self?.handle(client) }.start()
        }
    }

    private func handle(_ client: Int32) {
        var yes: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        let request = readRequest(client)
        let path = requestPath(request)
        lock.lock()
        counts[path, default: 0] += 1
        lock.unlock()
        if path == holdPath {
            lock.lock()
            heldClient = client
            heldSeen = true
            let already = released
            lock.unlock()
            if !already { release.wait() }
            lock.lock()
            let body = heldBody.isEmpty ? documentHTML : heldBody
            let done = stopped
            lock.unlock()
            if !done {
                send(client, http(status: "200 OK", type: "text/html", body: body))
            }
            lock.lock()
            responded = true
            if heldClient == client { heldClient = -1 }
            lock.unlock()
            close(client)
            return
        }
        let type = path.hasSuffix(".js") ? "application/javascript" : "text/html"
        let body = path.hasSuffix(".js") ? "/*\(path)*/" : (pages[path] ?? documentHTML)
        send(client, http(status: "200 OK", type: type, body: body))
        close(client)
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
        guard let line = request.split(separator: "\r\n", maxSplits: 1).first else { return "/" }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        let raw = String(parts[1])
        let path = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        return path.isEmpty ? "/" : path
    }

    private func http(status: String, type: String, body: String) -> String {
        "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
    }

    private func send(_ client: Int32, _ text: String) {
        text.withCString { pointer in
            var offset = 0
            let total = strlen(pointer)
            while offset < total {
                let wrote = write(client, pointer.advanced(by: offset), total - offset)
                if wrote <= 0 { return }
                offset += wrote
            }
        }
    }
}
