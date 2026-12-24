// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

nonisolated struct CosmeticArgs: Codable, Sendable {
    var hideFirstPartyContent: Bool
    var genericHide: Bool
    var firstSelectorsPollingDelayMs: Int?
    var switchToSelectorsPollingThreshold: Int?
    var fetchNewClassIdRulesThrottlingMs: Int?
    var standardSelectors: [String]
    var aggressiveSelectors: [String]
}

nonisolated struct FarblingMime: Codable, Sendable {
    var suffixes: String
    var type: String
    var description: String
}

nonisolated struct FarblingPlugin: Codable, Sendable {
    var name: String
    var filename: String
    var description: String
    var mimeTypes: [FarblingMime]
}

nonisolated struct FarblingArgs: Codable, Sendable {
    var fudgeFactor: Double
    var fakePluginData: [FarblingPlugin]
    var fakeVoiceName: String
    var randomVoiceIndexScale: Double
    var randomHardwareIndexScale: Double
    var seed: UInt32
}

nonisolated enum FarblingSession {
    static let sessionSeed: UInt32 = UInt32.random(in: 1...UInt32.max)

    static func args(for host: String) -> FarblingArgs {
        var rng = SplitMix32(state: mix(sessionSeed, host))
        let fudge = 0.99 + rng.unit() * 0.01
        let pluginRoll = rng.unit()
        var plugins: [FarblingPlugin] = []
        if pluginRoll > 0.4 {
            plugins.append(
                FarblingPlugin(
                    name: "Chromium PDF Viewer",
                    filename: "internal-pdf-viewer",
                    description: "Portable Document Format",
                    mimeTypes: [
                        FarblingMime(suffixes: "pdf", type: "application/pdf", description: "Portable Document Format"),
                    ]
                )
            )
        }
        return FarblingArgs(
            fudgeFactor: fudge,
            fakePluginData: plugins,
            fakeVoiceName: "farbled-voice-\(rng.next() % 1000)",
            randomVoiceIndexScale: rng.unit(),
            randomHardwareIndexScale: rng.unit(),
            seed: mix(sessionSeed, host)
        )
    }

    private static func mix(_ seed: UInt32, _ host: String) -> UInt32 {
        var hash = seed == 0 ? 1 : seed
        for byte in host.utf8 {
            hash = hash &* 16_777_619
            hash ^= UInt32(byte)
        }
        return hash == 0 ? 1 : hash
    }
}

nonisolated private struct SplitMix32 {
    var state: UInt32

    mutating func next() -> UInt32 {
        state &+= 0x9E37_79B9
        var z = state
        z = (z ^ (z >> 16)) &* 0x21F0_AAAD
        z = (z ^ (z >> 15)) &* 0x735A_2D97
        return z ^ (z >> 15)
    }

    mutating func unit() -> Double {
        Double(next()) / Double(UInt32.max)
    }
}

nonisolated struct CosmeticPayload: Codable, Sendable {
    var hideSelectors: [String]
    var proceduralActions: [String]
    var injectedScript: String
    var scriptletCount: Int
    var injectedBytes: Int
    var genericHide: Bool
    var standardSelectors: [String]
    var aggressiveSelectors: [String]
    var args: CosmeticArgs
    var exceptions: [String]
    var fingerprinting: String
    var cookies: String
    var farbling: FarblingArgs?

    static let empty = CosmeticPayload(
        hideSelectors: [],
        proceduralActions: [],
        injectedScript: "",
        scriptletCount: 0,
        injectedBytes: 0,
        genericHide: true,
        standardSelectors: [],
        aggressiveSelectors: [],
        args: CosmeticArgs(
            hideFirstPartyContent: true,
            genericHide: true,
            firstSelectorsPollingDelayMs: nil,
            switchToSelectorsPollingThreshold: nil,
            fetchNewClassIdRulesThrottlingMs: nil,
            standardSelectors: [],
            aggressiveSelectors: []
        ),
        exceptions: [],
        fingerprinting: SiteShieldSettings.Fingerprinting.off.rawValue,
        cookies: SiteShieldSettings.CookieMode.thirdParty.rawValue,
        farbling: nil
    )

    static func build(
        for url: URL,
        engine: AdblockEngine?,
        hideFirstPartyContent: Bool = false
    ) -> CosmeticPayload {
        buildIfAvailable(for: url, engine: engine, hideFirstPartyContent: hideFirstPartyContent) ?? .empty
    }

    /// A successful query may legitimately have no selectors. A failed query must
    /// remain distinguishable so one-shot document callers never cache it as done.
    static func buildIfAvailable(
        for url: URL,
        engine: AdblockEngine?,
        hideFirstPartyContent: Bool = false
    ) -> CosmeticPayload? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let engine, let resources = engine.cosmeticResources(for: url) else {
            return nil
        }
        let hide = resources.hideSelectors
        let standard: [String]
        let aggressive: [String]
        if hideFirstPartyContent {
            standard = []
            aggressive = hide
        } else {
            standard = hide
            aggressive = []
        }
        return CosmeticPayload(
            hideSelectors: hide,
            proceduralActions: resources.proceduralActions,
            injectedScript: resources.injectedScript,
            scriptletCount: scriptletCount(in: resources.injectedScript),
            injectedBytes: resources.injectedScript.utf8.count,
            genericHide: resources.genericHide,
            standardSelectors: standard,
            aggressiveSelectors: aggressive,
            args: CosmeticArgs(
                hideFirstPartyContent: hideFirstPartyContent,
                genericHide: resources.genericHide,
                firstSelectorsPollingDelayMs: nil,
                switchToSelectorsPollingThreshold: 1000,
                fetchNewClassIdRulesThrottlingMs: 200,
                standardSelectors: standard,
                aggressiveSelectors: aggressive
            ),
            exceptions: resources.exceptions,
            fingerprinting: SiteShieldSettings.Fingerprinting.off.rawValue,
            cookies: SiteShieldSettings.CookieMode.thirdParty.rawValue,
            farbling: nil
        )
    }

    func jsonObject() -> Any {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return [String: Any]()
        }
        return object
    }

    /// Subframes ask for selectors. They do not receive fingerprinting, cookie, or farbling settings.
    func forFrame(isMainFrame: Bool) -> CosmeticPayload {
        guard !isMainFrame else { return self }
        var copy = self
        copy.fingerprinting = SiteShieldSettings.Fingerprinting.off.rawValue
        copy.cookies = SiteShieldSettings.CookieMode.thirdParty.rawValue
        copy.farbling = nil
        return copy
    }

    func jsonLiteral(host: String, recordsDiagnostics: Bool = true) -> String {
        var payload = self
        payload.injectedScript = ""
        guard var data = Self.encodeJSON(payload) else { return "null" }
        if data.count > 512 * 1024, payload.hideSelectors.count > 4000 {
            payload.hideSelectors = Array(payload.hideSelectors.prefix(4000))
            if payload.args.hideFirstPartyContent {
                payload.aggressiveSelectors = Array(payload.aggressiveSelectors.prefix(4000))
                payload.args.aggressiveSelectors = payload.aggressiveSelectors
            } else {
                payload.standardSelectors = Array(payload.standardSelectors.prefix(4000))
                payload.args.standardSelectors = payload.standardSelectors
            }
            if let line = ShieldLogDecision(isPrivate: !recordsDiagnostics).line("cosmetic payload truncated for \(host)") {
                FilterLog.log("browser-filters", line)
            }
            if let truncated = Self.encodeJSON(payload) {
                data = truncated
            }
        }
        return String(data: data, encoding: .utf8) ?? "null"
    }

    private static func encodeJSON(_ payload: CosmeticPayload) -> Data? {
        try? JSONEncoder().encode(payload)
    }

    private static func scriptletCount(in injectedScript: String) -> Int {
        var count = 0
        injectedScript.split(separator: "\n", omittingEmptySubsequences: false).forEach { line in
            if line.range(of: #"^\s*//\s*name:\s*\S"#, options: .regularExpression) != nil {
                count += 1
            }
        }
        return count
    }
}
