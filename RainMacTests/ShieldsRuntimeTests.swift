// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Page-runtime Shields on loopback fixtures. No network hosts.
@MainActor
final class ShieldsRuntimeTests: XCTestCase {
    private static let rules = """
    /listed.js
    /engine-only.js
    /news-listed.js
    /org-listed.js
    127.0.0.1##.rain-ad
    127.0.0.1##+js(set-constant, adConfig.enabled, false)
    news.example.co.uk##.rain-ad
    news.example.co.uk##+js(set-constant, adConfig.enabled, false)
    example.org##.rain-ad
    example.org##+js(set-constant, adConfig.enabled, false)
    """

    private var directory: URL!
    private var sessions: [BrowserSession] = []
    private var workspaces: [BrowserWorkspace] = []
    private var savedTabbing = false

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        ContentRuleListIO.storeOverride = nil
        SiteShields.install(MemorySiteShieldSettingsStore())
        let resources = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let engine = try XCTUnwrap(AdblockEngine(rules: Self.rules))
        XCTAssertTrue(engine.useResources(json: resources))
        EngineStore.shared.engineOverride = engine
        preparedEngine = engine
    }

    override func tearDown() async throws {
        EngineStore.shared.engineOverride = nil
        EngineStore.shared.suppressEnginesForTesting = false
        RequestHandler.afterEngineQuery = nil
        RequestHandler.didQueryEngineForTesting = nil
        BrowserRuntime.heldPolicyGateForTesting = nil
        BrowserRuntime.didAllowHeldPolicyForTesting = nil
        BrowserRuntime.didBindRedirectForTesting = nil
        DocumentHandler.beforeHello = nil
        DocumentHandler.didHideForTesting = nil
        DocumentRegistry.mainCap = 16
        DocumentRegistry.childCap = 128
        DocumentRecord.persistedCosmeticCap = 2_000
        ContentRuleListIO.storeOverride = nil
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        SiteShields.install(MemorySiteShieldSettingsStore())
        for session in sessions {
            session.close()
        }
        sessions = []
        for workspace in workspaces {
            workspace.closeAll(recordClosedTabs: false)
        }
        workspaces = []
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testListedRequestCosmeticAndScriptletCountOnAFixturePage() async throws {
        executionTimeAllowance = 600
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        var initialContributors: [ObjectIdentifier] = []
        BrowserStats.onIncrementForTesting = { initialContributors.append($0) }
        defer { BrowserStats.onIncrementForTesting = nil }
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let settled = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/page" }
        XCTAssertTrue(settled, "fixture page did not commit")
        let counted = await waitUntil {
            runtime.blockedRequestCount == 1
                && runtime.cosmeticHits == 1
                && runtime.injectedScriptletCount == 1
                && runtime.blockedOnThisPage == 2
                && runtime.observedBlockedLoadCount == 1
        }
        XCTAssertTrue(
            counted,
            "expected requests=1 cosmetic=1 scriptlets=1 page=2 observed=1, got request=\(runtime.blockedRequestCount) cosmetic=\(runtime.cosmeticHits) scriptlets=\(runtime.injectedScriptletCount) page=\(runtime.blockedOnThisPage) observed=\(runtime.observedBlockedLoadCount)"
        )
        XCTAssertEqual(initialContributors.filter { $0 == ObjectIdentifier(runtime) }.count, 2,
                       "settle must persist one query denial and one cosmetic increment")
        XCTAssertEqual(runtime.blockedRequestCount, 1)
        XCTAssertEqual(runtime.cosmeticHits, 1)
        XCTAssertEqual(runtime.injectedScriptletCount, 1)
        XCTAssertEqual(runtime.blockedOnThisPage, 2)
        XCTAssertEqual(session.blockedOnThisPage, 2)
        XCTAssertEqual(runtime.observedBlockedLoadCount, 1)
        XCTAssertEqual(server.count("/listed.js"), 0)
        let display = await evalString(runtime.webView, Self.adDisplayScript)
        XCTAssertEqual(display, "none")
        let enabled = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertEqual(enabled, "false")
        let gpc = await evalString(runtime.webView, "String(navigator.globalPrivacyControl)")
        XCTAssertEqual(gpc, "true")
        let style = await evalString(runtime.webView, "document.querySelector('style[data-rain-cf]') ? 'yes' : 'no'")
        XCTAssertEqual(style, "yes")
    
        try await stepForgedEventsAreDeduplicatedAndCapped()
        try await stepFragmentNavigationKeepsTheBlockEpochAndANewDocumentResetsIt()
        try await stepReloadOfFragmentURLResolvesShieldsAgain()
        try await againIfUncached { try await stepPostToFragmentURLIsANewDocument() }
        try await againIfUncached { try await stepRestoredPageKeepsItsIdentity() }
        try await againIfUncached { try await stepRestoredChildDecidesUnderCurrentPolicy() }
        try await againIfUncached { try await stepRestoredCrossOriginChildUsesItsOwnersPolicy() }
        try await stepCosmeticPersistenceIsCapped()
        try await againIfUncached { try await stepEvictedOwnerReleasesChildren() }
        try await againIfUncached { try await stepEvictedOwnerReleasesChildren(createDescendant: true) }
        try await stepEvictedChildRefreshesRetainedOwner()
        try await againIfUncached { try await stepForgedAllowanceSurvivesEvictionAndTermination() }
        try await stepResponseSuspensionAndCancellation()
        try await stepUnavailableQueueExpiresWithoutCaching()
}

    private func stepForgedEventsAreDeduplicatedAndCapped() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: Self.cleanPage())
        defer { server.stop() }
        let session = try await open(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page")), rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let loaded = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/page" }
        XCTAssertTrue(loaded, "P1-6 quiet forged-event document must commit")
        let runtimeID = ObjectIdentifier(runtime)
        var persistedByThisRuntime = 0
        BrowserStats.onIncrementForTesting = { if $0 == runtimeID { persistedByThisRuntime += 1 } }
        defer { BrowserStats.onIncrementForTesting = nil }
        let before = runtime.blockedRequestCount
        let observedBefore = runtime.observedBlockedLoadCount
        let handler = "rainRequest_" + String(BrowserScripts.launchToken.prefix(8))
        _ = await evalString(runtime.webView, "window.String=function(){return '2';};")
        // An absent webkit/messageHandlers object also means the transport is
        // unreachable. Optional chaining preserves typeof's string result instead
        // of throwing before typeof can inspect the handler.
        let exposed = await evalString(runtime.webView, "typeof window.webkit?.messageHandlers?.['\(handler)']")
        XCTAssertEqual(exposed, "undefined", "P1-6 request transport must be isolated; feat exposes the page handler")
        let documentHandler = "rainDocument_" + String(BrowserScripts.launchToken.prefix(8))
        let helloExposed = await evalString(runtime.webView, "typeof window.webkit?.messageHandlers?.['\(documentHandler)']")
        XCTAssertEqual(helloExposed, "undefined", "P1-6 identity transport must be isolated")
        let bridgeExposed = await evalString(runtime.webView, "typeof window.__rain__?.postMessage + ':' + typeof window.__rain__?.postMessageWithReply")
        XCTAssertEqual(bridgeExposed, "undefined:undefined", "P1-6 page API must not expose the isolated bridge")
        _ = await evalString(runtime.webView, """
        window.String=function(){return '2';};
        window.forgeSeen=new Set();
        document.addEventListener('\(Self.replyEvent)',function(e){
          if(e.detail && /^dup[0-9]+$/.test(e.detail.id)) {
            window.forgeSeen.add(e.detail.id); document.documentElement.dataset.replies=''+window.forgeSeen.size;
          }
        });
        for(var i=0;i<50;i++) document.dispatchEvent(new CustomEvent('\(Self.requestEvent)',{
          detail:{id:'dup'+i,url:location.origin+'/engine-only.js?forged',type:'xmlhttprequest',observed:false,document:'2',blocked:true}
        }));
        """)
        let replied = await waitUntil {
            await self.evalString(runtime.webView, "document.documentElement.dataset.replies") == "50"
        }
        XCTAssertTrue(replied, "P1-6 all 50 forged requests must receive rain-rep; feat has no event bridge")
        guard replied else { return }
        var replayQueries = 0
        RequestHandler.didQueryEngineForTesting = { url in
            if url.query == "replay" { replayQueries += 1 }
        }
        defer { RequestHandler.didQueryEngineForTesting = nil }
        _ = await evalString(runtime.webView, """
        window.replayReplies=0;
        document.addEventListener('\(Self.replyEvent)',function(e){
          if(e.detail.id==='dup0') window.replayReplies++;
          if(e.detail.id==='replayFence') document.documentElement.dataset.replayFence='done';
        });
        document.dispatchEvent(new CustomEvent('\(Self.requestEvent)',{
          detail:{id:'dup0',url:location.origin+'/engine-only.js?replay',type:'xmlhttprequest',observed:false}
        }));
        document.dispatchEvent(new CustomEvent('\(Self.requestEvent)',{
          detail:{id:'replayFence',url:location.origin+'/rain-replay-fence.txt',type:'script',observed:false}
        }));
        """)
        let replayFence = await waitUntil {
            await self.evalString(runtime.webView, "document.documentElement.dataset.replayFence") == "done"
        }
        XCTAssertTrue(replayFence, "P1-6 replay fence must complete")
        let replayReplies = await evalString(runtime.webView, "window.replayReplies")
        XCTAssertEqual(replayReplies, "0", "P1-6 completed IDs must never reply again")
        XCTAssertEqual(replayQueries, 0, "P1-6 completed IDs must never query again")
        RequestHandler.didQueryEngineForTesting = nil

        XCTAssertEqual(runtime.blockedRequestCount, before + 1, "P1-6 50 identical forged URLs must count exactly once")
        XCTAssertEqual(persistedByThisRuntime, 1, "P1-6 duplicate forged denials must persist exactly once")
        XCTAssertEqual(server.count("/engine-only.js"), 0, "P1-6 forged queries must perform no fetch")
        _ = await evalString(runtime.webView, """
        document.addEventListener('\(Self.replyEvent)',function(e){
          if(e.detail && e.detail.id==='observed1') document.documentElement.dataset.observedReply='done';
        });
        document.dispatchEvent(new CustomEvent('\(Self.requestEvent)',{
          detail:{id:'observed1',url:location.origin+'/listed.js?forged=1',type:'script',observed:true,document:'2',blocked:true}
        }));
        """)
        let observedDone = await waitUntil {
            await self.evalString(runtime.webView, "document.documentElement.dataset.observedReply") == "done"
        }
        XCTAssertTrue(observedDone, "P1-6 forged observed report must settle before count assertions")
        XCTAssertEqual(runtime.observedBlockedLoadCount, observedBefore + 1, "P1-6 isolated observed hint must enter the bounded set")
        XCTAssertEqual(runtime.blockedRequestCount, before + 1, "P1-6 observed hint must not count as a denied query")
        XCTAssertEqual(persistedByThisRuntime, 1, "P1-6 observed hint must not persist")
        XCTAssertEqual(server.count("/listed.js"), 0, "P1-6 forged observed hint must perform no fetch")

        // A fresh document gives the allowance check all 500 slots; the duplicate
        // check above has already spent one slot in its own document.
        runtime.webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/clean"))))
        let fresh = await waitUntil {
            !runtime.webView.isLoading && runtime.webView.url?.path == "/clean"
                && runtime.currentMainDocumentForTesting?.documentID == runtime.documentID
        }
        XCTAssertTrue(fresh, "P1-6 allowance document must commit")
        let allowanceMain = try XCTUnwrap(runtime.currentMainDocumentForTesting)
        let querySlots = DocumentRecord.persistedQueryCap - allowanceMain.spent.queries
        let pageSlots = DocumentRecord.persistedQueryCap - allowanceMain.countedQueryURLs.count
        let countBeforeAllowance = runtime.blockedRequestCount
        let persistedBeforeAllowance = persistedByThisRuntime
        _ = await evalString(runtime.webView, """
        window.String=function(){return '2';};
        window.allowanceSeen=new Set();
        document.addEventListener('\(Self.replyEvent)',function(e){
          if(e.detail && /^cap[0-9]+$/.test(e.detail.id)) {
            window.allowanceSeen.add(e.detail.id); document.documentElement.dataset.capReplies=''+window.allowanceSeen.size;
          }
        });
        """)
        for start in stride(from: 0, to: 600, by: 8) {
            _ = await evalString(runtime.webView, """
            for(var i=\(start);i<\(start + 8);i++) document.dispatchEvent(new CustomEvent('\(Self.requestEvent)',{
              detail:{id:'cap'+i,url:location.origin+'/engine-only.js?f='+i,type:'xmlhttprequest',observed:false,document:'2',blocked:true}
            }));
            """)
            let batch = await waitUntil {
                await self.evalString(runtime.webView, "document.documentElement.dataset.capReplies") == "\(start + 8)"
            }
            XCTAssertTrue(batch, "P1-6 batch starting at \(start) must receive all eight replies before the next batch")
            guard batch else { return }
        }
        // Account for every slot already spent before the forged batch.
        XCTAssertEqual(runtime.blockedRequestCount, countBeforeAllowance + pageSlots, "P1-6 600 distinct denials must consume exactly 500 query slots")
        XCTAssertEqual(persistedByThisRuntime, persistedBeforeAllowance + querySlots, "P1-6 persistent query allowance must be exactly 500")
        XCTAssertEqual(server.count("/engine-only.js"), 0, "P1-6 allowance queries must perform no fetch")
    }

    private func stepRestoredPageKeepsItsIdentity() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.restorablePage(port: server.port), pages: ["/clean": Self.cleanPage()])
        setFixtureShields(false)
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let first = await waitUntil {
            await self.evalString(runtime.webView, "document.documentElement.dataset.last") == "ok"
        }
        XCTAssertTrue(first, "P1-1 initial Shields-off ?same must settle as ok")
        XCTAssertEqual(server.targetCount("/engine-only.js?same"), 1, "P1-1 initial ?same must be served once")
        XCTAssertEqual(runtime.blockedRequestCount, 0, "P1-1 initial off document must have no denials")
        let persisted = await evalString(runtime.webView, "document.documentElement.dataset.persisted")
        XCTAssertNil(persisted, "P1-1 persisted oracle must be absent before leaving A")
        let loads = server.count("/page")
        let runtimeID = ObjectIdentifier(runtime)
        var persistedByThisRuntime = 0
        BrowserStats.onIncrementForTesting = { if $0 == runtimeID { persistedByThisRuntime += 1 } }
        defer { BrowserStats.onIncrementForTesting = nil }
        let clean = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/clean"))
        runtime.webView.load(URLRequest(url: clean))
        let away = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/clean" }
        XCTAssertTrue(away, "P1-1 clean destination must commit before Back")
        setFixtureShields(true)
        let cachedLoads1 = server.count("/page")
        runtime.webView.goBack()
        let restored = try await waitForCachedRestore(server, loads: cachedLoads1) {
            let n = await self.evalString(runtime.webView, "document.documentElement.dataset.persisted")
            let last = await self.evalString(runtime.webView, "document.documentElement.dataset.last")
            return n == "1" && last == "blocked"
        }
        XCTAssertTrue(restored, "P1-1 first restore must deny ?same with A's retained identity; feat lacks an off-page wrapper")
        XCTAssertEqual(server.count("/page"), loads, "P1-1 must restore the cached realm, not reload")
        XCTAssertEqual(server.targetCount("/engine-only.js?same"), 1, "P1-1 restored ?same must not be served")
        XCTAssertEqual(runtime.blockedRequestCount, 1, "P1-1 first restored denial must count once")
        XCTAssertTrue(runtime.isBlockingEnabled, "P1-1 restore must refresh the owner's on policy")
        XCTAssertEqual(persistedByThisRuntime, 1, "P1-1 the first restored denial must persist exactly once")

        let hold = QueryHold()
        RequestHandler.afterEngineQuery = { await hold.wait() }
        defer { RequestHandler.afterEngineQuery = nil; hold.resumeAll() }
        _ = await evalString(runtime.webView, "fetch('/engine-only.js?held').then(function(){document.documentElement.dataset.held='ok';},function(){document.documentElement.dataset.held='blocked';});")
        let arrived = await waitUntil { hold.arrived >= 1 }
        XCTAssertTrue(arrived, "P1-1 held query must reach the engine before goForward; feat's originally off page has no wrapper")
        guard arrived else { return }
        runtime.webView.goForward()
        let forward = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/clean" }
        XCTAssertTrue(forward, "P1-1 forward destination must settle before policy change")
        setFixtureShields(false)
        let cachedLoads2 = server.count("/page")
        runtime.webView.goBack()
        let second = try await waitForCachedRestore(server, loads: cachedLoads2) {
            await self.evalString(runtime.webView, "document.documentElement.dataset.persisted") == "2"
        }
        XCTAssertTrue(second, "P1-1 second Back must restore the same realm")
        RequestHandler.afterEngineQuery = nil
        hold.resumeAll()
        let off = await waitUntil {
            let last = await self.evalString(runtime.webView, "document.documentElement.dataset.last")
            let held = await self.evalString(runtime.webView, "document.documentElement.dataset.held")
            return last == "ok" && held == "ok"
        }
        XCTAssertTrue(off, "P1-1 held completion must retry under the restored off policy, never count a stale denial")
        XCTAssertEqual(server.targetCount("/engine-only.js?same"), 2, "P1-1 second restore must serve ?same a second time")
        XCTAssertEqual(runtime.blockedRequestCount, 1, "P1-1 stale query must not count; A's old count must survive")
        XCTAssertEqual(persistedByThisRuntime, 1, "P1-1 stale completion must not persist")
        runtime.webView.goForward()
        let awayAgain = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/clean" }
        XCTAssertTrue(awayAgain, "P1-1 third Back requires the clean destination")
        setFixtureShields(true)
        let cachedLoads3 = server.count("/page")
        runtime.webView.goBack()
        let third = try await waitForCachedRestore(server, loads: cachedLoads3) {
            let n = await self.evalString(runtime.webView, "document.documentElement.dataset.persisted")
            let last = await self.evalString(runtime.webView, "document.documentElement.dataset.last")
            return n == "3" && last == "blocked"
        }
        XCTAssertTrue(third, "P1-1 third restore must clear the cached allow and deny ?same")
        XCTAssertEqual(server.count("/page"), loads, "P1-1 all restores must preserve A's realm")
        XCTAssertEqual(server.targetCount("/engine-only.js?same"), 2, "P1-1 cached allow must not serve a third ?same")
        XCTAssertEqual(runtime.blockedRequestCount, 1, "P1-1 third restore must preserve URL deduplication, final count exactly 1")
        XCTAssertEqual(persistedByThisRuntime, 1, "P1-1 repeated restored denial must never persist again")
    }

    private func stepEvictedOwnerReleasesChildren(createDescendant: Bool = false) async throws {
        isolateRuntime()
        DocumentRegistry.childCap = 2
        DocumentRegistry.mainCap = 1
        defer { DocumentRegistry.childCap = 128; DocumentRegistry.mainCap = 16 }
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        let descendant = createDescendant ? """
          var d=document.createElement('iframe');
          d.onload=function(){
            d.contentWindow.eval("fetch('/engine-only.js?d').then(function(){document.documentElement.dataset.last='ok';},function(){document.documentElement.dataset.last='blocked';});");
          };
          document.body.appendChild(d);
        """ : ""
        let frame = """
        <!doctype html><html><body><script>
        var n=0;
        addEventListener('pageshow',function(e){
          if(!e.isTrusted || !e.persisted) return;
          document.documentElement.dataset.persisted=++n;
          fetch('/engine-only.js?child').then(function(){document.documentElement.dataset.last='ok';},
            function(){document.documentElement.dataset.last='blocked';});
          \(descendant)
        });
        </script></body></html>
        """
        server.setPages(documentHTML: Self.cleanPage() + "<iframe src='/frame'></iframe><script>" + Self.restoreLifecycle + "</script>",
                        pages: ["/frame": frame, "/clean": Self.cleanPage()])
        setFixtureShields(false, host: "localhost")
        let session = try await open(URL(string: "http://127.0.0.1:\(server.port)/page")!, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let registered = await waitUntil {
            !runtime.webView.isLoading && (runtime.currentMainDocumentForTesting?.childIDs.count ?? 0) == 1
        }
        XCTAssertTrue(registered)
        let main = try XCTUnwrap(runtime.currentMainDocumentForTesting)
        let epoch = main.epoch
        let childID = try XCTUnwrap(main.childIDs.first)
        XCTAssertEqual(runtime.registryForTesting.record(childID)?.ownerID, main.documentID, "owner handshake")
        _ = await evalString(runtime.webView, "for(var i=0;i<3;i++) document.body.appendChild(document.createElement('iframe'));")
        let evicted = await waitUntil { runtime.registryForTesting.record(childID) == nil && runtime.registryForTesting.wasIssued(childID + 3) }
        XCTAssertTrue(evicted, "C must be evicted before A leaves")
        runtime.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/clean")!))
        let away = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.host == "localhost" }
        XCTAssertTrue(away)
        XCTAssertNil(runtime.registryForTesting.record(main.documentID))
        let hold = QueryHold()
        var freshChildHellos = 0
        DocumentHandler.beforeHello = { h in
            if !h.restored && h.document == nil && h.owner == nil { freshChildHellos += 1 }
            if h.restored && h.document == h.owner { await hold.wait() }
        }
        defer { DocumentHandler.beforeHello = nil; hold.resumeAll() }
        let cachedLoads4 = server.count("/page")
        runtime.webView.goBack()
        let parked = try await waitForCachedRestore(server, loads: cachedLoads4) {
            hold.arrived >= 1 && runtime.parkedCountForTesting >= (createDescendant ? 2 : 1)
                && (!createDescendant || freshChildHellos >= 1)
        }
        XCTAssertTrue(parked, "unknown owner's restored child must be inserted while the main hello is held")
        DocumentHandler.beforeHello = nil; hold.resumeAll()
        let done = await waitUntil {
            let c = await self.evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.last")
            let d = await self.evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.querySelector('iframe')?.contentDocument?.documentElement.dataset.last")
            return c == "blocked" && (!createDescendant || d == "blocked") && runtime.parkedCountForTesting == 0
        }
        XCTAssertTrue(done, "A's adoption must release C and C's newly created D under A's policy")
        XCTAssertEqual(runtime.blockedRequestEpoch, epoch)
        XCTAssertTrue(runtime.isBlockingEnabled)
        XCTAssertEqual(runtime.blockedRequestCount, createDescendant ? 2 : 1, "only C, and D when created, count into the fresh A record")
        let persisted = await evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.persisted")
        XCTAssertEqual(persisted, "1", "C's realm must survive eviction")
        XCTAssertEqual(server.count("/engine-only.js"), 0)
    }

    private func stepEvictedChildRefreshesRetainedOwner() async throws {
        // The same child-first flow additionally runs with C absent and A retained.
        DocumentRegistry.childCap = 2
        defer { DocumentRegistry.childCap = 128 }
        try await againIfUncached { try await stepRestoredChildDecidesUnderCurrentPolicy(evictChild: true) }
    }

    private func forgeBatch(_ runtime: BrowserRuntime, prefix: String) async -> Bool {
        _ = await evalString(runtime.webView, """
        window.batchSeen=new Set(); document.documentElement.dataset.batchReplies='0';
        document.addEventListener('\(Self.replyEvent)',function(e){
          if(e.detail && e.detail.id.indexOf('\(prefix)')===0) {
            window.batchSeen.add(e.detail.id); document.documentElement.dataset.batchReplies=''+window.batchSeen.size;
          }
        });
        """)
        for start in stride(from: 0, to: 600, by: 8) {
            _ = await evalString(runtime.webView, """
            for(var i=\(start);i<\(start + 8);i++) document.dispatchEvent(new CustomEvent('\(Self.requestEvent)',{
              detail:{id:'\(prefix)'+i,url:location.origin+'/engine-only.js?\(prefix)='+i,type:'xmlhttprequest',observed:false}
            }));
            """)
            let done = await waitUntil { await self.evalString(runtime.webView, "document.documentElement.dataset.batchReplies") == "\(start + 8)" }
            if !done { XCTFail("forged batch \(prefix) \(start) did not settle"); return false }
        }
        return true
    }

    private func stepForgedAllowanceSurvivesEvictionAndTermination() async throws {
        isolateRuntime()
        DocumentRegistry.mainCap = 1
        defer { DocumentRegistry.mainCap = 16 }
        let server = try FixtureServer(documentHTML: Self.cleanPage() + "<script>" + Self.restoreLifecycle + "</script>")
        defer { server.stop() }
        server.setPages(documentHTML: Self.cleanPage() + "<script>" + Self.restoreLifecycle + "</script>", pages: ["/clean": Self.cleanPage()])
        setFixtureShields(false, host: "localhost")
        let session = try await open(URL(string: "http://127.0.0.1:\(server.port)/page")!, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let loaded = await waitUntil { !runtime.webView.isLoading && runtime.currentMainDocumentForTesting != nil }
        XCTAssertTrue(loaded)
        let main = try XCTUnwrap(runtime.currentMainDocumentForTesting)
        let epoch = main.epoch
        let runtimeID = ObjectIdentifier(runtime)
        var increments = 0
        BrowserStats.onIncrementForTesting = { if $0 == runtimeID { increments += 1 } }
        defer { BrowserStats.onIncrementForTesting = nil }
        guard await forgeBatch(runtime, prefix: "f") else { return }
        XCTAssertEqual(runtime.blockedRequestCount, DocumentRecord.persistedQueryCap)
        XCTAssertEqual(increments, DocumentRecord.persistedQueryCap)
        // Exercise the cosmetic allowance too, through the actual counting sink.
        runtime.noteCosmeticHits(DocumentRecord.persistedCosmeticCap, in: main)
        let spent = increments
        for (index, terminate) in [false, true].enumerated() {
            runtime.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/clean")!))
            let away = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.host == "localhost" }
            XCTAssertTrue(away)
            XCTAssertNil(runtime.registryForTesting.record(main.documentID))
            if terminate {
                // Existing delegate seam used by HistoryNavigationTests and ShieldsPopoverTests.
                // Simulates notification; it does not kill a WebKit process.
                runtime.webViewWebContentProcessDidTerminate(runtime.webView)
            }
            let cachedLoads5 = server.count("/page")
            runtime.webView.goBack()
            let restored = try await waitForCachedRestore(server, loads: cachedLoads5) {
                await self.evalString(runtime.webView, "document.documentElement.dataset.persisted") == "\(index + 1)" && runtime.blockedRequestEpoch == epoch
            }
            XCTAssertTrue(restored, "Back must restore A's realm after eviction/termination notification")
            let recreated = try XCTUnwrap(runtime.currentMainDocumentForTesting)
            XCTAssertTrue(recreated.spent === main.spent)
            guard await forgeBatch(runtime, prefix: terminate ? "h" : "g") else { return }
            runtime.noteCosmeticHits(100, in: recreated)
            XCTAssertEqual(runtime.blockedRequestCount, DocumentRecord.persistedQueryCap)
            XCTAssertEqual(increments, spent, "eviction and process termination must never replenish either allowance")
        }
        XCTAssertEqual(server.count("/page"), 1, "A must survive in bfcache")
        XCTAssertEqual(server.count("/engine-only.js"), 0)
    }

    private func stepResponseSuspensionAndCancellation() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: Self.cleanPage())
        defer { server.stop() }
        server.holdBody("/off")
        setFixtureShields(false, host: "localhost")
        let session = try await open(URL(string: "http://127.0.0.1:\(server.port)/page")!, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let loaded = await waitUntil { !runtime.webView.isLoading && runtime.currentMainDocumentForTesting != nil }
        XCTAssertTrue(loaded)
        runtime.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/off")!))
        let headers = await waitUntil { runtime.isMainFrameProvisional && server.headersSent("/off") }
        XCTAssertTrue(headers)
        // Ask repeatedly with fresh URLs until response policy has removed the lists.
        // Completion of each element is the oracle, never elapsed time or a rule-list counter.
        let suspended = await waitUntil {
            _ = await self.evalString(runtime.webView, """
            document.documentElement.dataset.w2a='';var s=document.createElement('script');
            s.onload=function(){document.documentElement.dataset.w2a='loaded';};
            s.onerror=function(){document.documentElement.dataset.w2a='error';};
            s.src='/listed.js?w2a=1&n='+Math.random();document.body.appendChild(s);
            """)
            let settled = await self.waitUntil(timeoutSeconds: 1) {
                let result = await self.evalString(runtime.webView, "document.documentElement.dataset.w2a")
                return result == "loaded" || result == "error"
            }
            guard settled else { return false }
            return await self.evalString(runtime.webView, "document.documentElement.dataset.w2a") == "loaded"
        }
        XCTAssertTrue(suspended, "W2a must stay open after headers while the body is held")
        XCTAssertTrue(runtime.isMainFrameProvisional)
        runtime.webView.stopLoading()
        let cancelled = await waitUntil { !runtime.isMainFrameProvisional }
        XCTAssertTrue(cancelled)
        _ = await evalString(runtime.webView, """
        document.documentElement.dataset.w2a='';var s=document.createElement('script');
        s.onload=function(){document.documentElement.dataset.w2a='loaded';};
        s.onerror=function(){document.documentElement.dataset.w2a='error';};
        s.src='/listed.js?w2a=2';document.body.appendChild(s);
        """)
        let terminal = await waitUntil {
            let value = await self.evalString(runtime.webView, "document.documentElement.dataset.w2a")
            return value == "loaded" || value == "error"
        }
        XCTAssertTrue(terminal)
        let blocked = await evalString(runtime.webView, "document.documentElement.dataset.w2a")
        XCTAssertEqual(blocked, "error", "cancellation must restore the surviving page's lists")
        XCTAssertEqual(server.targetCount("/listed.js?w2a=2"), 0)
    }

    private func stepUnavailableQueueExpiresWithoutCaching() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: Self.cleanPage())
        defer { server.stop() }
        let session = try await open(URL(string: "http://127.0.0.1:\(server.port)/page")!, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let loaded = await waitUntil { !runtime.webView.isLoading && runtime.currentMainDocumentForTesting != nil }
        XCTAssertTrue(loaded)
        let main = try XCTUnwrap(runtime.currentMainDocumentForTesting)
        EngineStore.shared.suppressEnginesForTesting = true
        defer { EngineStore.shared.suppressEnginesForTesting = false }
        let fetch = "document.documentElement.dataset.last='';fetch('/engine-only.js?queue').then(function(){document.documentElement.dataset.last='ok';},function(){document.documentElement.dataset.last='blocked';});"
        _ = await evalString(runtime.webView, fetch)
        let allowed = await waitUntil(timeoutSeconds: 3) {
            await self.evalString(runtime.webView, "document.documentElement.dataset.last") == "ok"
        }
        XCTAssertTrue(allowed, "unready must expire within the deadline, allowing once")
        XCTAssertEqual(runtime.parkedCountForTesting, 0)
        EngineStore.shared.suppressEnginesForTesting = false
        // Hold the recovery reload so the second query comes from the very same
        // wrapper and cache; a new realm would make this proof vacuous.
        server.hold("/page")
        EngineStore.shared.publishForTesting(try XCTUnwrap(preparedEngine))
        let ready = await waitUntil { runtime.isMainFrameProvisional && server.count("/page") == 2 }
        XCTAssertTrue(ready)
        _ = await evalString(runtime.webView, fetch)
        let blocked = await waitUntil { await self.evalString(runtime.webView, "document.documentElement.dataset.last") == "blocked" }
        XCTAssertTrue(blocked, "an unready error must never cache an allow")
        XCTAssertTrue(runtime.currentMainDocumentForTesting === main)
        XCTAssertEqual(server.targetCount("/engine-only.js?queue"), 1)
        // Cancelling an engine-recovery reload intentionally schedules another
        // recovery attempt. Release the fixture after the same-realm cache proof
        // above, and require that recovery actually commits and finishes.
        server.releaseHold("/page")
        let restored = await waitUntil {
            !runtime.webView.isLoading && !runtime.isMainFrameProvisional
                && runtime.currentMainDocumentForTesting !== main
        }
        XCTAssertTrue(restored, "engine recovery must finish after the held response is released")
    }

    func testRestoredChildVisibilityRaceInteractiveOnly() async throws {
        try await againIfUncached { try await stepRestoredChildDecidesUnderCurrentPolicy(visibilityAttack: true) }
        try await againIfUncached { try await stepRestoredCrossOriginChildUsesItsOwnersPolicy(visibilityAttack: true) }
    }

    private final class HiddenIdentity {
        var main: WKFrameInfo?
        var child: WKFrameInfo?
    }

    private func identityState(_ webView: WKWebView, frame: WKFrameInfo) async throws -> String {
        let value = try await webView.callAsyncJavaScript(
            "const s = window.__rain__.identityState; return s.confirmed + ':' + s.wouldPark;",
            arguments: [:], in: frame, contentWorld: BrowserScripts.shieldsWorld)
        return try XCTUnwrap(value as? String)
    }

    /// Capture only public frame references while hidden. Running JavaScript in
    /// a cached realm can fail with "Completion handler ... no longer reachable".
    private func observeHiddenIdentity(childPath: String) -> HiddenIdentity {
        let snapshot = HiddenIdentity()
        DocumentHandler.didHideForTesting = { frame in
            guard frame.isMainFrame || frame.request.url?.path == childPath else { return }
            if frame.isMainFrame { snapshot.main = frame } else { snapshot.child = frame }
        }
        return snapshot
    }

    private func awaitHiddenFrames(_ snapshot: HiddenIdentity) async {
        let captured = await waitUntil { snapshot.main != nil && snapshot.child != nil }
        XCTAssertTrue(captured, "Both pagehide frame references must arrive before Back")
        DocumentHandler.didHideForTesting = nil
    }

    /// These attributes were written synchronously immediately after stop(),
    /// and pageshow never updates them. Read the frozen evidence in the page world
    /// after Back, including the cross-origin child through its public frame info.
    private func assertHiddenIdentity(_ webView: WKWebView, hidden: HiddenIdentity) async throws {
        for (name, frame) in [("Main", hidden.main), ("Child", hidden.child)] {
            let value = try await webView.callAsyncJavaScript(
                "return document.documentElement.dataset.rainPagehideState;",
                arguments: [:], in: XCTUnwrap(frame), contentWorld: .page)
            XCTAssertEqual(value as? String, "false:true",
                           "\(name) must be unconfirmed and park requests immediately after pagehide reset")
        }
    }

    private func assertRestoredIdentity(_ webView: WKWebView, hidden: HiddenIdentity) async throws {
        let main = try await identityState(webView, frame: XCTUnwrap(hidden.main))
        let child = try await identityState(webView, frame: XCTUnwrap(hidden.child))
        XCTAssertEqual(main, "false:true", "Held main hello must leave parent unconfirmed")
        XCTAssertEqual(child, "true:false", "Child must independently refresh before main hello release")
    }

    private func setFixtureShields(_ enabled: Bool, host: String = "127.0.0.1") {
        var settings = SiteShieldSettings.defaults(for: host)
        settings.shieldsEnabled = enabled
        SiteShields.store.setSiteShield(settings, for: host, profileID: BrowserProfile.personalID)
    }

    private func stepRestoredChildDecidesUnderCurrentPolicy(evictChild: Bool = false, visibilityAttack: Bool = false) async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.attackPage(port: server.port), pages: [
            "/frame": Self.attackFrame(visibilityAttack: visibilityAttack), "/clean": Self.cleanPage()
        ])
        setFixtureShields(false)
        let session = try await open(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page")), rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let loaded = await waitUntil {
            guard !runtime.webView.isLoading, server.count("/frame") == 1,
                  let main = runtime.currentMainDocumentForTesting else { return false }
            // Cache only after native has registered the child for restoration;
            // network load completion alone does not await hello.
            return main.childIDs.contains {
                runtime.registryForTesting.record($0)?.url.path == "/frame"
            }
        }
        XCTAssertTrue(loaded, "P1-2 A and its child must load before caching")
        if visibilityAttack {
            let visibility = await evalString(runtime.webView, "document.visibilityState")
            guard visibility == "visible" else {
                throw XCTSkip("Interactive-only visibility race requires an unlocked, visible desktop; document.visibilityState is \(visibility)")
            }
        }
        let hidden = observeHiddenIdentity(childPath: "/frame")
        defer { DocumentHandler.didHideForTesting = nil }

        if evictChild {
            let main = try XCTUnwrap(runtime.currentMainDocumentForTesting)
            let childID = try XCTUnwrap(main.childIDs.first)
            _ = await evalString(runtime.webView, "for(var i=0;i<3;i++) document.body.appendChild(document.createElement('iframe'));")
            let evicted = await waitUntil { runtime.registryForTesting.record(childID) == nil }
            XCTAssertTrue(evicted, "child must be absent while its owner stays retained")
        }
        let before = runtime.blockedRequestCount
        let loads = server.count("/page")
        runtime.webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/clean"))))
        let away = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/clean" }
        XCTAssertTrue(away, "P1-2 clean destination must commit")
        await awaitHiddenFrames(hidden)

        setFixtureShields(true)
        var queried: [String] = []
        RequestHandler.didQueryEngineForTesting = { url in
            if url.port == Int(server.port), url.path == "/engine-only.js" { queried.append(url.query ?? "") }
        }
        defer { RequestHandler.didQueryEngineForTesting = nil }
        let hold = QueryHold()
        DocumentHandler.beforeHello = { h in
            if h.restored && h.document == h.owner { await hold.wait() }
        }
        defer { DocumentHandler.beforeHello = nil; hold.resumeAll() }
        let cachedLoads6 = server.count("/page")
        runtime.webView.goBack()
        let childDone = try await waitForCachedRestore(server, loads: cachedLoads6) {
            await self.evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.vis") == "blocked"
        }
        XCTAssertTrue(childDone, "child must decide before the held main hello can refresh policy")
        let mainHeld = await waitUntil { hold.arrived >= 1 }
        XCTAssertTrue(mainHeld, "main hello must remain held during the child decision")
        try await assertHiddenIdentity(runtime.webView, hidden: hidden)
        try await assertRestoredIdentity(runtime.webView, hidden: hidden)

        let issued = await evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.issued")
        let parentPending = await evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.par")
        XCTAssertEqual(issued, "2", "P1-2 child must issue both fetches in its trusted persisted pageshow before main hello release")
        XCTAssertEqual(parentPending, "pending", "P1-2 parent.fetch must remain held by the unconfirmed main realm")
        XCTAssertEqual(queried.filter { $0 == "vis" }.count, 1, "P1-2 child request must reach the engine before main hello release")
        XCTAssertFalse(queried.contains("parent"), "P1-2 parent.fetch must not reach the engine before main confirmation")
        DocumentHandler.beforeHello = nil
        hold.resumeAll()
        let done = await waitUntil {
            let vis = await self.evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.vis")
            let par = await self.evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.par")
            return (vis == "ok" || vis == "blocked") && (par == "ok" || par == "blocked")
        }
        XCTAssertTrue(done, "P1-2 both restored pageshow fetches must settle before network/count checks")
        let vis = await evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.vis")
        let par = await evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.par")
        XCTAssertEqual(queried.filter { $0 == "parent" }.count, 1, "P1-2 parent request must reach the engine after main confirmation")
        XCTAssertEqual(vis, "blocked", "P1-2 child must hold its restore request until current policy is confirmed")
        XCTAssertEqual(par, "blocked", "P1-2 parent.fetch must use the parent's unconfirmed restore barrier")
        let persisted = await evalString(runtime.webView, "document.documentElement.dataset.persisted")
        XCTAssertEqual(persisted, "1", "P1-2 attack must run on a cached realm")
        XCTAssertEqual(server.count("/page"), loads, "P1-2 Back must not reload A")
        XCTAssertEqual(server.targetCount("/engine-only.js?vis"), 0, "P1-2 child restore fetch must never be served")
        XCTAssertEqual(server.targetCount("/engine-only.js?parent"), 0, "P1-2 parent fetch must never be served")
        XCTAssertEqual(runtime.blockedRequestCount, before + 2, "P1-2 exactly the two child-triggered denials must count into A")
    }

    private func stepRestoredCrossOriginChildUsesItsOwnersPolicy(visibilityAttack: Bool = false) async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.crossOriginAttackPage(port: server.port), pages: [
            "/xframe": Self.crossOriginAttackFrame(visibilityAttack: visibilityAttack), "/clean": Self.cleanPage()
        ])
        setFixtureShields(false)
        setFixtureShields(false, host: "localhost")
        let session = try await open(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page")), rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let loaded = await waitUntil {
            guard !runtime.webView.isLoading, server.count("/xframe") == 1,
                  let main = runtime.currentMainDocumentForTesting else { return false }
            // Cache only after native has registered the child for restoration;
            // network load completion alone does not await hello.
            return main.childIDs.contains {
                runtime.registryForTesting.record($0)?.url.path == "/xframe"
            }
        }
        XCTAssertTrue(loaded, "P1-3 cross-origin child must load before caching")
        if visibilityAttack {
            let visibility = await evalString(runtime.webView, "document.visibilityState")
            guard visibility == "visible" else {
                throw XCTSkip("Interactive-only cross-origin visibility race requires an unlocked, visible desktop; document.visibilityState is \(visibility)")
            }
        }

        let hidden = observeHiddenIdentity(childPath: "/xframe")
        defer { DocumentHandler.didHideForTesting = nil }

        let owner = try XCTUnwrap(runtime.currentMainDocumentForTesting)
        let before = runtime.blockedRequestCount
        let loads = server.count("/page")
        runtime.webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/clean"))))
        let away = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/clean" }
        XCTAssertTrue(away, "P1-3 clean destination must commit")
        await awaitHiddenFrames(hidden)

        setFixtureShields(true)
        var queried: [String] = []
        RequestHandler.didQueryEngineForTesting = { url in
            if url.port == Int(server.port), url.path == "/engine-only.js" { queried.append(url.query ?? "") }
        }
        defer { RequestHandler.didQueryEngineForTesting = nil }
        let hold = QueryHold()
        DocumentHandler.beforeHello = { h in
            if h.restored && h.document == h.owner { await hold.wait() }
        }
        defer { DocumentHandler.beforeHello = nil; hold.resumeAll() }
        let cachedLoads7 = server.count("/page")
        runtime.webView.goBack()
        let done = try await waitForCachedRestore(server, loads: cachedLoads7) {
            let result = await self.evalString(runtime.webView, "document.documentElement.dataset.childVis")
            return result == "vis:ok" || result == "vis:blocked"
        }
        XCTAssertTrue(done, "P1-3 cross-origin child must post its completion before network checks")
        let result = await evalString(runtime.webView, "document.documentElement.dataset.childVis")
        XCTAssertEqual(result, "vis:blocked", "P1-3 localhost child must use its on owner's policy, not its own off row")
        let mainHeld = await waitUntil { hold.arrived >= 1 }
        XCTAssertTrue(mainHeld, "main hello must be held while child refreshes its owner")
        try await assertHiddenIdentity(runtime.webView, hidden: hidden)
        try await assertRestoredIdentity(runtime.webView, hidden: hidden)

        let issued = await evalString(runtime.webView, "document.documentElement.dataset.childIssued")
        XCTAssertEqual(issued, "1", "P1-3 cross-origin child must issue its fetch in trusted persisted pageshow before main hello release")
        XCTAssertEqual(queried.filter { $0 == "vis" }.count, 1, "P1-3 child request must reach the engine before main hello release")
        DocumentHandler.beforeHello = nil
        hold.resumeAll()
        let adopted = await waitUntil {
            runtime.currentMainDocumentForTesting === owner
                && runtime.isBlockingEnabled && runtime.parkedCountForTesting == 0
        }
        XCTAssertTrue(adopted)
        let persisted = await evalString(runtime.webView, "document.documentElement.dataset.persisted")
        XCTAssertEqual(persisted, "1", "P1-3 Back must engage bfcache")
        XCTAssertEqual(server.count("/page"), loads, "P1-3 Back must not reload A")
        XCTAssertEqual(server.targetCount("/engine-only.js?vis"), 0, "P1-3 cross-origin restore fetch must never be served")
        XCTAssertEqual(runtime.shields.host, "127.0.0.1", "P1-3 child must refresh policy from ownerMain.url")
        XCTAssertEqual(runtime.blockedRequestCount, before + 1, "P1-3 child denial must count exactly once into A")
        XCTAssertTrue(runtime.isBlockingEnabled, "P1-3 localhost's disabled row must not disable its owner")
    }

    private func stepCosmeticPersistenceIsCapped() async throws {
        isolateRuntime()
        let saved = BrowserStats.totalBlocked
        defer { BrowserStats.totalBlocked = saved }
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        DocumentRecord.persistedCosmeticCap = 40
        defer { DocumentRecord.persistedCosmeticCap = 2_000 }
        server.setPages(documentHTML: Self.adsFrames(port: server.port), pages: ["/ads": Self.adsPage()])
        let before = BrowserStats.totalBlocked
        let session = try await open(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page")), rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let rendered = await waitUntil(timeoutSeconds: 30) {
            await self.evalString(runtime.webView, "document.documentElement.dataset.framesDone") == "2"
        }
        // Capture the failing boundary without relaxing the rendering/count gates.
        // Both children deliberately use the same URL; they must remain separate documents.
        let frameState = await evalString(runtime.webView, """
        JSON.stringify(Array.from(document.querySelectorAll('iframe'), function(frame) {
          var doc = frame.contentDocument;
          if (!doc) return {src: frame.src, document: false};
          var ads = Array.from(doc.querySelectorAll('.rain-ad'));
          var sheet = doc.querySelector('style[data-rain-cf]');
          return {src: frame.src, url: doc.URL, ready: doc.readyState, ads: ads.length,
            hidden: ads.filter(function(ad) {return frame.contentWindow.getComputedStyle(ad).display === 'none';}).length,
            sheet: !!sheet, connected: !!(sheet && sheet.isConnected), css: sheet && sheet.textContent};
        }))
        """) ?? "unavailable"
        let registrations = runtime.currentMainDocumentForTesting?.childIDs.compactMap {
            runtime.registryForTesting.record($0).map { "\($0.documentID):\($0.url.path)" }
        }.joined(separator: ",") ?? "no main document"
        let details = "frames=\(frameState); registered=\(registrations); outstanding=\(runtime.queryGate.outstanding)"
        XCTAssertTrue(rendered, "P1-7 both frames must report all 30 elements hidden before checking persistence; \(details)")
        let counted = await waitUntil(timeoutSeconds: 30) { runtime.cosmeticHits >= 60 }
        XCTAssertTrue(counted, "P1-7 paced cosmetic scans must count all 60 hidden elements across two frames; hits=\(runtime.cosmeticHits); \(details)")
        // The page continues counting beyond its persistence allowance.
        XCTAssertEqual(BrowserStats.totalBlocked - before, DocumentRecord.persistedCosmeticCap, "P1-7 one main document must persist exactly its cosmetic allowance")
    }

    private func stepFragmentNavigationKeepsTheBlockEpochAndANewDocumentResetsIt() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port), pages: ["/clean": Self.cleanPage()])
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let ready = await waitUntil {
            runtime.blockedRequestCount >= 1 && runtime.cosmeticHits >= 1 && runtime.injectedScriptletCount >= 1
        }
        XCTAssertTrue(ready, "the first document never counted blocks")
        let epoch = runtime.blockedRequestEpoch
        let count = runtime.blockedOnThisPage
        let documentLoads = server.count("/page")
        let scripts = runtime.webView.configuration.userContentController.userScripts
        XCTAssertFalse(scripts.isEmpty)

        let fragment = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page#section"))
        runtime.webView.load(URLRequest(url: fragment))
        let stayed = await waitUntil { runtime.webView.url?.fragment == "section" && !runtime.webView.isLoading }
        XCTAssertTrue(stayed, "fragment navigation did not settle")
        XCTAssertEqual(runtime.blockedRequestEpoch, epoch)
        XCTAssertGreaterThanOrEqual(runtime.blockedOnThisPage, count)
        XCTAssertEqual(server.count("/page"), documentLoads)
        let afterFragment = runtime.webView.configuration.userContentController.userScripts
        XCTAssertEqual(scripts.count, afterFragment.count)
        for pair in zip(scripts, afterFragment) {
            XCTAssertTrue(pair.0 === pair.1)
        }
        let stillHidden = await evalString(runtime.webView, Self.adDisplayScript)
        XCTAssertEqual(stillHidden, "none")
        let stillOff = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertEqual(stillOff, "false")

        let clean = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/clean"))
        runtime.webView.load(URLRequest(url: clean))
        let reset = await waitUntil {
            !runtime.webView.isLoading
                && runtime.webView.url?.path == "/clean"
                && runtime.blockedRequestEpoch != epoch
                && runtime.blockedOnThisPage == 0
                && runtime.injectedScriptletCount >= 1
        }
        XCTAssertTrue(
            reset,
            "new document epoch=\(runtime.blockedRequestEpoch) count=\(runtime.blockedOnThisPage) scriptlets=\(runtime.injectedScriptletCount) url=\(runtime.webView.url?.absoluteString ?? "")"
        )
        XCTAssertNotEqual(runtime.blockedRequestEpoch, epoch)
        XCTAssertEqual(session.blockedOnThisPage, 0)
    }

    func testPerSiteShieldsOffReloadsThatHostOnly() async throws {
        executionTimeAllowance = 600
        let server = try FixtureServer(documentHTML: "/* unused */")
        defer { server.stop() }
        let library = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("shields.sqlite"))
        SiteShields.install(library.siteShields)
        let rule = try await compileListedRule()
        let newsURL = try XCTUnwrap(URL(string: "http://news.example.co.uk/story"))
        let orgURL = try XCTUnwrap(URL(string: "http://example.org/story"))
        let documents = [
            Self.documentKey(newsURL): Data(Self.adPage(port: server.port, listedPath: "/news-listed.js").utf8),
            Self.documentKey(orgURL): Data(Self.adPage(port: server.port, listedPath: "/org-listed.js").utf8),
        ]
        let news = try await openSimulated(newsURL, documents: documents, rules: rule)
        let org = try await openSimulated(orgURL, documents: documents, rules: rule)
        let newsRuntime = try XCTUnwrap(news.runtime)
        let orgRuntime = try XCTUnwrap(org.runtime)
        let bothBlocked = await waitUntil {
            newsRuntime.blockedRequestCount >= 1
                && newsRuntime.cosmeticHits >= 1
                && newsRuntime.injectedScriptletCount >= 1
                && orgRuntime.blockedRequestCount >= 1
                && orgRuntime.cosmeticHits >= 1
                && orgRuntime.injectedScriptletCount >= 1
        }
        XCTAssertTrue(bothBlocked, "news=\(newsRuntime.blockedRequestCount)/\(newsRuntime.cosmeticHits)/\(newsRuntime.injectedScriptletCount) org=\(orgRuntime.blockedRequestCount)/\(orgRuntime.cosmeticHits)/\(orgRuntime.injectedScriptletCount)")
        XCTAssertEqual(server.count("/news-listed.js"), 0)
        XCTAssertEqual(server.count("/org-listed.js"), 0)

        var disabled = SiteShieldSettings.defaults(for: "news.example.co.uk")
        disabled.shieldsEnabled = false
        let newsEpoch = newsRuntime.blockedRequestEpoch
        SiteShields.setShields(disabled, forHost: "news.example.co.uk")
        let stored = try await library.siteShield(for: "example.co.uk")
        XCTAssertEqual(stored?.host, "example.co.uk")
        XCTAssertEqual(stored?.shieldsEnabled, false)
        let exactSubdomain = try await library.siteShield(for: "news.example.co.uk")
        XCTAssertNil(exactSubdomain)
        XCTAssertEqual(library.siteShields.siteShield(for: "news.example.co.uk", profileID: BrowserProfile.personalID)?.shieldsEnabled, false)

        let newsOff = await waitUntil {
            !newsRuntime.webView.isLoading
                && newsRuntime.blockedRequestEpoch != newsEpoch
                && newsRuntime.injectedScriptletCount == 0
                && server.count("/news-listed.js") >= 1
        }
        XCTAssertTrue(newsOff, "news stayed blocked epoch=\(newsRuntime.blockedRequestEpoch) scriptlets=\(newsRuntime.injectedScriptletCount) hits=\(server.count("/news-listed.js"))")
        let newsDisplay = await evalString(newsRuntime.webView, Self.adDisplayScript)
        XCTAssertEqual(newsDisplay, "block")
        XCTAssertEqual(server.count("/org-listed.js"), 0)
        XCTAssertGreaterThanOrEqual(orgRuntime.injectedScriptletCount, 1)
        let orgDisplay = await evalString(orgRuntime.webView, Self.adDisplayScript)
        XCTAssertEqual(orgDisplay, "none")
        let orgEnabled = await evalString(orgRuntime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertEqual(orgEnabled, "false")

        let seenWhileOff = server.count("/news-listed.js")
        var enabled = SiteShieldSettings.defaults(for: "example.co.uk")
        enabled.shieldsEnabled = true
        SiteShields.setShields(enabled, forHost: "example.co.uk")
        let restored = await waitUntil {
            !newsRuntime.webView.isLoading
                && newsRuntime.blockedRequestCount >= 1
                && newsRuntime.injectedScriptletCount >= 1
                && newsRuntime.cosmeticHits >= 1
        }
        XCTAssertTrue(restored, "turning Shields on did not restore blocking")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(server.count("/news-listed.js"), seenWhileOff)
        let turnedOn = try await library.siteShield(for: "example.co.uk")
        XCTAssertEqual(turnedOn?.shieldsEnabled, true)
    
        stepMemoryStoreResolvesRegistrableDomain()
        try await stepSiteShieldSetReplacesTheSameHost()
        try await stepLiveRefreshKeepsTheSitesOwnShieldsLevel()
}

    private func stepPrivateWindowBlocksWithoutPersistingCountsOrSettings() async throws {
        isolateRuntime()
        let library = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("private.sqlite"))
        SiteShields.install(library.siteShields)
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let rule = try await compileListedRule()
        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(
                id: id,
                browsingContext: BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [rule] },
                webViewFactory: { configuration in
                    WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 680), configuration: configuration)
                }
            )
        })
        workspaces.append(workspace)
        let controller = try workspace.newWindow()
        let session = controller.session
        XCTAssertTrue(session.isPrivate)
        let ready = await waitUntil { session.runtime?.protectionReady == true }
        XCTAssertTrue(ready, "private window rules did not attach")
        let runtime = try XCTUnwrap(session.runtime)
        let runtimeID = ObjectIdentifier(runtime)
        var persistedByThisRuntime = 0
        BrowserStats.onIncrementForTesting = { contributor in
            if contributor == runtimeID { persistedByThisRuntime += 1 }
        }
        defer { BrowserStats.onIncrementForTesting = nil }
        runtime.requestLoad(page)
        let blocked = await waitUntil {
            runtime.blockedRequestCount >= 1
                && runtime.cosmeticHits >= 1
                && runtime.injectedScriptletCount >= 1
                && session.blockedOnThisPage == runtime.blockedRequestCount + runtime.cosmeticHits
        }
        XCTAssertTrue(blocked, "private tab did not block")
        XCTAssertGreaterThan(session.blockedOnThisPage, 0)
        XCTAssertEqual(server.count("/listed.js"), 0)
        XCTAssertEqual(persistedByThisRuntime, 0, "private runtime persisted block counts")
        let rowBeforeClose = try await library.siteShield(for: "127.0.0.1")
        XCTAssertNil(rowBeforeClose)
        workspace.closeAll(recordClosedTabs: false)
        workspaces.removeAll { $0 === workspace }
        XCTAssertEqual(persistedByThisRuntime, 0, "private runtime persisted block counts")
        let rowAfterClose = try await library.siteShield(for: "127.0.0.1")
        XCTAssertNil(rowAfterClose)
        XCTAssertNil(library.siteShields.siteShield(for: "127.0.0.1", profileID: BrowserProfile.personalID))
    }

    func testPageJavaScriptCannotSignBridgeMessages() async throws {
        executionTimeAllowance = 600
        let server = try FixtureServer(documentHTML: "<!doctype html><html><body>bridge</body></html>")
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let settled = await waitUntil { !runtime.webView.isLoading && runtime.webView.url?.path == "/page" }
        XCTAssertTrue(settled, "bridge page did not commit")
        let api = await evalString(runtime.webView, "typeof window.__rain__")
        XCTAssertEqual(api, "object")
        let post = await evalString(runtime.webView, "typeof window.__rain__.postMessage")
        XCTAssertEqual(post, "undefined")
        let reply = await evalString(runtime.webView, "typeof window.__rain__.postMessageWithReply")
        XCTAssertEqual(reply, "undefined")
        let execute = await evalString(runtime.webView, "typeof window.__rain__.execute")
        XCTAssertEqual(execute, "function")
    
        try await stepForgedHugeStatsDoNotChangePersistentCounts()
}

    private func stepForgedHugeStatsDoNotChangePersistentCounts() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "<!doctype html><html><body>stats</body></html>")
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let settled = await waitUntil { !runtime.webView.isLoading && runtime.webView.url != nil }
        XCTAssertTrue(settled, "stats page did not commit")
        let hits = runtime.cosmeticHits
        let runtimeID = ObjectIdentifier(runtime)
        var persistedByThisRuntime = 0
        BrowserStats.onIncrementForTesting = { contributor in
            if contributor == runtimeID { persistedByThisRuntime += 1 }
        }
        defer { BrowserStats.onIncrementForTesting = nil }
        let main = try XCTUnwrap(runtime.currentMainDocumentForTesting)
        runtime.noteCosmeticHits(1 << 62, in: main)
        runtime.noteCosmeticHits(1 << 62, in: main)
        XCTAssertEqual(runtime.cosmeticHits, hits)
        XCTAssertEqual(persistedByThisRuntime, 0, "forged cosmetic hits persisted")
        XCTAssertEqual(runtime.diagnosticLine("page network=1"), "page network=1")
    }

    private func stepCrossOriginFrameReportCountsIntoItsOwnerMain() async throws {
        isolateRuntime()
        let frameServer = try FixtureServer(documentHTML: "<!doctype html><html><body><div class=\"rain-ad\">ad</div></body></html>")
        defer { frameServer.stop() }
        let html = """
        <!doctype html><html><body>
        <div class="rain-ad" id="ad">ad</div>
        <iframe src="http://127.0.0.1:\(frameServer.port)/frame"></iframe>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html)
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let saw = await waitUntil {
            server.count("/page") >= 1
                && frameServer.count("/frame") >= 1
                && runtime.cosmeticHits == 2
        }
        XCTAssertTrue(saw, "main hit=\(runtime.cosmeticHits) frame=\(frameServer.count("/frame"))")
        XCTAssertEqual(runtime.cosmeticHits, 2)
    }

    private func stepPrivatePagesDoNotProduceDiagnosticLines() async throws {
        isolateRuntime()
        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(id: id, browsingContext: BrowsingContext(mode: .privateBrowsing))
        })
        workspaces.append(workspace)
        let controller = try workspace.newWindow()
        let runtime = try XCTUnwrap(controller.session.runtime)
        XCTAssertTrue(controller.session.isPrivate)
        XCTAssertNil(runtime.diagnosticLine("127.0.0.1 hits=4 .rain-ad"))
        XCTAssertNil(runtime.diagnosticLine("page network=2 cosmetic=3"))
    }

    func testPrivateShieldsChangeStaysInMemoryForThatEpoch() async throws {
        executionTimeAllowance = 600
        let library = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("overlay.sqlite"))
        SiteShields.install(library.siteShields)
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let rule = try await compileListedRule()
        let normal = try await open(page, rules: rule)
        let normalRuntime = try XCTUnwrap(normal.runtime)
        let epochBox = PrivateEpochBox()
        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(
                id: id,
                browsingContext: epochBox.context ?? BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [rule] },
                webViewFactory: { configuration in
                    WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                }
            )
        })
        epochBox.context = workspace.browsingContext
        workspaces.append(workspace)
        let controller = try workspace.newWindow()
        let ready = await waitUntil { controller.session.runtime?.protectionReady == true }
        XCTAssertTrue(ready, "private rules did not attach")
        controller.session.runtime?.requestLoad(page)
        let privateRuntime = try XCTUnwrap(controller.session.runtime)
        let both = await waitUntil {
            normalRuntime.cosmeticHits >= 1 && privateRuntime.cosmeticHits >= 1
                && server.count("/listed.js") == 0
        }
        XCTAssertTrue(both, "normal=\(normalRuntime.cosmeticHits) private=\(privateRuntime.cosmeticHits)")

        var disabled = SiteShieldSettings.defaults(for: "127.0.0.1")
        disabled.shieldsEnabled = false
        SiteShields.setShields(disabled, forHost: "127.0.0.1", context: controller.session.browsingContext)
        let privateOff = await waitUntil {
            !privateRuntime.webView.isLoading
                && privateRuntime.injectedScriptletCount == 0
                && server.count("/listed.js") >= 1
        }
        XCTAssertTrue(privateOff, "private Shields-off did not apply hits=\(server.count("/listed.js")) scriptlets=\(privateRuntime.injectedScriptletCount)")
        XCTAssertFalse(SiteShields.resolved(for: page, context: controller.session.browsingContext).shieldsEnabled)
        XCTAssertTrue(SiteShields.resolved(for: page, context: normal.browsingContext).shieldsEnabled)
        let normalDisplay = await evalString(normalRuntime.webView, Self.adDisplayScript)
        XCTAssertEqual(normalDisplay, "none")
        // The Shields-off change reloads the private page; under load that reload's hit can
        // land after the wait above (gate opus-g6). Let the count settle before measuring.
        var seen = server.count("/listed.js")
        var quiet = 0
        for _ in 0..<40 where quiet < 3 {
            try await Task.sleep(nanoseconds: 150_000_000)
            let now = server.count("/listed.js")
            quiet = now == seen ? quiet + 1 : 0
            seen = now
        }
        _ = await evalString(normalRuntime.webView, "fetch(\"http://127.0.0.1:\(server.port)/listed.js\").catch(function(){})")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(server.count("/listed.js"), seen)
        let row = try await library.siteShield(for: "127.0.0.1")
        XCTAssertNil(row)

        let epoch = controller.session.browsingContext
        XCTAssertFalse(SiteShields.resolved(for: page, context: epoch).shieldsEnabled)
        workspace.closeAll(recordClosedTabs: false)
        XCTAssertTrue(SiteShields.resolved(for: page, context: epoch).shieldsEnabled)
        workspaces.removeAll { $0 === workspace }
        let reopened = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(
                id: id,
                browsingContext: BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [rule] },
                webViewFactory: { configuration in
                    WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                }
            )
        })
        workspaces.append(reopened)
        let again = try reopened.newWindow()
        let againReady = await waitUntil { again.session.runtime?.protectionReady == true }
        XCTAssertTrue(againReady, "reopened private window did not attach")
        again.session.runtime?.requestLoad(page)
        let againRuntime = try XCTUnwrap(again.session.runtime)
        let blockedAgain = await waitUntil {
            !againRuntime.webView.isLoading && againRuntime.injectedScriptletCount >= 1 && againRuntime.cosmeticHits >= 1
        }
        XCTAssertTrue(blockedAgain, "overlay survived the private epoch scriptlets=\(againRuntime.injectedScriptletCount)")
        XCTAssertTrue(SiteShields.resolved(for: page, context: again.session.browsingContext).shieldsEnabled)
        XCTAssertEqual(server.count("/listed.js"), seen)
        let rowAfter = try await library.siteShield(for: "127.0.0.1")
        XCTAssertNil(rowAfter)
    
        try await stepPrivateWindowBlocksWithoutPersistingCountsOrSettings()
        try await stepPrivatePagesDoNotProduceDiagnosticLines()
        try await stepPrivateQueryAfterCloseIsNotCounted()
}

    private func stepCancelledProvisionalNavigationKeepsTheCommittedPageProtected() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port), pages: [
            "/frame2": """
            <!doctype html><html><body><script>
            fetch('/engine-only.js?frame=1').then(function(){document.documentElement.dataset.last='ok';},
              function(){document.documentElement.dataset.last='blocked';});
            </script></body></html>
            """
        ])
        server.hold("/off")
        var disabled = SiteShieldSettings.defaults(for: "localhost")
        disabled.shieldsEnabled = false
        SiteShields.store.setSiteShield(disabled, for: "localhost", profileID: BrowserProfile.personalID)
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let ready = await waitUntil {
            runtime.blockedRequestCount >= 1 && runtime.cosmeticHits >= 1 && !runtime.webView.isLoading
        }
        XCTAssertTrue(ready, "protected page did not settle")
        let epoch = runtime.blockedRequestEpoch
        let requests = runtime.blockedRequestCount
        let off = try XCTUnwrap(URL(string: "http://localhost:\(server.port)/off"))
        runtime.webView.load(URLRequest(url: off))
        let started = await waitUntil { server.count("/off") >= 1 && runtime.isMainFrameProvisional }
        XCTAssertTrue(started, "Shields-off navigation did not stay provisional")
        _ = await evalString(runtime.webView, "var f=document.createElement('iframe'); f.src='/frame2'; document.body.appendChild(f);")
        let frameDone = await waitUntil {
            let last = await self.evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.last")
            return last == "ok" || last == "blocked"
        }
        XCTAssertTrue(frameDone, "P1-5 surviving page's new iframe fetch must settle while /off is pending")
        let frameLast = await evalString(runtime.webView, "document.querySelector('iframe')?.contentDocument?.documentElement.dataset.last")
        XCTAssertEqual(frameLast, "blocked", "P1-5 pending Shields-off scripts must still install the iframe wrapper")
        XCTAssertEqual(server.count("/engine-only.js"), 0, "P1-5 surviving iframe's request must never be served")
        XCTAssertEqual(runtime.blockedRequestCount, requests + 1, "P1-5 provisional counters must read the surviving main record")
        _ = await evalString(runtime.webView, """
        var s=document.createElement('script');
        s.onerror=function(){document.documentElement.dataset.pending='error';};
        s.onload=function(){document.documentElement.dataset.pending='loaded';};
        s.src='/listed.js?pending=1'; document.body.appendChild(s);
        """)
        let scriptDone = await waitUntil {
            let pending = await self.evalString(runtime.webView, "document.documentElement.dataset.pending")
            return pending == "error" || pending == "loaded"
        }
        XCTAssertTrue(scriptDone, "P1-5 pending script must settle through onerror or onload")
        let pending = await evalString(runtime.webView, "document.documentElement.dataset.pending")
        XCTAssertEqual(pending, "error", "P1-5 content rules must stay attached before the off response arrives")
        XCTAssertEqual(server.count("/listed.js"), 0, "P1-5 action-time suspension must not serve the surviving page's script")
        runtime.webView.stopLoading()
        let restored = await waitUntil {
            !runtime.isMainFrameProvisional
                && runtime.webView.url?.host == "127.0.0.1"
                && runtime.blockedRequestEpoch == epoch
                && runtime.isBlockingEnabled
        }
        XCTAssertTrue(
            restored,
            "epoch=\(runtime.blockedRequestEpoch) expected=\(epoch) blocking=\(runtime.isBlockingEnabled) url=\(runtime.webView.url?.absoluteString ?? "")"
        )
        let before = runtime.blockedRequestCount
        _ = await evalString(
            runtime.webView,
            "fetch('http://127.0.0.1:\(server.port)/listed.js?again=1').catch(function(){})"
        )
        let counted = await waitUntil {
            runtime.blockedRequestCount > before && runtime.blockedRequestEpoch == epoch
        }
        XCTAssertTrue(counted, "the committed document's fetch was not blocked and counted requests=\(runtime.blockedRequestCount) before=\(requests)")
        XCTAssertEqual(runtime.blockedRequestEpoch, epoch)
        XCTAssertEqual(server.count("/listed.js"), 0)
    }

    private func stepReloadOfFragmentURLResolvesShieldsAgain() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let ready = await waitUntil { runtime.blockedRequestCount >= 1 && runtime.cosmeticHits >= 1 }
        XCTAssertTrue(ready, "fragment fixture did not count")
        let epoch = runtime.blockedRequestEpoch
        let fragment = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page#section"))
        runtime.webView.load(URLRequest(url: fragment))
        let stayed = await waitUntil { runtime.webView.url?.fragment == "section" && !runtime.webView.isLoading }
        XCTAssertTrue(stayed, "fragment did not settle")
        XCTAssertEqual(runtime.blockedRequestEpoch, epoch)

        var disabled = SiteShieldSettings.defaults(for: "127.0.0.1")
        disabled.shieldsEnabled = false
        SiteShields.store.setSiteShield(disabled, for: "127.0.0.1", profileID: BrowserProfile.personalID)
        runtime.webView.reload()
        let reloaded = await waitUntil {
            !runtime.webView.isLoading
                && runtime.blockedRequestEpoch != epoch
                && runtime.injectedScriptletCount == 0
                && server.count("/listed.js") >= 1
                && runtime.isBlockingEnabled == false
        }
        XCTAssertTrue(
            reloaded,
            "reload kept the old document epoch=\(runtime.blockedRequestEpoch) scriptlets=\(runtime.injectedScriptletCount) hits=\(server.count("/listed.js")) blocking=\(runtime.isBlockingEnabled)"
        )

        var enabled = SiteShieldSettings.defaults(for: "127.0.0.1")
        enabled.shieldsEnabled = true
        let offEpoch = runtime.blockedRequestEpoch
        SiteShields.setShields(enabled, forHost: "127.0.0.1")
        let restored = await waitUntil {
            !runtime.webView.isLoading
                && runtime.blockedRequestEpoch != offEpoch
                && runtime.injectedScriptletCount >= 1
                && runtime.blockedRequestCount >= 1
        }
        XCTAssertTrue(restored, "setShields reload of the fragment URL did not rebuild protection")
        XCTAssertEqual(runtime.webView.url?.fragment, "section")
    }

    private func stepLiveRefreshKeepsTheSitesOwnShieldsLevel() async throws {
        isolateRuntime()
        let storeURL = directory.appendingPathComponent("levels-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        let store = try XCTUnwrap(WKContentRuleListStore(url: storeURL))
        ContentRuleListIO.storeOverride = store
        let standardJSON = #"[{"trigger":{"url-filter":"std-only\\.js"},"action":{"type":"block"}}]"#
        let aggressiveJSON = #"[{"trigger":{"url-filter":"agg-only\\.js"},"action":{"type":"block"}}]"#
        try await ContentRuleListIO.compile(identifier: "rain.std.only", json: standardJSON)
        try await ContentRuleListIO.compile(identifier: "rain.agg.only", json: aggressiveJSON)
        let reloaded = await RuleListStore.shared.reload(standard: ["rain.std.only"], aggressive: ["rain.agg.only"])
        XCTAssertTrue(reloaded)
        var aggressive = SiteShieldSettings.defaults(for: "127.0.0.1")
        aggressive.adsLevel = .aggressive
        aggressive.shieldsEnabled = true
        SiteShields.store.setSiteShield(aggressive, for: "127.0.0.1", profileID: BrowserProfile.personalID)
        var off = SiteShieldSettings.defaults(for: "localhost")
        off.shieldsEnabled = false
        SiteShields.store.setSiteShield(off, for: "localhost", profileID: BrowserProfile.personalID)

        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        let aggressiveHTML = """
        <!doctype html><html><body>
        <script src="/std-only.js"></script>
        <script src="/agg-only.js"></script>
        <script src="/open.js"></script>
        </body></html>
        """
        server.setPages(documentHTML: aggressiveHTML, pages: ["/off": "<!doctype html><html><body><script src=\"/std-only.js\"></script></body></html>"])
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/levels"))
        let lists = RuleListStore.shared.lists
        let session = try await open(page, rules: lists[0])
        let runtime = try XCTUnwrap(session.runtime)
        let loaded = await waitUntil { server.count("/open.js") >= 1 && !runtime.webView.isLoading }
        XCTAssertTrue(loaded, "aggressive page did not settle")
        XCTAssertEqual(server.count("/std-only.js"), 0)
        XCTAssertEqual(server.count("/agg-only.js"), 0)

        LiveContentRules.shared.replace(RuleListStore.shared.standardLists)
        _ = await evalString(
            runtime.webView,
            "var s=document.createElement('script'); s.src='/agg-only.js?again=1'; document.body.appendChild(s);"
        )
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(server.count("/agg-only.js"), 0)
        XCTAssertEqual(server.count("/std-only.js"), 0)

        let offURL = try XCTUnwrap(URL(string: "http://localhost:\(server.port)/off"))
        let offSession = try await open(offURL, rules: lists[0])
        let offRuntime = try XCTUnwrap(offSession.runtime)
        let offLoaded = await waitUntil { server.count("/std-only.js") >= 1 && !offRuntime.webView.isLoading }
        XCTAssertTrue(offLoaded, "Shields-off page stayed blocked")
        let seen = server.count("/std-only.js")
        LiveContentRules.shared.replace(RuleListStore.shared.lists)
        _ = await evalString(
            offRuntime.webView,
            "var s=document.createElement('script'); s.src='/std-only.js?off=1'; document.body.appendChild(s);"
        )
        let stillOff = await waitUntil { server.count("/std-only.js") > seen }
        XCTAssertTrue(stillOff, "a Shields-off site installed rules after refresh")
        XCTAssertFalse(offRuntime.isBlockingEnabled)
    }

    private func stepDocumentReceivesCosmeticsWhenTheEnginePublishesLater() async throws {
        isolateRuntime()
        EngineStore.shared.suppressEnginesForTesting = true
        let resources = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let engine = try XCTUnwrap(AdblockEngine(rules: Self.rules))
        XCTAssertTrue(engine.useResources(json: resources))
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let bare = await waitUntil {
            runtime.webView.url?.path == "/page"
                && !runtime.webView.isLoading
                && runtime.injectedScriptletCount == 0
        }
        XCTAssertTrue(bare, "page did not commit before the engine existed")
        let display = await evalString(runtime.webView, Self.adDisplayScript)
        XCTAssertNotEqual(display, "missing")
        XCTAssertNotEqual(display, "none")
        let enabled = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertEqual(enabled, "true")
        EngineStore.shared.publishForTesting(engine)
        let covered = await waitUntil {
            runtime.injectedScriptletCount >= 1
        }
        let displayWhileWaiting = await evalString(runtime.webView, Self.adDisplayScript)
        XCTAssertTrue(covered, "scriptlets=\(runtime.injectedScriptletCount) display=\(displayWhileWaiting ?? "")")
        let hidden = await evalString(runtime.webView, Self.adDisplayScript)
        XCTAssertEqual(hidden, "none")
        let turnedOff = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertEqual(turnedOff, "false")
    }

    private func stepCrossOriginIframeScriptletRunsInThePageWorld() async throws {
        isolateRuntime()
        let frameServer = try FixtureServer(documentHTML: "pending")
        defer { frameServer.stop() }
        frameServer.setPages(documentHTML: """
        <!doctype html><html><body>
        <script>
        window.adConfig = window.adConfig || {};
        window.adConfig.enabled = true;
        function report() {
          var value = window.adConfig && window.adConfig.enabled;
          if (value === false) { fetch("/flag?v=false"); return; }
          setTimeout(report, 40);
        }
        setTimeout(report, 0);
        </script>
        </body></html>
        """)
        let html = """
        <!doctype html><html><body>
        <div class="rain-ad" id="ad">ad</div>
        <script>window.adConfig = window.adConfig || {}; window.adConfig.enabled = true;</script>
        <iframe src="http://127.0.0.1:\(frameServer.port)/frame"></iframe>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html)
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let patched = await waitUntil {
            frameServer.targetCount("/flag?v=false") >= 1 && runtime.injectedScriptletCount == 2
        }
        XCTAssertTrue(
            patched,
            "flag=\(frameServer.targetCount("/flag?v=false")) scriptlets=\(runtime.injectedScriptletCount)"
        )
        XCTAssertEqual(runtime.injectedScriptletCount, 2)
    }

    /// A page can tell a replaced function from a native one by printing it, and can do it
    /// through a new frame's `Function.prototype.toString` as well (2026-12-14: a video
    /// site's ad-blocker wall; about thirty of Rain's replacements printed their source).
    /// Every function a bare web view has must print the same in Rain, with the same name,
    /// length and own properties, from the page and through a frame: a new blank one, one
    /// that was removed, one that hasn't loaded and one that can't run scripts.
    func testReplacedPageFunctionsPrintAsNative() async throws {
        executionTimeAllowance = 300
        isolateRuntime()
        let rules = [
            "nano-stb, [native code], 17000, 0.001", "nano-sib, tick, 1000, 0.5",
            "no-setTimeout-if, rainNever", "no-setInterval-if, rainNever", "no-requestAnimationFrame-if, rainNever",
            "no-fetch-if, rainNever", "no-xhr-if, rainNever", "trusted-prevent-fetch, rainNever",
            "json-prune, rainNever", "json-prune-fetch-response, rainNever, , propsToMatch, /never",
            "json-prune-xhr-response, rainNever, , propsToMatch, /never",
            "json-edit, .rainNever", "trusted-json-edit, .rainNever=1",
            "json-edit-fetch-response, .rainNever, propsToMatch, /never",
            "trusted-json-edit-fetch-response, .rainNever=1, propsToMatch, /never",
            "json-edit-fetch-request, .rainNever, propsToMatch, /never",
            "trusted-json-edit-xhr-request, .rainNever=1, propsToMatch, /never",
            "jsonl-edit-xhr-response, .rainNever, propsToMatch, /never",
            "trusted-replace-fetch-response, rainNever, x, /never", "trusted-replace-xhr-response, rainNever, x, /never",
            "trusted-edit-inbound-object, JSON.stringify, 0, .rainNever=1", "edit-inbound-object, JSON.stringify, 0, .rainNever",
            "trusted-replace-outbound-text, atob, rainNever, x", "trusted-replace-argument, document.querySelector, 0, rainNever, condition, rainNever",
            "trusted-suppress-native-method, Document.prototype.adoptNode, rainNever", "trusted-override-element-method, HTMLAnchorElement.prototype.click, a.rainNever",
            "trusted-prevent-dom-bypass, Node.prototype.appendChild, fetch", "prevent-innerHTML, .rainNever",
            "aeld, rainNever", "no-window-open-if, rainNever", "nowoif, rainNever", "noeval-if, rainNever",
            "spoof-css, .rainNever, display, block",
            // Four that act, so the page shows the rules are in force and the replacements work.
            "no-setTimeout-if, rainBlockedTimer", "json-prune, rainPruned", "aeld, rainEvent", "no-fetch-if, rain-blocked",
        ].map { "127.0.0.1##+js(\($0))" }.joined(separator: "\n")
        let entry = try XCTUnwrap(FilterListCatalogLoader.bundled().lists.first { $0.id == "ubo-quick-fixes" })
        let engine = try XCTUnwrap(AdblockEngine(lists: [.init(entry: entry, text: rules)]))
        XCTAssertTrue(engine.useResources(json: try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())))
        EngineStore.shared.publishForTesting(engine)
        let server = try FixtureServer(documentHTML: "<!doctype html><html><body><p>page</p></body></html>")
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))

        let audit = #"""
        (function() {
          var out = {};
          function walk(prefix, root, T, full) {
            var seen = new Set();
            function record(label, fn) {
              var text;
              try { text = T.call(fn).replace(/\s+/g, ' '); } catch (e) { text = 'THROW ' + e.name; }
              if (full) text += ' | ' + fn.name + ' | ' + fn.length + ' | ' + Object.getOwnPropertyNames(fn).join(',');
              out[prefix + label] = text;
            }
            function props(label, obj) {
              if (!obj || (typeof obj !== 'object' && typeof obj !== 'function') || seen.has(obj)) return;
              seen.add(obj);
              Object.getOwnPropertyNames(obj).forEach(function(key) {
                var d;
                try { d = Object.getOwnPropertyDescriptor(obj, key); } catch (e) { return; }
                if (!d) return;
                if (typeof d.value === 'function') record(label + '.' + key, d.value);
                if (typeof d.get === 'function') record(label + '.get ' + key, d.get);
                if (typeof d.set === 'function') record(label + '.set ' + key, d.set);
              });
            }
            props('window', root);
            Object.getOwnPropertyNames(root).forEach(function(key) {
              var d;
              try { d = Object.getOwnPropertyDescriptor(root, key); } catch (e) { return; }
              var value = d && d.value;
              if (typeof value !== 'function') return;
              props(key, value);
              try { props(key + '.prototype', value.prototype); } catch (e) {}
            });
            ['JSON', 'Math', 'Reflect', 'Intl', 'navigator', 'document', 'console', 'performance', 'history', 'location', 'screen', 'speechSynthesis'].forEach(function(key) {
              try { props(key, root[key]); } catch (e) {}
            });
          }
          walk('', window, Function.prototype.toString, true);
          function nonFunction(label, T) {
            try { out[label] = T.call('x'); } catch (e) { out[label] = e.name + ' ' + e.message; }
          }
          nonFunction('toString of a string', Function.prototype.toString);
          var frame = document.createElement('iframe');
          document.body.appendChild(frame);
          var frameWindow = frame.contentWindow;
          var framePrinter = frameWindow.Function.prototype.toString;
          walk('a new frame, printed by the page: ', frameWindow, Function.prototype.toString, true);
          nonFunction('a new frame, toString of a string', framePrinter);
          // The usual pattern: take a frame's toString, drop the frame, then print.
          frame.remove();
          walk('printed by a removed frame: ', window, framePrinter, true);
          // A frame with an address hasn't loaded yet, and one that can't run scripts never
          // gets Rain's scripts: both still have to print the page's functions as native.
          var unloaded = document.createElement('iframe');
          unloaded.src = '/page?unloaded';
          document.body.appendChild(unloaded);
          walk('printed by a frame that has not loaded: ', window, unloaded.contentWindow.Function.prototype.toString, true);
          var inert = document.createElement('iframe');
          inert.setAttribute('sandbox', 'allow-same-origin');
          document.body.appendChild(inert);
          walk('printed by a frame without scripts: ', window, inert.contentDocument.defaultView.Function.prototype.toString, true);
          out['own toString'] = String(Object.prototype.hasOwnProperty.call(window.fetch, 'toString'));
          unloaded.remove();
          inert.remove();
          return JSON.stringify(out);
        })()
        """#
        func table(_ text: String?) throws -> [String: String] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(text).utf8)) as? [String: String])
        }

        let bareView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                 configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = .nonPersistent(); return c }())
        bareView.load(URLRequest(url: page))
        let bareLoaded = await waitUntil { !bareView.isLoading && bareView.url?.path == "/page" }
        XCTAssertTrue(bareLoaded)
        let bare = try table(await evalString(bareView, audit))
        XCTAssertGreaterThan(bare.count, 5000, "the audit must cover the platform's functions")

        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let ready = await waitUntil { !runtime.webView.isLoading && runtime.injectedScriptletCount >= 34 }
        XCTAssertTrue(ready, "the scriptlets must be in the page: \(runtime.injectedScriptletCount)")
        let rain = try table(await evalString(runtime.webView, audit))

        // The replacements are in force and still do their work, called the ways pages call them.
        let behaviour = """
        (function() {
          var r = {};
          var timer = setTimeout;
          timer(function rainBlockedTimer() { window.rainBlockedTimerRan = true; }, 0);
          timer(function() { window.rainPlainTimerRan = true; }, 0);
          r.pruned = JSON.stringify(JSON.parse('{"rainPruned":1,"kept":2}'));
          var heard = 0;
          document.addEventListener('rainEvent', function() { heard++; });
          document.dispatchEvent(new Event('rainEvent'));
          r.heard = heard;
          r.image = new Image() instanceof HTMLImageElement;
          class Sub extends WebSocket {}
          try {
            var socket = new Sub('ws://127.0.0.1:9/x');
            r.socket = [socket instanceof Sub, socket instanceof WebSocket, WebSocket.prototype.constructor === WebSocket].join(' ');
            socket.close();
          } catch (e) { r.socket = String(e); }
          try { WebSocket('ws://127.0.0.1:9/x'); r.called = 'no error'; } catch (e) { r.called = e.name; }
          fetch('/page').then(function(x) { return x.text(); }).then(function(t) { window.rainFetched = t.indexOf('page') !== -1; }, function() { window.rainFetched = 'failed'; });
          var xhr = new XMLHttpRequest();
          xhr.open('GET', '/page');
          xhr.onload = function() { window.rainLoaded = xhr.responseText.indexOf('page') !== -1; };
          xhr.send();
          return JSON.stringify(r);
        })()
        """
        let settled = "JSON.stringify([window.rainBlockedTimerRan === true, window.rainPlainTimerRan === true, window.rainFetched, window.rainLoaded])"
        let bareBehaviour = await evalString(bareView, behaviour)
        XCTAssertEqual(bareBehaviour, #"{"pruned":"{\"rainPruned\":1,\"kept\":2}","heard":1,"image":true,"socket":"true true true","called":"TypeError"}"#)
        let rainBehaviour = await evalString(runtime.webView, behaviour)
        XCTAssertEqual(rainBehaviour, #"{"pruned":"{\"kept\":2}","heard":0,"image":true,"socket":"true true true","called":"TypeError"}"#)
        let bareSettled = await waitUntil { await self.evalString(bareView, settled) == "[true,true,true,true]" }
        let bareEnd = await evalString(bareView, settled) ?? "nil"
        XCTAssertTrue(bareSettled, "control: \(bareEnd)")
        let rainSettled = await waitUntil { await self.evalString(runtime.webView, settled) == "[false,true,true,true]" }
        let rainEnd = await evalString(runtime.webView, settled) ?? "nil"
        XCTAssertTrue(rainSettled, "Rain: \(rainEnd)")
        let farbling = await evalString(runtime.webView, "String(window.__rainFarbling === true)")
        XCTAssertEqual(farbling, "true", "fingerprint protection must be on for its replacements to be audited")

        let told = bare.keys.sorted().filter { rain[$0] != bare[$0] }.map { "\($0): \(rain[$0] ?? "missing")" }
        XCTAssertEqual(told, [], "a page can tell these were replaced")
        // Not covered: Rain's own named globals (`__rain…`), a separate decision.
        let added = rain.keys.sorted().filter { bare[$0] == nil && !$0.contains("__rain") }
            .filter { !(rain[$0] ?? "").contains("[native code]") || (rain[$0] ?? "").contains("ProxyObject") }
        XCTAssertEqual(added, [], "functions Rain adds to the platform's objects must print as native")
    }

    /// Bug (2026-12-13): Rain cancelled every `about:srcdoc` subframe load, so frames built
    /// from the `srcdoc` attribute stayed empty on every site. They load now, a sandboxed one
    /// too, and the page's filter rules act inside them as in any same-site frame.
    func testSrcdocFramesLoadWithThePagesShields() async throws {
        executionTimeAllowance = 300
        isolateRuntime()
        let entry = try XCTUnwrap(FilterListCatalogLoader.bundled().lists.first { $0.id == "ubo-quick-fixes" })
        let engine = try XCTUnwrap(AdblockEngine(lists: [.init(entry: entry, text: "127.0.0.1##+js(no-fetch-if, rain-blocked)\n/rain-engine-stop-")]))
        XCTAssertTrue(engine.useResources(json: try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())))
        EngineStore.shared.publishForTesting(engine)
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        let origin = "http://127.0.0.1:\(server.port)"
        func inner(_ name: String) -> String {
            let script = "fetch('\(origin)/rain-blocked-\(name)').catch(function(){}).then(function(){ return fetch('\(origin)/rain-engine-stop-\(name)'); }).catch(function(){}).then(function(){ fetch('\(origin)/ran-\(name)').catch(function(){}); });"
            return "<p>\(name)</p><script>\(script)</script>".replacingOccurrences(of: "\"", with: "&quot;")
        }
        server.setPages(documentHTML: """
        <!doctype html><html><body>
        <iframe id="plain" srcdoc="\(inner("plain"))"></iframe>
        <iframe id="boxed" sandbox="allow-scripts" srcdoc="\(inner("boxed"))"></iframe>
        <iframe id="nested" srcdoc="<iframe srcdoc='<script>fetch(&quot;\(origin)/rain-blocked-nested&quot;).catch(function(){}).then(function(){ fetch(&quot;\(origin)/ran-nested&quot;) })</script>'></iframe>"></iframe>
        </body></html>
        """)
        let page = try XCTUnwrap(URL(string: "\(origin)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let ran = await waitUntil {
            server.targetCount("/ran-plain") >= 1 && server.targetCount("/ran-boxed") >= 1 && server.targetCount("/ran-nested") >= 1
        }
        let counts = "plain=\(server.targetCount("/ran-plain")) boxed=\(server.targetCount("/ran-boxed")) nested=\(server.targetCount("/ran-nested"))"
        XCTAssertTrue(ran, "a srcdoc frame stayed empty: \(counts)")
        XCTAssertEqual(server.targetCount("/rain-blocked-plain"), 0, "the page's rule did not act in its srcdoc frame")
        XCTAssertEqual(server.targetCount("/rain-blocked-boxed"), 0, "the page's rule did not act in its sandboxed srcdoc frame")
        XCTAssertEqual(server.targetCount("/rain-blocked-nested"), 0, "the page's rule did not act in a srcdoc frame inside a srcdoc frame")
        // The engine's own request rules, asked per fetch: a sandboxed frame has no address to ask for.
        XCTAssertEqual(server.targetCount("/rain-engine-stop-plain"), 0, "a request rule did not act in the srcdoc frame")
        XCTAssertEqual(server.targetCount("/rain-engine-stop-boxed"), 0, "a request rule did not act in the sandboxed srcdoc frame")
        let webView = try XCTUnwrap(session.webView)
        let text = try await webView.evaluateJavaScript("document.getElementById('plain').contentDocument.querySelector('p').textContent") as? String
        XCTAssertEqual(text, "plain")
    }

    func testSameURLCrossOriginIframesEachReceiveScriptlets() async throws {
        executionTimeAllowance = 600
        let frameServer = try FixtureServer(documentHTML: "pending")
        defer { frameServer.stop() }
        frameServer.setPages(documentHTML: """
        <!doctype html><html><body>
        <script>
        window.adConfig = window.adConfig || {};
        window.adConfig.enabled = true;
        function report() {
          var value = window.adConfig && window.adConfig.enabled;
          if (value === false) { fetch("/flag?v=false"); return; }
          setTimeout(report, 40);
        }
        function poke() {
          fetch("/poke").then(function(response) { return response.text(); }).then(function(body) {
            if (body === "reload") { location.reload(); return; }
            setTimeout(poke, 60);
          }).catch(function() { setTimeout(poke, 60); });
        }
        setTimeout(report, 0);
        setTimeout(poke, 0);
        </script>
        </body></html>
        """)
        let frameURL = "http://127.0.0.1:\(frameServer.port)/frame"
        let html = """
        <!doctype html><html><body>
        <div class="rain-ad" id="ad">ad</div>
        <script>window.adConfig = window.adConfig || {}; window.adConfig.enabled = true;</script>
        <iframe src="\(frameURL)"></iframe>
        <iframe src="\(frameURL)"></iframe>
        </body></html>
        """
        let server = try FixtureServer(documentHTML: html)
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let patched = await waitUntil {
            frameServer.targetCount("/flag?v=false") >= 2 && runtime.injectedScriptletCount >= 3
        }
        XCTAssertTrue(
            patched,
            "flag=\(frameServer.targetCount("/flag?v=false")) scriptlets=\(runtime.injectedScriptletCount)"
        )
        try await Task.sleep(nanoseconds: 300_000_000)
        let flags = frameServer.targetCount("/flag?v=false")
        let scriptlets = runtime.injectedScriptletCount
        frameServer.respondOnce("/poke", body: "reload")
        let reloaded = await waitUntil {
            frameServer.targetCount("/flag?v=false") > flags
                && runtime.injectedScriptletCount > scriptlets
        }
        XCTAssertTrue(
            reloaded,
            "reload flag=\(frameServer.targetCount("/flag?v=false")) was \(flags) scriptlets=\(runtime.injectedScriptletCount) was \(scriptlets)"
        )
    
        try await stepCrossOriginFrameReportCountsIntoItsOwnerMain()
        try await stepCrossOriginIframeScriptletRunsInThePageWorld()
}

    private func stepSaturatedQueryGateStillProtectsTheDocument() async throws {
        isolateRuntime()
        let rules = try await compileListedRule()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = BrowserSession(
            committedURL: page,
            rulesLoader: { _ in [rules] },
            webViewFactory: { configuration in
                WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            }
        )
        sessions.append(session)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        var held = 0
        while runtime.queryGate.tryBegin() {
            held += 1
        }
        XCTAssertEqual(held, ShieldInput.maxOutstanding)
        let waiting = await waitUntil { runtime.isMainFrameProvisional }
        XCTAssertTrue(waiting, "navigation did not reach policy while the query gate was full")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(server.count("/page"), 0, "the page loaded while every query slot was taken")
        XCTAssertEqual(runtime.injectedScriptletCount, 0)
        for _ in 0..<held {
            runtime.queryGate.end()
        }
        let covered = await waitUntil {
            !runtime.webView.isLoading
                && runtime.webView.url?.path == "/page"
                && runtime.injectedScriptletCount >= 1
        }
        let hidden = await evalString(runtime.webView, Self.adDisplayScript)
        let turnedOff = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertTrue(
            covered && hidden == "none" && turnedOff == "false",
            "scriptlets=\(runtime.injectedScriptletCount) display=\(hidden ?? "") enabled=\(turnedOff ?? "") hits=\(server.count("/page"))"
        )
    }

    func testFailedEngineReloadStillRecoversTheDocument() async throws {
        executionTimeAllowance = 600
        EngineStore.shared.suppressEnginesForTesting = true
        let resources = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let engine = try XCTUnwrap(AdblockEngine(rules: Self.rules))
        XCTAssertTrue(engine.useResources(json: resources))
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let bare = await waitUntil {
            runtime.webView.url?.path == "/page"
                && !runtime.webView.isLoading
                && runtime.injectedScriptletCount == 0
        }
        XCTAssertTrue(bare, "page did not commit before the engine existed")
        let loads = server.count("/page")
        server.hold("/page")
        EngineStore.shared.publishForTesting(engine)
        let started = await waitUntil {
            runtime.isMainFrameProvisional && server.count("/page") > loads
        }
        XCTAssertTrue(started, "recovery reload did not reach the server loads=\(server.count("/page"))")
        try await Task.sleep(nanoseconds: 100_000_000)
        runtime.webView.stopLoading()
        let retried = await waitUntil { server.count("/page") > loads + 1 }
        XCTAssertTrue(retried, "failed recovery reload was not tried again loads=\(server.count("/page"))")
        server.releaseHold("/page")
        let covered = await waitUntil {
            !runtime.webView.isLoading
                && runtime.webView.url?.path == "/page"
                && runtime.injectedScriptletCount >= 1
        }
        let hidden = await evalString(runtime.webView, Self.adDisplayScript)
        let turnedOff = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertTrue(
            covered && hidden == "none" && turnedOff == "false",
            "scriptlets=\(runtime.injectedScriptletCount) display=\(hidden ?? "") enabled=\(turnedOff ?? "") loads=\(server.count("/page"))"
        )
    
        try await stepDocumentReceivesCosmeticsWhenTheEnginePublishesLater()
        try await stepSaturatedQueryGateStillProtectsTheDocument()
}

    private func stepAThousandObservedReportsStayAtTheCap() async throws {
        isolateRuntime()
        let beforeStats = BrowserStats.totalBlocked
        defer { BrowserStats.totalBlocked = beforeStats }
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(
            documentHTML: Self.adPage(port: server.port),
            pages: ["/next": "<!doctype html><html><body>next</body></html>"]
        )
        server.hold("/next")
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        // The page's own blocked script is an observed report, queried off the main thread.
        // Read the baseline once it has landed: a late one would still count on this
        // surviving document during the switch below (connect-with-rain-ios 3.49).
        let settled = await waitUntil {
            !runtime.webView.isLoading && runtime.webView.url?.path == "/page" && !runtime.isMainFrameProvisional
                && runtime.observedBlockedLoadCount >= 1
        }
        XCTAssertTrue(settled, "observed-report page did not commit and report its blocked script")
        let baseline = runtime.observedBlockedLoadCount
        let huge = "http://127.0.0.1/" + String(repeating: "b", count: ShieldInput.maxURLLength)
        let hugeURL = try XCTUnwrap(URL(string: huge))
        XCTAssertGreaterThan(hugeURL.absoluteString.count, ShieldInput.maxURLLength)
        let main = try XCTUnwrap(runtime.currentMainDocumentForTesting)
        runtime.noteObservedBlockedLoad(url: hugeURL, in: main)
        XCTAssertEqual(runtime.observedBlockedLoadCount, baseline)
        let next = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/next"))
        runtime.webView.load(URLRequest(url: next))
        let pending = await waitUntil { runtime.isMainFrameProvisional && server.count("/next") >= 1 }
        XCTAssertTrue(pending, "committed document had no pending navigation")
        XCTAssertEqual(runtime.observedBlockedLoadCount, baseline, "provisional counters read the surviving record")
        for index in 0..<1_000 {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1/observed-\(index).js"))
            runtime.noteObservedBlockedLoad(url: url, in: main)
        }
        XCTAssertEqual(runtime.observedBlockedLoadCount, ObservedLoadSet.cap)
        runtime.webView.stopLoading()
        let restored = await waitUntil { !runtime.isMainFrameProvisional && runtime.webView.url?.path == "/page" }
        XCTAssertTrue(restored, "committed document did not return")
        XCTAssertEqual(runtime.observedBlockedLoadCount, ObservedLoadSet.cap)
    }

    func testSupersedingNavigationDoesNotRestoreTheCommittedPage() async throws {
        executionTimeAllowance = 600
        var off = SiteShieldSettings.defaults(for: "localhost")
        off.shieldsEnabled = false
        SiteShields.store.setSiteShield(off, for: "localhost", profileID: BrowserProfile.personalID)
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        let next = Self.adPage(port: server.port)
        server.setPages(
            documentHTML: Self.adPage(port: server.port),
            pages: [
                "/off": "<!doctype html><html><body>off</body></html>",
                "/next": next,
            ]
        )
        server.hold("/off")
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let ready = await waitUntil {
            runtime.blockedRequestCount >= 1 && runtime.webView.url?.path == "/page" && !runtime.isMainFrameProvisional
        }
        XCTAssertTrue(ready, "committed page did not settle")
        let epochA = runtime.blockedRequestEpoch
        let offURL = try XCTUnwrap(URL(string: "http://localhost:\(server.port)/off"))
        runtime.webView.load(URLRequest(url: offURL))
        let pending = await waitUntil { server.count("/off") >= 1 && runtime.isMainFrameProvisional }
        XCTAssertTrue(pending, "provisional navigation did not start")
        let epochB = runtime.blockedRequestEpoch
        XCTAssertNotEqual(epochB, epochA)
        let listed = server.count("/listed.js")
        _ = await evalString(
            runtime.webView,
            "fetch('http://127.0.0.1:\(server.port)/listed.js?during=1').catch(function(){})"
        )
        let leaked = await waitUntil(timeoutSeconds: 3) { server.count("/listed.js") > listed }
        XCTAssertFalse(leaked, "committed fetch was allowed while the next navigation was pending")
        let nextURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/next"))
        runtime.webView.load(URLRequest(url: nextURL))
        let committed = await waitUntil {
            !runtime.isMainFrameProvisional
                && !runtime.webView.isLoading
                && runtime.webView.url?.path == "/next"
        }
        XCTAssertTrue(
            committed,
            "url=\(runtime.webView.url?.absoluteString ?? "") provisional=\(runtime.isMainFrameProvisional)"
        )
        XCTAssertNotEqual(runtime.blockedRequestEpoch, epochA)
        XCTAssertNotEqual(runtime.blockedRequestEpoch, epochB)
        XCTAssertGreaterThan(runtime.blockedRequestEpoch, epochB)
        XCTAssertTrue(runtime.isBlockingEnabled)
    
        try await stepCancelledProvisionalNavigationKeepsTheCommittedPageProtected()
        try await stepAThousandObservedReportsStayAtTheCap()
        try await stepCancelledNavigationStillReceivesEngineCosmetics()
        try await stepStaleRequestDoesNotCountOnTheNextDocument()
}

    private func stepPostToFragmentURLIsANewDocument() async throws {
        isolateRuntime()
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.postPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let ready = await waitUntil { runtime.blockedRequestCount >= 1 && runtime.isBlockingEnabled }
        XCTAssertTrue(ready, "POST fixture did not settle")
        let epoch = runtime.blockedRequestEpoch
        let countA = runtime.blockedRequestCount
        let loadsA = server.count("/page")
        var disabled = SiteShieldSettings.defaults(for: "127.0.0.1")
        disabled.shieldsEnabled = false
        SiteShields.store.setSiteShield(disabled, for: "127.0.0.1", profileID: BrowserProfile.personalID)
        _ = await evalString(
            runtime.webView,
            "var form = document.createElement('form'); form.method = 'POST'; form.action = '/page#new'; document.body.appendChild(form); form.submit();"
        )
        let posted = await waitUntil {
            !runtime.webView.isLoading
                && runtime.blockedRequestEpoch != epoch
                && runtime.isBlockingEnabled == false
                && runtime.webView.url?.fragment == "new"
        }
        XCTAssertTrue(
            posted,
            "epoch=\(runtime.blockedRequestEpoch) blocking=\(runtime.isBlockingEnabled) url=\(runtime.webView.url?.absoluteString ?? "")"
        )
        var enabled = SiteShieldSettings.defaults(for: "127.0.0.1")
        enabled.shieldsEnabled = true
        SiteShields.store.setSiteShield(enabled, for: "127.0.0.1", profileID: BrowserProfile.personalID)
        let loadsAfterPost = server.count("/page")
        XCTAssertEqual(loadsAfterPost, loadsA + 1, "P1-4 POST must create a new document")
        let cachedLoads8 = server.count("/page")
        runtime.webView.goBack()
        let back = try await waitForCachedRestore(server, loads: cachedLoads8) {
            let persisted = await self.evalString(runtime.webView, "document.documentElement.dataset.persisted")
            let last = await self.evalString(runtime.webView, "document.documentElement.dataset.last")
            return persisted == "1" && last == "blocked"
        }
        XCTAssertTrue(back, "P1-4 Back must restore A and deny its fresh ?back request, not rebind identity")
        XCTAssertEqual(runtime.blockedRequestEpoch, epoch, "P1-4 Back must recover A's original identity")
        XCTAssertTrue(runtime.isBlockingEnabled, "P1-4 restored A must refresh Shields policy")
        XCTAssertEqual(runtime.blockedRequestCount, countA + 1, "P1-4 restore-only denial must count exactly once")
        XCTAssertEqual(server.count("/engine-only.js"), 0, "P1-4 restore-only ?back must never be served")
        XCTAssertEqual(server.count("/page"), loadsAfterPost, "P1-4 Back must use bfcache without reloading A")
    }

    private func stepCancelledNavigationStillReceivesEngineCosmetics() async throws {
        isolateRuntime()
        EngineStore.shared.suppressEnginesForTesting = true
        let resources = try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())
        let engine = try XCTUnwrap(AdblockEngine(rules: Self.rules))
        XCTAssertTrue(engine.useResources(json: resources))
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(
            documentHTML: Self.adPage(port: server.port),
            pages: ["/off": "<!doctype html><html><body>off</body></html>"]
        )
        server.hold("/off")
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let bare = await waitUntil {
            runtime.webView.url?.path == "/page"
                && !runtime.webView.isLoading
                && runtime.injectedScriptletCount == 0
        }
        XCTAssertTrue(bare, "page did not commit before the engine existed")
        let display = await evalString(runtime.webView, Self.adDisplayScript)
        XCTAssertNotEqual(display, "none")
        let enabled = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertEqual(enabled, "true")
        // Stop that lands before WebKit starts the navigation still stops it (3.49). First while
        // Rain holds WebKit's decision (its scripts install first): the late `.allow` used to start
        // /off after Stop.
        let off = try XCTUnwrap(URL(string: "http://localhost:\(server.port)/off"))
        let gate = QueryHold()
        BrowserRuntime.heldPolicyGateForTesting = { await gate.wait() }
        defer {
            BrowserRuntime.heldPolicyGateForTesting = nil
            BrowserRuntime.didAllowHeldPolicyForTesting = nil
            gate.resumeAll()
        }
        runtime.webView.load(URLRequest(url: off))
        let held = await waitUntil { gate.arrived >= 1 && runtime.isMainFrameProvisional }
        XCTAssertTrue(held, "the decision for /off was never held")
        BrowserRuntime.heldPolicyGateForTesting = nil
        EngineStore.shared.publishForTesting(engine)
        XCTAssertTrue(runtime.isMainFrameProvisional, "publication reloaded the provisional navigation")
        session.stop()
        gate.resumeAll()
        let covered = await waitUntil {
            !runtime.isMainFrameProvisional
                && runtime.webView.url?.host == "127.0.0.1"
                && runtime.injectedScriptletCount >= 1
        }
        let hidden = await evalString(runtime.webView, Self.adDisplayScript)
        let turnedOff = await evalString(runtime.webView, "String(window.adConfig && window.adConfig.enabled)")
        XCTAssertTrue(
            covered && hidden == "none" && turnedOff == "false",
            "scriptlets=\(runtime.injectedScriptletCount) display=\(hidden ?? "") enabled=\(turnedOff ?? "") url=\(runtime.webView.url?.absoluteString ?? "") provisional=\(runtime.isMainFrameProvisional) loading=\(runtime.webView.isLoading) offRequests=\(server.count("/off")) pageRequests=\(server.count("/page"))"
        )
        XCTAssertEqual(server.count("/off"), 0, "the stopped navigation still went to /off")

        // Then right after Rain allows it, while WebKit moves it to a new process for localhost:
        // that ends with no failure callback, and the tab stayed provisional on /off for good.
        BrowserRuntime.didAllowHeldPolicyForTesting = { [weak session] in
            BrowserRuntime.didAllowHeldPolicyForTesting = nil
            session?.stop()
        }
        runtime.webView.load(URLRequest(url: off))
        let allowed = await waitUntil { BrowserRuntime.didAllowHeldPolicyForTesting == nil }
        XCTAssertTrue(allowed, "the decision for /off was never allowed")
        let returned = await waitUntil(timeoutSeconds: 3) { !runtime.isMainFrameProvisional }
        XCTAssertTrue(
            returned && runtime.shields.host == "127.0.0.1",
            "provisional=\(runtime.isMainFrameProvisional) shields=\(runtime.shields.host) url=\(runtime.webView.url?.absoluteString ?? "") loading=\(runtime.webView.isLoading)"
        )
        let late = await waitUntil(timeoutSeconds: 1) { server.count("/off") > 0 }
        XCTAssertFalse(late, "the navigation stopped after `.allow` still went to /off")

        // A redirected page that has committed is not Stop's to undo while it still loads: it
        // keeps its own Shields, not the previous page's.
        let redirects = try PlaylistFixtureServer()
        defer { redirects.stop() }
        redirects.setRoutes(["/target": "<html><body>target<img src=\"/slow.png\"></body></html>"], cacheable: false)
        redirects.holdResponse(at: "/slow.png")
        defer { redirects.releaseResponse() }
        redirects.redirect("/go", to: "http://localhost:\(redirects.port)/target")
        runtime.webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(redirects.port)/go"))))
        let loading = await waitUntil {
            runtime.webView.url?.path == "/target" && redirects.hasHeldRequest && runtime.webView.isLoading
        }
        XCTAssertTrue(loading, "the redirected page did not commit and hold its image")
        XCTAssertEqual(runtime.shields.host, "localhost")
        session.stop()
        XCTAssertEqual(runtime.shields.host, "localhost", "Stop gave the redirected page the previous page's Shields")
    }

    private func stepPrivateQueryAfterCloseIsNotCounted() async throws {
        isolateRuntime()
        let hold = QueryHold()
        RequestHandler.afterEngineQuery = { await hold.wait() }
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let rule = try await compileListedRule()
        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(
                id: id,
                browsingContext: BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [rule] },
                webViewFactory: { configuration in
                    WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                }
            )
        })
        workspaces.append(workspace)
        var controller: BrowserWindowController? = try workspace.newWindow()
        let ready = await waitUntil { controller?.session.runtime?.protectionReady == true }
        XCTAssertTrue(ready, "private rules did not attach")
        controller?.session.runtime?.requestLoad(page)
        let runtime = try XCTUnwrap(controller?.session.runtime)
        let runtimeID = ObjectIdentifier(runtime)
        var persistedByThisRuntime = 0
        BrowserStats.onIncrementForTesting = { contributor in
            if contributor == runtimeID { persistedByThisRuntime += 1 }
        }
        defer { BrowserStats.onIncrementForTesting = nil }
        let entered = await waitUntil { hold.arrived >= 1 }
        XCTAssertTrue(entered, "private query never paused")
        let counted = runtime.blockedRequestCount
        let hits = runtime.cosmeticHits
        controller?.session.close()
        runtime.detachSessionForTesting()
        controller = nil
        workspace.closeAll(recordClosedTabs: false)
        hold.resumeAll()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(runtime.isClosed)
        XCTAssertEqual(runtime.blockedRequestCount, counted)
        XCTAssertEqual(runtime.cosmeticHits, hits)
        XCTAssertNil(runtime.diagnosticLine("page network=1 cosmetic=0"))
        XCTAssertEqual(persistedByThisRuntime, 0, "closed private runtime persisted a late count")
    }

    private func stepStaleRequestDoesNotCountOnTheNextDocument() async throws {
        isolateRuntime()
        let hold = QueryHold()
        RequestHandler.afterEngineQuery = { await hold.wait() }
        defer { RequestHandler.afterEngineQuery = nil }
        let server = try FixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setPages(documentHTML: Self.adPage(port: server.port), pages: ["/clean": Self.cleanPage()])
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let session = try await open(page, rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        let entered = await waitUntil { hold.arrived >= 1 }
        XCTAssertTrue(entered, "the request query never paused")
        let clean = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/clean"))
        runtime.webView.load(URLRequest(url: clean))
        let reset = await waitUntil {
            !runtime.webView.isLoading
                && runtime.webView.url?.path == "/clean"
                && runtime.blockedRequestCount == 0
        }
        XCTAssertTrue(reset, "clean document did not settle count=\(runtime.blockedRequestCount)")
        let epoch = runtime.blockedRequestEpoch
        hold.resumeAll()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(runtime.blockedRequestCount, 0)
        XCTAssertEqual(runtime.blockedRequestEpoch, epoch)
    }

    /// Server redirects (`connect-with-rain-ios` 3.49 follow-up). WebKit asks the main-frame
    /// decision for every hop, then reports the redirect on the same `WKNavigation`, with no
    /// second start. Each hop's decision arms a new provisional generation, which nothing bound,
    /// so the hop's commit, finish and failure matched nothing: a page that had loaded stayed
    /// provisional (no Not Secure, zoom, Tab Overview picture or favicon, no reload once the
    /// engine was ready), and the next Stop or failure put back the Shields from before the
    /// redirects.
    func testServerRedirectsSettleOnTheirFinalDocument() async throws {
        executionTimeAllowance = 300
        isolateRuntime()
        var off = SiteShieldSettings.defaults(for: "localhost")
        off.shieldsEnabled = false
        SiteShields.store.setSiteShield(off, for: "localhost", profileID: BrowserProfile.personalID)
        EngineStore.shared.suppressEnginesForTesting = true
        let engine = try XCTUnwrap(preparedEngine)
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let closed = try PlaylistFixtureServer()
        let closedPort = closed.port
        closed.stop()
        let local = "http://127.0.0.1:\(server.port)"
        let named = "http://localhost:\(server.port)"
        server.setRoutes([
            "/ads": Self.adPage(port: server.port),
            "/final": """
            <!doctype html><html><head><title>Final</title><link rel="icon" href="/brand.png"></head>
            <body><p>final</p><img src="/slow.png"></body></html>
            """,
            "/landing": "<!doctype html><html><head><title>Landing</title></head><body>landing</body></html>",
        ], cacheable: false)
        server.servePNG(path: "/brand.png", data: try XCTUnwrap(Self.iconPNG()))
        server.redirect("/to-ads", to: "\(local)/ads")
        server.redirect("/same", to: "\(local)/final")
        server.redirect("/cross", to: "\(named)/hop")
        server.redirect("/hop", to: "\(named)/landing")
        server.redirect("/stop", to: "\(local)/held")
        server.redirect("/refused", to: "http://127.0.0.1:\(closedPort)/gone")

        // A fresh tab whose first load is a cross-site 302, before the engine exists: the page is
        // built without cosmetics and reloads with them once the engine is ready. A tab left
        // provisional waited for a commit that had already happened.
        let session = try await open(try XCTUnwrap(URL(string: "\(named)/to-ads")), rules: try await compileListedRule())
        let runtime = try XCTUnwrap(session.runtime)
        func load(_ address: String) throws {
            runtime.webView.load(URLRequest(url: try XCTUnwrap(URL(string: address))))
        }
        let bare = await waitUntil { runtime.webView.url?.path == "/ads" && !runtime.webView.isLoading }
        XCTAssertTrue(bare, "the first redirect did not load: url=\(runtime.webView.url?.absoluteString ?? "")")
        XCTAssertFalse(runtime.isMainFrameProvisional, "a loaded first redirect stayed provisional")
        XCTAssertEqual(runtime.committedMainFrameURL?.path, "/ads")
        XCTAssertEqual(runtime.shields.host, "127.0.0.1")
        EngineStore.shared.publishForTesting(engine)
        let covered = await waitUntil {
            guard runtime.injectedScriptletCount >= 1, !runtime.webView.isLoading else { return false }
            return await self.evalString(runtime.webView, Self.adDisplayScript) == "none"
        }
        XCTAssertTrue(covered, "the redirected page never reloaded with the engine: scriptlets=\(runtime.injectedScriptletCount) loads=\(server.receivedRequestCount(at: "/ads"))")

        // Same-site 302 to a page whose image is still loading: no longer provisional once it
        // commits, and still not at finish.
        server.holdResponse(at: "/slow.png")
        try load("\(local)/same")
        let committed = await waitUntil { runtime.webView.url?.path == "/final" && server.hasHeldRequest }
        XCTAssertTrue(committed, "the same-site redirect did not commit")
        XCTAssertTrue(runtime.webView.isLoading)
        XCTAssertFalse(runtime.isMainFrameProvisional, "a committed redirect stayed provisional")
        XCTAssertEqual(runtime.committedMainFrameURL?.path, "/final")
        XCTAssertEqual(session.connectionSecurity, .notSecure, "an http page reached by a redirect showed no Not Secure")
        XCTAssertTrue(session.canAdjustPageZoom)
        server.releaseResponse()
        let finished = await waitUntil { !runtime.webView.isLoading && !session.isPageLoading }
        XCTAssertTrue(finished, "the same-site redirect did not finish")
        XCTAssertFalse(runtime.isMainFrameProvisional, "a finished redirect stayed provisional")
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        XCTAssertTrue(TabOverviewSnapshotStore.canCapture(session), "Tab Overview took no picture of a redirected page")
        // The sidebar reads a page's own icon only while the document it asked about is current
        // and committed (`SidebarViewController`); the store gets the same check here.
        let favicons = SidebarFaviconStore()
        let final = try XCTUnwrap(runtime.webView.url)
        let document = session.faviconDocumentGeneration
        favicons.resolve(pageURL: final, webView: runtime.webView, document: document) {
            session.faviconDocumentGeneration == document && session.runtime?.isMainFrameProvisional != true
        }
        let icon = await waitUntil { favicons.image(for: SidebarFaviconStore.key(for: final)) != nil }
        XCTAssertTrue(icon, "the redirected page's own icon was not read: requests=\(server.receivedRequestCount(at: "/brand.png"))")

        // A chain of two (cross-site, then same-site) to a host whose Shields are off: the final
        // document's settings apply, and a later navigation that is stopped returns to this page,
        // not to the one before the redirects.
        try load("\(local)/cross")
        let landed = await waitUntil { runtime.webView.url?.path == "/landing" && !runtime.webView.isLoading }
        XCTAssertTrue(landed, "the chain of two did not finish")
        XCTAssertFalse(runtime.isMainFrameProvisional, "a finished chain of two stayed provisional")
        XCTAssertEqual(runtime.shields.host, "localhost")
        XCTAssertFalse(runtime.isBlockingEnabled, "Shields off for the final host did not apply")
        XCTAssertEqual(runtime.committedMainFrameURL?.host, "localhost")
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        server.holdResponse(at: "/next")
        try load("\(local)/next")
        let next = await waitUntil { server.hasHeldRequest && runtime.isMainFrameProvisional }
        XCTAssertTrue(next, "the next navigation did not start")
        XCTAssertEqual(runtime.shields.host, "127.0.0.1")
        session.stop()
        let back = await waitUntil { !runtime.isMainFrameProvisional }
        server.releaseResponse()
        XCTAssertTrue(back, "Stop left the next navigation provisional")
        XCTAssertEqual(runtime.shields.host, "localhost", "Stop put back the Shields from before the redirects")
        XCTAssertFalse(runtime.isBlockingEnabled)
        XCTAssertEqual(runtime.committedMainFrameURL?.path, "/landing")
        XCTAssertEqual(session.connectionSecurity, .notSecure)

        // A hop whose target refuses the connection fails the navigation: the committed page
        // comes back with its own Shields under the failure page.
        try load("\(named)/refused")
        let failed = await waitUntil { session.failedLoad != nil }
        XCTAssertTrue(failed, "the refused hop did not fail")
        XCTAssertFalse(runtime.isMainFrameProvisional, "a failed redirect hop left the tab provisional")
        XCTAssertEqual(runtime.shields.host, "localhost", "a failed redirect hop kept its target's Shields")
        XCTAssertFalse(runtime.isBlockingEnabled)
        XCTAssertEqual(runtime.committedMainFrameURL?.path, "/landing")

        // Stop during a cross-site redirect whose target is held: the hop has its target's
        // Shields, and WebKit may have moved it to another web process, where Stop gets no
        // failure callback. The committed page comes back all the same.
        server.holdResponse(at: "/held")
        try load("\(named)/stop")
        let hop = await waitUntil {
            server.hasHeldRequest && runtime.isMainFrameProvisional && runtime.shields.host == "127.0.0.1"
        }
        XCTAssertTrue(hop, "the redirect did not reach its held target")
        // Read at once: a late -999 from WebKit would also return, and isn't Stop's own doing.
        session.stop()
        XCTAssertFalse(runtime.isMainFrameProvisional, "Stop during a redirect left the tab provisional")
        server.releaseResponse()
        XCTAssertEqual(runtime.shields.host, "localhost", "Stop during a redirect kept the hop's Shields")
        XCTAssertFalse(runtime.isBlockingEnabled)
        XCTAssertEqual(runtime.committedMainFrameURL?.path, "/landing")
        XCTAssertEqual(session.connectionSecurity, .notSecure)
        let late = await waitUntil(timeoutSeconds: 1.5) { runtime.committedMainFrameURL?.path == "/held" }
        XCTAssertFalse(late, "the redirect stopped during its hop committed anyway")
        // Last, Stop the moment WebKit reports the redirect: a hop moving to another web process
        // may then end with no failure callback, so Stop itself must return. WebKit can be left
        // loading a page it never shows, so nothing runs after this.
        var returned: (provisional: Bool, shields: String)?
        BrowserRuntime.didBindRedirectForTesting = { [weak session, weak runtime] in
            BrowserRuntime.didBindRedirectForTesting = nil
            session?.stop()
            returned = runtime.map { ($0.isMainFrameProvisional, $0.shields.host) }
        }
        server.holdResponse(at: "/held")
        try load("\(named)/stop")
        let reported = await waitUntil { returned != nil }
        XCTAssertTrue(reported, "the redirect was never reported")
        XCTAssertEqual(returned?.provisional, false, "Stop as the redirect was reported left the tab provisional")
        XCTAssertEqual(returned?.shields, "localhost", "Stop as the redirect was reported kept the hop's Shields")
        let lateAgain = await waitUntil(timeoutSeconds: 1.5) { runtime.committedMainFrameURL?.path == "/held" }
        XCTAssertFalse(lateAgain, "the redirect stopped as it was reported committed anyway")
        XCTAssertFalse(runtime.isMainFrameProvisional)
        XCTAssertEqual(runtime.committedMainFrameURL?.path, "/landing")
        server.releaseResponse()
    }

    private static func iconPNG() -> Data? {
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private var preparedEngine: AdblockEngine!

    private func isolateRuntime() {
        for session in sessions {
            session.close()
        }
        sessions.removeAll()
        for workspace in workspaces {
            workspace.closeAll(recordClosedTabs: false)
        }
        workspaces.removeAll()
        RequestHandler.afterEngineQuery = nil
        RequestHandler.didQueryEngineForTesting = nil
        BrowserRuntime.heldPolicyGateForTesting = nil
        BrowserRuntime.didAllowHeldPolicyForTesting = nil
        BrowserRuntime.didBindRedirectForTesting = nil
        BrowserStats.onIncrementForTesting = nil
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        ContentRuleListIO.storeOverride = nil
        SiteShields.install(MemorySiteShieldSettingsStore())
        EngineStore.shared.resetForTesting()
        EngineStore.shared.engineOverride = preparedEngine
    }

    private func stepMemoryStoreResolvesRegistrableDomain() {
        let store = MemorySiteShieldSettingsStore()
        var settings = SiteShieldSettings.defaults(for: "news.example.co.uk")
        settings.blockScripts = true
        store.setSiteShield(settings, for: "news.example.co.uk", profileID: BrowserProfile.personalID)

        let resolved = SiteShieldSettings.resolved(
            for: URL(string: "https://news.example.co.uk/story")!,
            store: store
        )
        XCTAssertEqual(resolved.host, "example.co.uk")
        XCTAssertTrue(resolved.blockScripts)
        XCTAssertEqual(store.siteShield(for: "www.example.co.uk", profileID: BrowserProfile.personalID)?.host, "example.co.uk")
        XCTAssertEqual(store.siteShield(for: "example.co.uk", profileID: BrowserProfile.personalID)?.blockScripts, true)
    }

    private func stepSiteShieldSetReplacesTheSameHost() async throws {
        let url = directory.appendingPathComponent("shields-replace.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        try await store.setSiteShield(BrowserSiteShield(
            host: " example.com ",
            shieldsEnabled: true,
            adsLevel: .standard,
            blockScripts: false,
            fingerprinting: .standard,
            cookies: .thirdParty,
            updated: Date(timeIntervalSince1970: 10)
        ))
        let replacement = BrowserSiteShield(
            host: "example.com",
            shieldsEnabled: false,
            adsLevel: .aggressive,
            blockScripts: true,
            fingerprinting: .off,
            cookies: .all,
            updated: Date(timeIntervalSince1970: 20)
        )
        try await store.setSiteShield(replacement)
        try await store.setSiteShield(BrowserSiteShield(
            host: "example.org",
            shieldsEnabled: true,
            adsLevel: .standard,
            blockScripts: false,
            fingerprinting: .standard,
            cookies: .thirdParty,
            updated: Date(timeIntervalSince1970: 15)
        ))
        let storedCom = try await store.siteShield(for: "example.com")
        let storedOrg = try await store.siteShield(for: "example.org")
        XCTAssertEqual(storedCom, replacement)
        XCTAssertEqual(storedOrg?.host, "example.org")
        let reopened = try await BrowserLibraryStore.open(at: url)
        let reopenedCom = try await reopened.siteShield(for: "example.com")
        let reopenedOrg = try await reopened.siteShield(for: "example.org")
        XCTAssertEqual(reopenedCom, replacement)
        XCTAssertEqual(reopenedOrg?.adsLevel, .standard)
    }

    private func open(_ url: URL, rules: WKContentRuleList) async throws -> BrowserSession {
        let session = BrowserSession(
            committedURL: url,
            rulesLoader: { _ in [rules] },
            webViewFactory: { configuration in
                WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            }
        )
        sessions.append(session)
        session.activate()
        return session
    }

    private func openSimulated(
        _ url: URL,
        documents: [String: Data],
        rules: WKContentRuleList
    ) async throws -> BrowserSession {
        let session = BrowserSession(
            committedURL: url,
            rulesLoader: { _ in [rules] },
            webViewFactory: { configuration in
                let view = SimulatedWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                view.documents = documents
                return view
            }
        )
        sessions.append(session)
        session.activate()
        return session
    }

    private func compileListedRule() async throws -> WKContentRuleList {
        let storeURL = directory.appendingPathComponent("rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        let store = try XCTUnwrap(WKContentRuleListStore(url: storeURL))
        ContentRuleListIO.storeOverride = store
        let json = #"[{"trigger":{"url-filter":"listed\\.js"},"action":{"type":"block"}}]"#
        try await ContentRuleListIO.compile(identifier: "rain.runtime.listed", json: json)
        let lookedUp = await ContentRuleListIO.lookUp(identifier: "rain.runtime.listed")
        return try XCTUnwrap(lookedUp)
    }

    /// WebKit loaded the page again instead of restoring it from its back/forward cache.
    private struct BackForwardCacheMiss: Error, CustomStringConvertible {
        let path: String
        var description: String {
            "WebKit loaded \(path) again instead of restoring it from its back/forward cache, three times running (memory pressure?)"
        }
    }

    /// Waits for `restored` after a Back the step expects WebKit to serve from its
    /// back/forward cache. Under memory pressure WebKit drops that cache and loads the page
    /// again:
    /// a fresh page can't show what the step checks, so the step ends with
    /// `BackForwardCacheMiss`, before any check, and `againIfUncached` runs it again.
    private func waitForCachedRestore(_ server: FixtureServer, loads: Int, path: String = "/page",
                                      _ restored: () async -> Bool) async throws -> Bool {
        var missed = false
        let done = await waitUntil {
            if server.count(path) > loads { missed = true; return true }
            return await restored()
        }
        if missed { throw BackForwardCacheMiss(path: path) }
        return done
    }

    /// Runs a step that relies on WebKit's back/forward cache, up to three times when WebKit
    /// dropped the page. Each step builds its own server and runtime, so a run starts clean.
    private func againIfUncached(_ step: () async throws -> Void) async throws {
        for attempt in 1...3 {
            do {
                return try await step()
            } catch is BackForwardCacheMiss where attempt < 3 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func waitUntil(timeoutSeconds: Double = 12, _ predicate: () async -> Bool) async -> Bool {
        let attempts = Int(timeoutSeconds / 0.05)
        for _ in 0..<attempts {
            if await predicate() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return await predicate()
    }

    private func evalString(_ webView: WKWebView, _ script: String) async -> String? {
        let value = try? await webView.evaluateJavaScript(script)
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static let adDisplayScript = """
    (function() {
      var el = document.querySelector('.rain-ad');
      if (!el) return 'missing';
      return getComputedStyle(el).display;
    })()
    """

    private static func adPage(port: UInt16, listedPath: String = "/listed.js") -> String {
        let listed = "http://127.0.0.1:\(port)\(listedPath)"
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>fixture</title></head><body>
        <div class="rain-ad" id="ad">ad</div>
        <script>window.adConfig = window.adConfig || {}; window.adConfig.enabled = true;</script>
        <script src="\(listed)"></script>
        <script>fetch("\(listed)").catch(function(){});</script>
        </body></html>
        """
    }

    private static func cleanPage() -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>clean</title></head><body>
        <script>window.adConfig = window.adConfig || {}; window.adConfig.enabled = true;</script>
        </body></html>
        """
    }

    private static var requestEvent: String { "rain-req-" + String(BrowserScripts.launchToken.prefix(8)) }
    private static var replyEvent: String { "rain-rep-" + String(BrowserScripts.launchToken.prefix(8)) }
    private static var invalidateEvent: String { "rain-inv-" + String(BrowserScripts.launchToken.prefix(8)) }

    private static let restoreLifecycle = """
    var n=0;
    window.addEventListener('pageshow', function(e){
      if(e.isTrusted && e.persisted) document.documentElement.dataset.persisted=++n;
    });
    window.addEventListener('pagehide', function(e){
      if(!e.isTrusted) return;
      try { Object.defineProperty(window, '__rainRequestBlocking', {value:{document:'2',epoch:'2'}, configurable:false}); } catch(_) {}
      window.String=function(){return '2';};
      window.JSON={parse:function(){return {};}, stringify:function(){return '2';}};
      Object.defineProperty=function(){};
    });
    """

    private static func restorablePage(port: UInt16) -> String {
        adPage(port: port) + """
        <script>
        \(restoreLifecycle)
        window.addEventListener('pageshow', function(e){
          if(!e.isTrusted) return;
          document.documentElement.dataset.last='';
          fetch('/engine-only.js?same').then(function(){document.documentElement.dataset.last='ok';},
            function(){document.documentElement.dataset.last='blocked';});
        });
        </script>
        """
    }

    private static func attackPage(port: UInt16) -> String {
        adPage(port: port) + "<iframe src='/frame'></iframe><script>" + restoreLifecycle + "</script>"
    }

    private static func attackFrame(visibilityAttack: Bool = false) -> String {
        """
        <!doctype html><html><body><script>
        window.addEventListener('\(visibilityAttack ? "visibilitychange" : "pageshow")', function(e){
          if(!e.isTrusted || !(\(visibilityAttack ? "document.visibilityState==='visible'" : "e.persisted"))) return;
          document.documentElement.dataset.vis='pending'; document.documentElement.dataset.par='pending';
          fetch('/engine-only.js?vis').then(function(){document.documentElement.dataset.vis='ok';},
            function(){document.documentElement.dataset.vis='blocked';});
          parent.fetch('/engine-only.js?parent').then(function(){document.documentElement.dataset.par='ok';},
            function(){document.documentElement.dataset.par='blocked';});
          document.documentElement.dataset.issued='2';
        });
        </script></body></html>
        """
    }

    private static func crossOriginAttackPage(port: UInt16) -> String {
        adPage(port: port) + """
        <script>
        \(restoreLifecycle)
        window.addEventListener('message', function(e){
          if(e.data==='vis:issued') document.documentElement.dataset.childIssued='1';
          if(e.data==='vis:ok' || e.data==='vis:blocked') document.documentElement.dataset.childVis=e.data;
        });
        </script><iframe src='http://localhost:\(port)/xframe'></iframe>
        """
    }

    private static func crossOriginAttackFrame(visibilityAttack: Bool = false) -> String {
        """
        <!doctype html><html><body><script>
        window.addEventListener('\(visibilityAttack ? "visibilitychange" : "pageshow")', function(e){
          if(!e.isTrusted || !(\(visibilityAttack ? "document.visibilityState==='visible'" : "e.persisted"))) return;
          parent.postMessage('vis:issued','*');
          fetch('/engine-only.js?vis').then(function(){parent.postMessage('vis:ok','*');},
            function(){parent.postMessage('vis:blocked','*');});
        });
        </script></body></html>
        """
    }

    private static func postPage(port: UInt16) -> String {
        adPage(port: port) + """
        <script>
        \(restoreLifecycle)
        window.addEventListener('pageshow', function(e){
          if(!e.isTrusted || !e.persisted) return;
          document.documentElement.dataset.last='';
          fetch('/engine-only.js?back').then(function(){document.documentElement.dataset.last='ok';},
            function(){document.documentElement.dataset.last='blocked';});
        });
        </script>
        """
    }

    private static func adsFrames(port: UInt16) -> String {
        cleanPage() + """
        <script>
        var done=0;
        window.addEventListener('message', function(e){
          if(e.data==='ads:done') document.documentElement.dataset.framesDone=++done;
        });
        </script>
        """ + (0..<2).map { _ in "<iframe src='http://127.0.0.1:\(port)/ads'></iframe>" }.joined()
    }

    private static func adsPage() -> String {
        """
        <!doctype html><html><body><script>
        window.addEventListener('load', function(){
          var count=0;
          var timer=setInterval(function(){
            for(var i=0;i<4 && count<30;i++,count++) {
              var ad=document.createElement('div'); ad.className='rain-ad'; ad.textContent='ad'; document.body.appendChild(ad);
            }
            if(count===30) {
              clearInterval(timer);
              var check=setInterval(function(){
                var ads=document.querySelectorAll('.rain-ad');
                if(ads.length===30 && Array.prototype.every.call(ads,function(ad){return getComputedStyle(ad).display==='none';})) {
                  clearInterval(check); parent.postMessage('ads:done','*');
                }
              },100);
            }
          },100);
        });
        </script></body></html>
        """
    }

    private static func documentKey(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }
}

@MainActor
private final class SimulatedWebView: WKWebView {
    var documents: [String: Data] = [:]
    private var simulating = false

    override func load(_ request: URLRequest) -> WKNavigation? {
        guard !simulating, let url = request.url, let data = documents[Self.key(url)] else {
            return super.load(request)
        }
        simulating = true
        defer { simulating = false }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        ) else {
            return super.load(request)
        }
        return loadSimulatedRequest(request, response: response, responseData: data)
    }

    override func reload() -> WKNavigation? {
        guard let url = self.url, documents[Self.key(url)] != nil else { return super.reload() }
        return load(URLRequest(url: url))
    }

    private static func key(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }
}

/// Loopback fixture. Responses are written with `withCString`.
private final class FixtureServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var documentHTML: String
    private var pages: [String: String] = [:]
    private var onceBodies: [String: String] = [:]
    private var counts: [String: Int] = [:]
    private var targets: [String: Int] = [:]
    private var heldPaths: Set<String> = []
    private var heldBodies: Set<String> = []
    private var sentHeaders: Set<String> = []
    private var stopped = false

    func setPages(documentHTML: String, pages: [String: String] = [:]) {
        lock.lock()
        self.documentHTML = documentHTML
        self.pages = pages
        lock.unlock()
    }

    init(documentHTML: String) throws {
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
        port = UInt16(bigEndian: boundAddress.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    func hold(_ path: String) {
        lock.lock()
        heldPaths.insert(path)
        lock.unlock()
    }

    func holdBody(_ path: String) {
        lock.lock(); heldBodies.insert(path); lock.unlock()
    }

    func headersSent(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sentHeaders.contains(path)
    }

    func releaseHold(_ path: String) {
        lock.lock()
        heldPaths.remove(path)
        heldBodies.remove(path)
        lock.unlock()
    }

    func respondOnce(_ path: String, body: String) {
        lock.lock()
        onceBodies[path] = body
        lock.unlock()
    }

    func count(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[path] ?? 0
    }

    func targetCount(_ target: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return targets[target] ?? 0
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        if already { return }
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
        let target = requestTarget(request)
        lock.lock()
        counts[path, default: 0] += 1
        targets[target, default: 0] += 1
        let html = documentHTML
        let extra = pages
        let once = onceBodies.removeValue(forKey: path)
        lock.unlock()
        let type = once != nil ? "text/plain" : (path.hasSuffix(".js") ? "application/javascript" : "text/html")
        let body = once ?? (path.hasSuffix(".js") ? "/*\(path)*/" : (extra[path] ?? html))
        var paused = false
        lock.lock()
        paused = heldPaths.contains(path)
        lock.unlock()
        if paused {
            while true {
                lock.lock()
                let keep = heldPaths.contains(path) && !stopped
                lock.unlock()
                if !keep { break }
                usleep(20_000)
            }
            lock.lock()
            let done = stopped
            lock.unlock()
            if done {
                close(client)
                return
            }
        }
        lock.lock()
        let bodyHeld = heldBodies.contains(path)
        lock.unlock()
        if bodyHeld {
            send(client, "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")
            lock.lock(); sentHeaders.insert(path); lock.unlock()
            while true {
                lock.lock()
                let keep = heldBodies.contains(path) && !stopped
                let done = stopped
                lock.unlock()
                if done { close(client); return }
                if !keep { break }
                usleep(20_000)
            }
            send(client, body)
            close(client)
            return
        }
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

    private func requestTarget(_ request: String) -> String {
        guard let line = request.split(separator: "\r\n", maxSplits: 1).first else { return "/" }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        let raw = String(parts[1])
        return raw.isEmpty ? "/" : raw
    }

    private func requestPath(_ request: String) -> String {
        let raw = requestTarget(request)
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

/// Holds the private workspace epoch so a test session uses that same context.
private final class PrivateEpochBox {
    var context: BrowsingContext?
}

/// Pauses request-engine replies until the test has moved on to the next document.
private final class QueryHold: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var seen = 0

    var arrived: Int {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            seen += 1
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func resumeAll() {
        lock.lock()
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
    }
}
