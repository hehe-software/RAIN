// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if DEBUG
import Foundation

enum AdblockSmokeTest {
    static func run() -> String {
        var lines = ["adblock smoke", "version: \(ContentBlockerConverter.engineVersion)"]
        let list = "||ads.example^\n##.banner"

        if let converted = ContentBlockerConverter.convert(listText: list), converted.ruleCount >= 2 {
            lines.append("convert: ok (\(converted.ruleCount) rules)")
        } else {
            lines.append("convert: FAIL")
        }

        guard let engine = AdblockEngine(rules: list) else {
            lines.append("shouldBlock: FAIL")
            lines.append("cosmetic: FAIL")
            lines.append("serialize: FAIL")
            return lines.joined(separator: "\n")
        }

        let adURL = URL(string: "https://ads.example/x.js")!
        let pageURL = URL(string: "https://site.example/")!
        let blocked = engine.shouldBlock(url: adURL, sourceURL: pageURL, type: .script)
        lines.append(blocked ? "shouldBlock: ok" : "shouldBlock: FAIL")

        let cosmetics = engine.cosmeticResources(for: pageURL)
        let hideHit = cosmetics?.hideSelectors.contains(".banner") == true
        let classHit = engine.hiddenClassIdSelectors(
            classes: ["banner"],
            ids: [],
            exceptions: cosmetics?.exceptions ?? []
        ).contains(".banner")
        lines.append((hideHit || classHit) ? "cosmetic: ok" : "cosmetic: FAIL")

        if let data = engine.serialized(),
           let restored = AdblockEngine(serialized: data),
           restored.shouldBlock(url: adURL, sourceURL: pageURL, type: .script) == blocked {
            lines.append("serialize: ok")
        } else {
            lines.append("serialize: FAIL")
        }

        let scriptletList = "example.com##+js(set-constant, adConfig.enabled, false)\nexample.com##.promo:has-text(Sponsored)"
        if let scriptletEngine = AdblockEngine(rules: scriptletList) {
            if let resources = AdblockResources.currentJSON() {
                _ = scriptletEngine.useResources(json: resources)
            }
            let cosmetics = scriptletEngine.cosmeticResources(for: URL(string: "https://example.com/")!)
            let injected = cosmetics?.injectedScript.contains("adConfig.enabled") == true
            let procedural = cosmetics?.proceduralActions.contains(where: { $0.contains("has-text") }) == true
                || cosmetics?.hideSelectors.contains(where: { $0.contains("has-text") }) == true
            lines.append(injected ? "scriptlet: ok" : "scriptlet: FAIL")
            lines.append(procedural ? "procedural: ok" : "procedural: FAIL")
        } else {
            lines.append("scriptlet: FAIL")
            lines.append("procedural: FAIL")
        }

        return lines.joined(separator: "\n")
    }
}
#endif
