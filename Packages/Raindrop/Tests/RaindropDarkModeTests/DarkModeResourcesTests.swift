// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation
import XCTest
import WebKit
@testable import RaindropDarkMode

@MainActor
final class DarkModeResourcesTests: XCTestCase {
    func testBundledEngineAndFixes() throws {
        let bundle = DarkModeScripts.resourceBundle
        let names = ["color", "theme", "modify", "variables", "image", "inline", "css", "shadow", "manager", "fixes"]
        var parts = [DarkModeScripts.engineMarker]
        for name in names {
            let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "js", subdirectory: "engine"))
            parts.append(try String(contentsOf: url, encoding: .utf8))
        }
        let rainURL = try XCTUnwrap(bundle.url(forResource: "rain-dark", withExtension: "js"))
        let rain = try String(contentsOf: rainURL, encoding: .utf8)
        parts.append(rain)
        let source = DarkModeScripts.engineSource
        XCTAssertEqual(SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined(),
                       "8f1044fd2ae236e88b13f9bbe3560f4e823a00b0354002f041d4e49aae258e3f")
        XCTAssertFalse(source.isEmpty)
        XCTAssertTrue(source.hasPrefix(DarkModeScripts.engineMarker))
        XCTAssertEqual(source, parts.joined(separator: "\n;\n"))
        XCTAssertTrue(source.hasSuffix(rain))
        XCTAssertFalse(source.lowercased().contains("nocturne"))
        let config = sampleConfig()
        let configSource = DarkModeScripts.configSource(config, shieldMarker: "/* rain-shield-script */")
        // The Mac deliberately puts these markers on separate scripts.
        XCTAssertTrue(configSource.hasPrefix("/* rain-shield-script */" + DarkModeScripts.configMarker))
        let fixesURL = try XCTUnwrap(bundle.url(forResource: "dark-fixes", withExtension: "json"))
        let data = try Data(contentsOf: fixesURL)
        XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                       "3b9c19fd59aff3a178aebda66c88fc3b54d95dde35219b84f2cb12e033fa3fb5")
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(text.lowercased().contains("nocturne"))
        XCTAssertEqual(text.split(separator: "\n", omittingEmptySubsequences: true).count, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 2)
        XCTAssertEqual(json["updated"] as? String, "2026-06-25")
        XCTAssertEqual((json["fixes"] as? [String: Any])?.count, 4722)
    }

    func testPreloadedFixLookupSpeed() async {
        DarkModeFixes.preload()
        let fixes = await DarkModeFixes.load()
        XCTAssertNotNil(fixes.match(host: "01net.com"))
        let hosts = ["google.com", "WWW.EXAMPLE.COM.", "news.ycombinator.com", "github.com", "en.wikipedia.org",
                     "deep.news.bbc.co.uk", "unknown.invalid", "www.youtube.com", "a.specific.wild.net", ""]
        let start = ContinuousClock.now
        for i in 0..<1000 { _ = fixes.match(host: hosts[i % hosts.count]) }
        let elapsed = start.duration(to: .now)
        print("DarkModeFixes: 1000 mixed lookups took \(elapsed)")
        XCTAssertLessThan(elapsed, .milliseconds(50))
    }

    func testConfigSerializationMatchesMacDictionary() throws {
        let config = sampleConfig()
        let expectedJSON = #"""
        {
          "mode": "auto",
          "theme": {
            "id": "sepia",
            "name": "Sepia",
            "bg": "#27231B",
            "text": "#D8C7A3",
            "imageBrightness": 0.9,
            "grayscale": 0,
            "sepia": 0.4,
            "bold": false,
            "mode": "dark"
          },
          "themes": {
            "dark": {
              "id": "dark",
              "name": "Dark",
              "bg": "#1B1C1E",
              "text": "#DCDCDC",
              "imageBrightness": 0.9,
              "grayscale": 0,
              "sepia": 0,
              "bold": false,
              "mode": "dark"
            },
            "black": {
              "id": "black",
              "name": "Black",
              "bg": "#000000",
              "text": "#E6E6E6",
              "imageBrightness": 1,
              "grayscale": 0,
              "sepia": 0,
              "bold": false,
              "mode": "dark"
            },
            "gray": {
              "id": "gray",
              "name": "Gray",
              "bg": "#2B2B2E",
              "text": "#D0D0D0",
              "imageBrightness": 0.95,
              "grayscale": 0,
              "sepia": 0,
              "bold": false,
              "mode": "dark"
            },
            "sepia": {
              "id": "sepia",
              "name": "Sepia",
              "bg": "#27231B",
              "text": "#D8C7A3",
              "imageBrightness": 0.9,
              "grayscale": 0,
              "sepia": 0.4,
              "bold": false,
              "mode": "dark"
            },
            "paper": {
              "id": "paper",
              "name": "Paper",
              "bg": "#191D25",
              "text": "#C8CCD4",
              "imageBrightness": 0.95,
              "grayscale": 0,
              "sepia": 0,
              "bold": false,
              "mode": "dark"
            },
            "focus": {
              "id": "focus",
              "name": "Focus",
              "bg": "#14160F",
              "text": "#C6C8BC",
              "imageBrightness": 0.9,
              "grayscale": 0,
              "sepia": 0,
              "bold": false,
              "mode": "dark"
            }
          },
          "motion": false,
          "mainFix": {
            "css": "body { color: red; }",
            "nativeDark": {
              "selector": "[data-darkreader-scheme=dark]"
            },
            "enabled": true,
            "threshold": 0.25,
            "items": [
              1,
              "x",
              null
            ]
          },
          "handler": "rainDark_12345678",
          "document": "document-token"
        }
        """#
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(expectedJSON.utf8)) as? [String: Any])
        XCTAssertEqual(config.json as NSDictionary, expected as NSDictionary)
        let encoded = try JSONEncoder().encode(config)
        let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(actual.keys), Set(["mode", "theme", "themes", "motion", "mainFix", "handler", "document"]))
        XCTAssertEqual(actual as NSDictionary, expected as NSDictionary)
        let decoded = try JSONDecoder().decode(DarkModeConfig.self, from: encoded)
        let roundtrip = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? NSDictionary
        XCTAssertEqual(roundtrip, expected as NSDictionary)
        var noFix = config
        noFix.mainFix = nil
        let nullJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(noFix)) as? [String: Any])
        XCTAssertTrue(nullJSON["mainFix"] is NSNull)
        XCTAssertTrue(noFix.json["mainFix"] is NSNull)
        XCTAssertNil(try JSONDecoder().decode(DarkModeConfig.self, from: JSONEncoder().encode(noFix)).mainFix)
        // A site set to On survives both serializations; the default leaves the JSON as above.
        var on = config
        on.ignoreNative = true
        XCTAssertEqual(on.json["ignoreNative"] as? Bool, true)
        XCTAssertTrue(try JSONDecoder().decode(DarkModeConfig.self, from: JSONEncoder().encode(on)).ignoreNative)
        let source = DarkModeScripts.configSource(config, shieldMarker: "/* rain-shield-script */")
        let prefix = "/* rain-shield-script *//* rain-dark-config */\nwindow.__rainDark && window.__rainDark.start("
        XCTAssertTrue(source.hasPrefix(prefix))
        XCTAssertTrue(source.hasSuffix(");"))
        let embedded = String(source.dropFirst(prefix.count).dropLast(2))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(embedded.utf8)) as? NSDictionary, expected as NSDictionary)
        XCTAssertEqual(DarkModeScripts.handlerName(launchToken: "12345678-rest"), "rainDark_12345678")
        XCTAssertEqual(DarkModeScripts.handlerName(launchToken: "abc"), "rainDark_abc")
    }

    func testScriptInstallationReplacementAndRemovalPreserveOtherScripts() {
        let controller = WKUserContentController()
        let other = WKUserScript(source: "/* unrelated */", injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        controller.addUserScript(other)
        let handler = ReplyHandler()
        DarkModeScripts.installDark(on: controller, handler: handler, handlerName: "testDark")
        XCTAssertEqual(controller.userScripts.map(\.source), [DarkModeScripts.engineSource, other.source])
        XCTAssertEqual(controller.userScripts[0].injectionTime, .atDocumentStart)
        XCTAssertFalse(controller.userScripts[0].isForMainFrameOnly)
        let old = DarkModeScripts.configSource(sampleConfig(), shieldMarker: "/* shield */")
        DarkModeScripts.replaceDarkConfig(on: controller, source: old)
        let new = old + "\n/* replaced */"
        DarkModeScripts.replaceDarkConfig(on: controller, source: new)
        XCTAssertEqual(controller.userScripts.map(\.source), [DarkModeScripts.engineSource, other.source, new])
        DarkModeScripts.removeDark(on: controller, handlerName: "testDark")
        XCTAssertEqual(controller.userScripts.map(\.source), [other.source])
    }

    private func sampleConfig() -> DarkModeConfig {
        DarkModeConfig(mode: "auto", theme: WebsiteDarkTheme.all[3], motion: false,
                       mainFix: ["css": "body { color: red; }", "nativeDark": ["selector": "[data-darkreader-scheme=dark]"],
                                 "enabled": true, "threshold": 0.25, "items": [1, "x", NSNull()] as [Any]],
                       handler: "rainDark_12345678", document: "document-token")
    }
}

@MainActor
private final class ReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        replyHandler(nil, nil)
    }
}
