// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Shields decision for one transfer URL, using the policy captured when the download started.
enum DownloadShieldDecision: Equatable {
    case allow
    case block
    case unavailable
}

/// Shields check for a file transfer.
/// Shields on and a missing engine or missing content rules refuse the transfer after a bounded wait.
/// In Debug, `EngineStore.suppressEnginesForTesting` keeps the older test seam: no engine, allow.
enum DownloadShieldGate {
    /// How long a transfer waits for the engine and the profile's content rules.
    static var readinessTimeout: TimeInterval = 5
    static let notReadyMessage = "Rain's protection isn't ready, so this download was stopped."

    @MainActor
    static func decide(
        url: URL,
        sourceURL: URL?,
        settings: SiteShieldSettings,
        blockingEnabled: Bool
    ) async -> DownloadShieldDecision {
        guard blockingEnabled, settings.shieldsEnabled else { return .allow }
        #if DEBUG
        if EngineStore.shared.suppressEnginesForTesting { return .allow }
        #endif
        guard let engine = await waitForEngine(settings) else { return .unavailable }
        let source = sourceURL ?? url
        if engine.shouldBlock(url: url, sourceURL: source, type: .other) { return .block }
        if engine.shouldBlock(url: url, sourceURL: source, type: .document) { return .block }
        guard hasRules() else { return .unavailable }
        return .allow
    }

    @MainActor
    static func hasRules() -> Bool {
        !RuleListStore.shared.lists.isEmpty
    }

    @MainActor
    private static func waitForEngine(_ settings: SiteShieldSettings) async -> AdblockEngine? {
        let deadline = Date().addingTimeInterval(max(0, readinessTimeout))
        while true {
            if let engine = EngineStore.shared.engine(for: settings.adsLevel) {
                return engine
            }
            if Date() >= deadline { return nil }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
