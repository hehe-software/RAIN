// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

@MainActor
final class ShieldsBridgeTests: XCTestCase {
    func testOutOfRangeDeltasAreDroppedAndAdditionSaturates() async {
        XCTAssertNil(ShieldArithmetic.acceptedDelta(0))
        XCTAssertNil(ShieldArithmetic.acceptedDelta(-1))
        XCTAssertNil(ShieldArithmetic.acceptedDelta(1 << 62))
        XCTAssertEqual(ShieldArithmetic.acceptedDelta(3), 3)
        XCTAssertEqual(ShieldArithmetic.saturatingAdd(Int.max - 1, 10), Int.max)
        XCTAssertEqual(ShieldArithmetic.saturatingAdd(4, 5), 9)
        XCTAssertEqual(BrowserRuntime.pageBlockTotal(requests: Int.max, cosmetics: 3), Int.max)
        XCTAssertEqual(BrowserRuntime.pageBlockTotal(requests: 2, cosmetics: 1), 3)

        // Attribution seam: the hook fires only on accepted increments, so any
        // increment attributed to this test means a rejected delta leaked through.
        let probe = ObjectIdentifier(self)
        var acceptedFromThisTest = 0
        BrowserStats.onIncrementForTesting = { contributor in
            if contributor == probe { acceptedFromThisTest += 1 }
        }
        defer { BrowserStats.onIncrementForTesting = nil }
        BrowserStats.add(1 << 62, from: self)
        BrowserStats.add(0, from: self)
        XCTAssertEqual(acceptedFromThisTest, 0)
    
        stepRegistryPreservesOwnersAndAllowancesAcrossEvictionAndTermination()
        stepFormSubmissionIsNotAFragmentNavigation()
        stepClassIdSelectorRepliesAreCapped()
        stepInputBoundsAndUnavailableResultsStayOutOfTheCache()
        await stepFloodOfRequestsStaysWithinCapsAndDoesNotBlockTheMainThread()
}

    private func stepRegistryPreservesOwnersAndAllowancesAcrossEvictionAndTermination() {
        let cap = DocumentRegistry.mainCap
        DocumentRegistry.mainCap = 1
        defer { DocumentRegistry.mainCap = cap }
        var registry = DocumentRegistry()
        let url = URL(string: "https://example.org/")!
        func record(_ pair: (epoch: UInt, documentID: UInt), owner: UInt?, spent: SpentAllowance) -> DocumentRecord {
            DocumentRecord(documentID: pair.documentID, epoch: pair.epoch,
                           ownerID: owner ?? pair.documentID, isMainFrame: owner == nil,
                           url: url, shields: .defaults(for: "example.org"), spent: spent)
        }
        let a = registry.mint()
        let spent = registry.allowance(for: a.documentID)
        let main = record(a, owner: nil, spent: spent)
        registry.adopt(main: main)
        let c = registry.mint()
        let child = record(c, owner: a.documentID, spent: spent)
        registry.add(child: child)
        XCTAssertTrue(registry.main(of: child) === main)
        XCTAssertEqual(main.childIDs, [c.documentID])
        var persistedQueries = 0
        for i in 0..<600 {
            persistedQueries += main.recordBlockedQuery(URL(string: "https://example.org/denied?\(i)")!, persists: true)
        }
        XCTAssertEqual(main.recordBlockedQuery(URL(string: "https://example.org/denied?0")!, persists: true), 0)
        XCTAssertEqual(main.blockedQueryCount, DocumentRecord.persistedQueryCap)
        XCTAssertEqual(persistedQueries, DocumentRecord.persistedQueryCap)
        XCTAssertEqual(main.recordCosmeticHits(1_990, persists: true), 1_990)
        XCTAssertEqual(main.recordCosmeticHits(100, persists: true), 10)
        XCTAssertEqual(main.cosmeticHits, 2_090)
        let b = registry.mint()
        registry.adopt(main: record(b, owner: nil, spent: registry.allowance(for: b.documentID)))
        XCTAssertNil(registry.record(a.documentID))
        XCTAssertNil(registry.record(c.documentID))
        XCTAssertTrue(registry.allowance(for: a.documentID) === spent)
        registry.removeRecords() // web-content termination keeps the issuance ledger
        XCTAssertTrue(registry.wasIssued(a.documentID))
        XCTAssertFalse(registry.wasIssued(0))
        let next = registry.mint()
        XCTAssertGreaterThan(next.documentID, b.documentID)
        let recreated = record(a, owner: nil, spent: registry.allowance(for: a.documentID))
        registry.adopt(main: recreated)
        XCTAssertTrue(recreated.spent === spent)
        XCTAssertEqual(recreated.spent.queries, 500)
        XCTAssertEqual(recreated.spent.cosmetic, 2_000)
        XCTAssertEqual(recreated.recordBlockedQuery(url, persists: true), 0)
        XCTAssertEqual(recreated.blockedQueryCount, 1, "recreation restarts page counts without a fresh allowance")
        XCTAssertEqual(recreated.recordCosmeticHits(100, persists: true), 0)
        XCTAssertEqual(recreated.cosmeticHits, 100)
        let privatePair = registry.mint()
        let privateMain = record(privatePair, owner: nil, spent: registry.allowance(for: privatePair.documentID))
        XCTAssertEqual(privateMain.recordBlockedQuery(url, persists: false), 0)
        XCTAssertEqual(privateMain.recordCosmeticHits(100, persists: false), 0)
        XCTAssertEqual(privateMain.spent.queries, 0)
        XCTAssertEqual(privateMain.spent.cosmetic, 0)
    }

    private func stepFormSubmissionIsNotAFragmentNavigation() {
        
        XCTAssertFalse(DocumentNavigation.isFragmentEligible(.formSubmitted, method: "POST"))
        XCTAssertFalse(DocumentNavigation.isFragmentEligible(.formResubmitted, method: "POST"))
        XCTAssertFalse(DocumentNavigation.isFragmentEligible(.reload, method: "GET"))
        XCTAssertFalse(DocumentNavigation.isFragmentEligible(.other, method: "POST"))
        XCTAssertTrue(DocumentNavigation.isFragmentEligible(.other, method: "GET"))
        XCTAssertTrue(DocumentNavigation.isFragmentEligible(.linkActivated, method: nil))
        XCTAssertTrue(DocumentNavigation.isFragmentEligible(.backForward, method: "GET"))
    }

    private func stepClassIdSelectorRepliesAreCapped() {
        
        var selectors = Array(repeating: ".rain-ad", count: 300)
        selectors[0] = String(repeating: "x", count: 800)
        let capped = ShieldInput.boundSelectors(selectors)
        XCTAssertEqual(capped.count, ShieldInput.maxItems)
        XCTAssertEqual(capped[0].count, ShieldInput.maxSelectorLength)
    }



    func testSubframeReplyOmitsFingerprintingCookiesAndFarbling() {
        var payload = CosmeticPayload.empty
        payload.fingerprinting = SiteShieldSettings.Fingerprinting.standard.rawValue
        payload.cookies = SiteShieldSettings.CookieMode.all.rawValue
        payload.farbling = FarblingSession.args(for: "127.0.0.1")
        let subframe = payload.forFrame(isMainFrame: false)
        XCTAssertEqual(subframe.fingerprinting, SiteShieldSettings.Fingerprinting.off.rawValue)
        XCTAssertEqual(subframe.cookies, SiteShieldSettings.CookieMode.thirdParty.rawValue)
        XCTAssertNil(subframe.farbling)
        let main = payload.forFrame(isMainFrame: true)
        XCTAssertEqual(main.fingerprinting, SiteShieldSettings.Fingerprinting.standard.rawValue)
        XCTAssertNotNil(main.farbling)
    }

    private func stepInputBoundsAndUnavailableResultsStayOutOfTheCache() {
        
        var values = Array(repeating: "selector", count: 500)
        values[0] = String(repeating: "a", count: 400)
        let bounded = ShieldInput.bound(values)
        XCTAssertEqual(bounded.count, ShieldInput.maxItems)
        XCTAssertEqual(bounded[0].count, ShieldInput.maxItemLength)

        let gate = ShieldQueryGate()
        gate.store(.empty, for: "unavailable", available: false)
        XCTAssertNil(gate.cached("unavailable"))
        for index in 0..<1_000 {
            gate.store(.empty, for: "key-\(index)", available: true)
        }
        XCTAssertLessThanOrEqual(gate.cacheCount, ShieldInput.cacheCapacity)
    }

    private func stepFloodOfRequestsStaysWithinCapsAndDoesNotBlockTheMainThread() async {
        
        let gate = ShieldQueryGate()
        var accepted = 0
        for _ in 0..<1_000 {
            if gate.tryBegin() { accepted += 1 }
        }
        XCTAssertEqual(accepted, ShieldInput.maxOutstanding)
        XCTAssertLessThan(accepted, 1_000)

        let started = Date()
        Task { @MainActor in
            _ = await ShieldQueryGate.offMain {
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        let ping = expectation(description: "main actor stayed free")
        Task { @MainActor in
            ping.fulfill()
        }
        await fulfillment(of: [ping], timeout: 0.15)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.15)
    }
}
