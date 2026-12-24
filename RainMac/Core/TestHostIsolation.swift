// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Keeps a hosted test run away from the user's real data. Hosted tests run inside
/// the Debug app's separate container. Per-run stores also keep test runs away from
/// normal Debug browsing data and each other. Debug only; in Release every value
/// here is the production one.
enum TestHostIsolation {
    /// UI runners are separate processes and do not load XCTest into the app.
    /// Require both the existing launch switch and a per-run token; Release ignores it.
    static var isUITestLaunch: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-RainUITesting")
            && ProcessInfo.processInfo.environment["RAIN_UI_TEST_ISOLATION"].flatMap(UUID.init(uuidString:)) != nil
        #else
        return false
        #endif
    }

    /// XCTest variables Xcode sets on a hosted run. One non-empty value is enough.
    /// The configuration path can be empty while the bundle path or session identifier is set.
    private static let xcTestVariableKeys = [
        "XCTestConfigurationFilePath",
        "XCTestBundlePath",
        "XCTestSessionIdentifier",
    ]

    /// True when this environment is a hosted test launch, before XCTest is loaded.
    /// A variable alone is not enough: a normal Debug launch can inherit one from a terminal.
    /// Xcode also sets `XCInjectBundleInto`, or puts `libXCTestBundleInject` on
    /// `DYLD_INSERT_LIBRARIES`.
    static func isVerifiedHostLaunch(_ environment: [String: String]) -> Bool {
        hasXCTestVariable(environment) && hasXcodeInjectionMarker(environment)
    }

    /// Hosted tests load the XCTest bundle and set one of the variables above.
    /// Both the loaded bundle and a non-empty variable are required, so a normal launch
    /// that only inherited a variable keeps Application Support and the user's defaults.
    /// A loaded XCTest never unloads, so a positive answer is kept: the activation
    /// guard asks on every run-loop pass, and walking every bundle each time took
    /// most of the host's main thread.
    static var isXCTestHost: Bool {
        #if DEBUG
        if confirmedXCTestHost { return true }
        let bundles = Bundle.allFrameworks + Bundle.allBundles
        guard bundles.contains(where: { $0.bundleIdentifier == "com.apple.dt.XCTest" }) else { return false }
        confirmedXCTestHost = hasXCTestVariable(ProcessInfo.processInfo.environment)
        return confirmedXCTestHost
        #else
        return false
        #endif
    }

    #if DEBUG
    nonisolated(unsafe) private static var confirmedXCTestHost = false
    #endif

    private static func hasXCTestVariable(_ environment: [String: String]) -> Bool {
        for key in xcTestVariableKeys {
            if let value = environment[key], !value.isEmpty {
                return true
            }
        }
        return false
    }

    private static func hasXcodeInjectionMarker(_ environment: [String: String]) -> Bool {
        if let injected = environment["XCInjectBundleInto"], !injected.isEmpty {
            return true
        }
        if let libraries = environment["DYLD_INSERT_LIBRARIES"], libraries.contains("libXCTestBundleInject") {
            return true
        }
        return false
    }

    /// Preferences for this process: `UserDefaults.standard` in production. In the
    /// XCTest host, a per-run suite that is emptied when created and again from
    /// `cleanUpBeforeTermination()`, so tests never touch the user's settings.
    static let defaults: UserDefaults = {
        #if DEBUG
        if isXCTestHost || isUITestLaunch {
            let suite = UserDefaults(suiteName: defaultsSuiteName)!
            suite.removePersistentDomain(forName: defaultsSuiteName)
            return suite
        }
        #endif
        return .standard
    }()

    /// Per-run application support directory for the test host (session, library and
    /// downloads). The host process cannot reliably remove it before XCTest kills it,
    /// so the next run's sweep removes it once stale. One path per process, shared by
    /// the app delegate and the sweep's `keeping` set.
    static let testHostSupportDirectory: URL? = {
        #if DEBUG
        if isXCTestHost || isUITestLaunch {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("RainTestHost-\(UUID().uuidString)", isDirectory: true)
        }
        #endif
        return nil
    }()

    /// Per-process filter files and compiled WebKit rules, shared by both test modes.
    /// No test-mode caller may fall back to the production rule-list store.
    static let filterStorageDirectory: URL? = {
        #if DEBUG
        if isXCTestHost || isUITestLaunch {
            // `Browser` mirrors production, so `RainConfiguration`'s sibling config.json stays per run.
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("RainTestFilters-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("Browser", isDirectory: true)
        }
        #endif
        return nil
    }()

    /// Identifier of the store that replaces Personal in the XCTest host.
    /// Nil in production, where Personal keeps `WKWebsiteDataStore.default()`.
    static let personalStoreIdentifier: UUID? = {
        #if DEBUG
        if isXCTestHost || isUITestLaunch {
            return UUID()
        }
        #endif
        return nil
    }()

    #if DEBUG
    private static let defaultsSuiteName = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").testhost.\(UUID().uuidString)"
    #endif

    /// Called from `applicationWillTerminate`. In the XCTest host, empties the
    /// isolated defaults again and removes the per-run Personal data store: best
    /// effort, bounded wait, then the process exits regardless. No-op in production.
    static func cleanUpBeforeTermination() {
        #if DEBUG
        guard isXCTestHost || isUITestLaunch else { return }
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        guard personalStoreIdentifier != nil else { return }
        var done = false
        Task { @MainActor in
            await ProfileDataStores.removeIsolatedPersonalStore()
            done = true
        }
        // @MainActor tasks and WebKit callbacks need the main thread running.
        let deadline = Date().addingTimeInterval(2)
        while !done && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        #endif
    }
}
