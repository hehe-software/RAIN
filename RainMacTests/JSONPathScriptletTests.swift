// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import JavaScriptCore
import XCTest
@testable import RainMac

/// Runs the engine's injected script for the JSONPath scriptlets inside
/// JavaScriptCore against fixture objects.
final class JSONPathScriptletTests: XCTestCase {
    private static let host = "https://example.com/watch"

    private static let inboundRules = """
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, [?.attestationRequest][?.context.client.userAgent*="channel"].context.client[?.clientName=="WEB"]+={"clientScreen":"CHANNEL"})
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, [?.attestationRequest][?.context.client.userAgent*="instream"].playbackContext[?.contentPlaybackContext]+={"adPlaybackContext":{"adType":"AD_TYPE_INSTREAM"}})
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, [?.attestationRequest][?.context.client.userAgent=/adunit|channel|lactmilli|instream|inline/].playbackContext.contentPlaybackContext.referer=repl({"regex":"(?:#reloadxhr)?$"\\,"replacement":"#reloadxhr"}))
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, [?.attestationRequest][?.context.client.userAgent=/channel|lactmilli|instream/].playbackContext.contentPlaybackContext.lactMilliseconds="${now}")
    """

    private static let fetchRules = """
    example.com##+js(json-edit-fetch-response, ..itemSectionRenderer.contents.*[?.adSlotRenderer], propsToMatch, /get_watch)
    """

    private static let parseRules = """
    example.com##+js(json-edit, ..node[?.__typename=="MarketplaceFeedAdStory"])
    example.com##+js(json-edit, ..nodes.*[?.sponsored_data])
    """

    /// Queries the parser must refuse rather than misapply.
    private static let refusedRules = """
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, [?.a].b=call(["x"]))
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, [?.a.b=)
    example.com##+js(trusted-edit-inbound-object, JSON.stringify, 0, .a.b=notjson)
    example.com##+js(edit-inbound-object, JSON.stringify, 0, [?.a].b="assigned-by-untrusted")
    """

    private func injectedScript(for rules: String) throws -> String {
        let entry = try XCTUnwrap(FilterListCatalogLoader.bundled().lists.first { $0.id == "ubo-filters" })
        let engine = try XCTUnwrap(AdblockEngine(lists: [.init(entry: entry, text: rules)]))
        XCTAssertTrue(engine.useResources(json: try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())))
        let script = try XCTUnwrap(engine.cosmeticResources(for: URL(string: Self.host)!)).injectedScript
        XCTAssertFalse(script.isEmpty, "engine dropped the rules: scriptlet missing from resources.json")
        return script
    }

    private func makeContext() throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        var errors: [String] = []
        context.exceptionHandler = { _, exception in errors.append(exception?.toString() ?? "?") }
        context.evaluateScript("""
        var window = this; var document = {};
        function Response(body, init) {
          this._body = body; this.status = (init && init.status) || 200; this.statusText = (init && init.statusText) || 'OK'; this.headers = (init && init.headers) || {};
        }
        Response.prototype.clone = function() { return new Response(this._body, this); };
        Response.prototype.text = function() { return Promise.resolve(this._body); };
        Response.prototype.json = function() { var b = this._body; return Promise.resolve().then(function() { return JSON.parse(b); }); };
        var __fetchBodies = {};
        window.fetch = function(input) { var url = typeof input === 'string' ? input : input.url; return Promise.resolve(new Response(__fetchBodies[url] || '{}')); };
        """)
        XCTAssertTrue(errors.isEmpty, errors.joined(separator: "\n"))
        return context
    }

    private func run(_ context: JSContext, _ script: String, file: StaticString = #filePath, line: UInt = #line) -> JSValue? {
        var errors: [String] = []
        context.exceptionHandler = { _, exception in errors.append(exception?.toString() ?? "?") }
        let value = context.evaluateScript(script)
        XCTAssertTrue(errors.isEmpty, "JS error: \(errors.joined(separator: "\n"))", file: file, line: line)
        return value
    }

    /// Regression (2026-11-12): several `set` rules share a root (the video site's first-load
    /// player data: adPlacements, playerAds, adSlots). Each trap replaced the previous one,
    /// so only the last rule held and the first load kept its ad placements.
    func testSetConstantRulesSharingARootAllApply() throws {
        let context = try makeContext()
        _ = run(context, try injectedScript(for: """
        example.com##+js(set, ytInitialPlayerResponse.adPlacements, undefined)
        example.com##+js(set, ytInitialPlayerResponse.playerAds, undefined)
        example.com##+js(set, ytInitialPlayerResponse.adSlots, undefined)
        """))
        let before = run(context, "typeof ytInitialPlayerResponse")?.toString()
        XCTAssertEqual(before, "undefined", "the page must see no object before it sets one")
        let first = run(context, """
        var ytInitialPlayerResponse = {adPlacements: [1], playerAds: [2], adSlots: [3], videoDetails: {id: 'v'}};
        JSON.stringify(ytInitialPlayerResponse)
        """)?.toString()
        XCTAssertEqual(first, #"{"videoDetails":{"id":"v"}}"#)
        let again = run(context, """
        ytInitialPlayerResponse = {adPlacements: [4], videoDetails: {id: 'w'}};
        var kept = JSON.stringify(ytInitialPlayerResponse);
        ytInitialPlayerResponse = null;
        kept + '|' + String(ytInitialPlayerResponse)
        """)?.toString()
        XCTAssertEqual(again, #"{"videoDetails":{"id":"w"}}|null"#)
    }

    func testTrustedEditInboundObjectTypesNowAsString() throws {
        // The identical trusted fixture must be dropped without catalog trust.
        let customURL = try XCTUnwrap(URL(string: "https://example.net/custom.txt"))
        let custom = FilterListEntry(
            id: FilterListPreferences.customID(for: customURL), title: "Custom",
            url: customURL, defaultEnabled: true, level: .standard, updateHours: 24
        )
        let untrusted = try XCTUnwrap(AdblockEngine(lists: [.init(entry: custom, text: Self.inboundRules)]))
        XCTAssertTrue(untrusted.useResources(json: try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())))
        XCTAssertTrue(try XCTUnwrap(untrusted.cosmeticResources(for: URL(string: Self.host)!)).injectedScript.isEmpty)

        let context = try makeContext()
        _ = run(context, try injectedScript(for: Self.inboundRules))
        _ = run(context, try injectedScript(for: Self.fetchRules))
        _ = run(context, try injectedScript(for: Self.parseRules))
        _ = run(context, try injectedScript(for: Self.refusedRules))

        let channel = run(context, """
        var req = {attestationRequest: {}, context: {client: {clientName: 'WEB', userAgent: 'Mozilla channel'}},
                   playbackContext: {contentPlaybackContext: {referer: 'https://example.com/', lactMilliseconds: '1234'}}};
        var before = Date.now(); JSON.stringify(req);
        JSON.stringify({clientScreen: req.context.client.clientScreen, referer: req.playbackContext.contentPlaybackContext.referer,
                        lactIsNow: typeof req.playbackContext.contentPlaybackContext.lactMilliseconds === 'string' && parseInt(req.playbackContext.contentPlaybackContext.lactMilliseconds, 10) >= before,
                        adCtx: req.playbackContext.adPlaybackContext || null})
        """)?.toString()
        XCTAssertEqual(channel, #"{"clientScreen":"CHANNEL","referer":"https://example.com/#reloadxhr","lactIsNow":true,"adCtx":null}"#)

        let instream = run(context, """
        var r2 = {attestationRequest: {}, context: {client: {clientName: 'WEB', userAgent: 'instream player'}},
                  playbackContext: {contentPlaybackContext: {referer: 'https://example.com/watch?v=1'}}};
        JSON.stringify(r2); JSON.stringify(r2);
        JSON.stringify({adType: r2.playbackContext.adPlaybackContext.adType, referer: r2.playbackContext.contentPlaybackContext.referer, screen: r2.context.client.clientScreen || null})
        """)?.toString()
        XCTAssertEqual(instream, #"{"adType":"AD_TYPE_INSTREAM","referer":"https://example.com/watch?v=1#reloadxhr","screen":null}"#)

        let untouched = run(context, """
        var r3 = {context: {client: {clientName: 'WEB', userAgent: 'channel'}}, playbackContext: {contentPlaybackContext: {referer: 'x'}}};
        var r4 = {attestationRequest: {}, context: {client: {clientName: 'ANDROID', userAgent: 'channel'}}, playbackContext: {contentPlaybackContext: {referer: 'y'}}};
        JSON.stringify(r3); JSON.stringify(r4);
        JSON.stringify([r3.playbackContext.contentPlaybackContext.referer, r3.context.client.clientScreen || null, r4.context.client.clientScreen || null, r4.playbackContext.contentPlaybackContext.referer, JSON.stringify('plain'), JSON.stringify(42)])
        """)?.toString()
        XCTAssertEqual(untouched, #"["x",null,null,"y#reloadxhr","\"plain\"","42"]"#)

        let body = #"{"contents":{"itemSectionRenderer":{"contents":[{"adSlotRenderer":{"id":1}},{"itemRenderer":{"id":2}},{"adSlotRenderer":{"id":3}}]}}}"#
        _ = run(context, """
        __fetchBodies['https://example.com/get_watch?prettyPrint=false'] = \(body.debugDescription);
        __fetchBodies['https://example.org/browse'] = \(body.debugDescription);
        var out = {};
        fetch('https://example.com/get_watch?prettyPrint=false').then(function(r) { return r.json(); }).then(function(j) { out.watch = j.contents.itemSectionRenderer.contents.map(function(c) { return Object.keys(c)[0]; }); });
        fetch('https://example.org/browse').then(function(r) { return r.json(); }).then(function(j) { out.browse = j.contents.itemSectionRenderer.contents.length; });
        """)
        let result = run(context, "JSON.stringify([out.watch, out.browse])")?.toString()
        XCTAssertEqual(result, #"[["itemRenderer"],3]"#)

        let parsed = run(context, """
        var feed = JSON.parse('{"edges":[{"node":{"__typename":"MarketplaceFeedAdStory","id":1}},{"node":{"__typename":"Story","id":2}}],"nodes":[{"sponsored_data":{}},{"id":3}]}');
        JSON.stringify(feed)
        """)?.toString()
        XCTAssertEqual(parsed, #"{"edges":[{},{"node":{"__typename":"Story","id":2}}],"nodes":[{"id":3}]}"#)

        let refused = run(context, """
        var o = {a: true, b: 'keep'}; JSON.stringify(o); JSON.stringify(o)
        """)?.toString()
        XCTAssertEqual(refused, #"{"a":true,"b":"keep"}"#)
    }
}
