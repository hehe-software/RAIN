// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Hosted-run isolation (task 1.5). This suite runs only in the test host, so the
/// isolation values must be the per-run ones. The production mapping is asserted
/// through the pure `ProfileDataStores.resolve` seam, never by materializing the
/// user's real default data store in this hosted process.
@MainActor
final class TestHostIsolationTests: XCTestCase {
    func testIsolatedDefaultsAreNotStandard() throws {
        XCTAssertTrue(TestHostIsolation.isXCTestHost)
        let key = "testhost.isolation.\(UUID().uuidString)"
        XCTAssertNil(TestHostIsolation.defaults.object(forKey: key))
        TestHostIsolation.defaults.set("isolated", forKey: key)
        defer { TestHostIsolation.defaults.removeObject(forKey: key) }
        XCTAssertEqual(TestHostIsolation.defaults.string(forKey: key), "isolated")
    }

    func testPersonalStoreUsesThePerRunIdentifier() throws {
        let identifier = try XCTUnwrap(TestHostIsolation.personalStoreIdentifier)
        let store = ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID)
        XCTAssertEqual(store.identifier, identifier)
        // An identified persistent store is never the default (identifier-less) store.
        XCTAssertNotNil(store.identifier)
        XCTAssertTrue(store.isPersistent)

        let delegate = try XCTUnwrap(NSApplication.shared.delegate as? AppDelegate)
        let directory = try delegate.supportDirectory().get()
        let again = try delegate.supportDirectory().get()
        let support = resolved(directory)
        let repeated = resolved(again)
        XCTAssertEqual(support.path, repeated.path)
        let real = try realApplicationSupportRain()
        XCTAssertNotEqual(support.path, real.path)
        let realPrefix = real.path.hasSuffix("/") ? real.path : real.path + "/"
        XCTAssertFalse(support.path.hasPrefix(realPrefix))
        let temporary = resolved(FileManager.default.temporaryDirectory)
        let temporaryPrefix = temporary.path.hasSuffix("/") ? temporary.path : temporary.path + "/"
        XCTAssertTrue(support.path.hasPrefix(temporaryPrefix))
    }

    func testProductionMappingKeepsPersonalOnTheDefaultStore() throws {
        let perRun = try XCTUnwrap(TestHostIsolation.personalStoreIdentifier)
        XCTAssertEqual(
            ProfileDataStores.resolve(profileID: BrowserProfile.personalID, isolation: nil),
            .defaultStore
        )
        let other = UUID()
        XCTAssertEqual(
            ProfileDataStores.resolve(profileID: other, isolation: nil),
            .identified(other)
        )
        XCTAssertEqual(
            ProfileDataStores.resolve(profileID: BrowserProfile.personalID, isolation: perRun),
            .identified(perRun)
        )
    }

    /// The hosted app is an accessory before `app.run()`, so it has no Dock icon and no menu bar.
    /// `activate()` must leave that process inactive. The production branch is the pure decision,
    /// exercised here without calling `NSApp.activate`.
    func testTestHostStaysAccessoryAndDoesNotActivate() async throws {
        XCTAssertTrue(TestHostIsolation.isXCTestHost)
        XCTAssertTrue(TestHostIsolation.isVerifiedHostLaunch(ProcessInfo.processInfo.environment))
        let variables = ["XCTestConfigurationFilePath": "/tmp/config.xctestconfiguration"]
        XCTAssertFalse(TestHostIsolation.isVerifiedHostLaunch(variables))
        var withInject = variables
        withInject["XCInjectBundleInto"] = "/tmp/Rain.app/Contents/MacOS/Rain"
        XCTAssertTrue(TestHostIsolation.isVerifiedHostLaunch(withInject))
        var withLibrary = variables
        withLibrary["DYLD_INSERT_LIBRARIES"] =
            "/Applications/Xcode.app/Contents/Developer/usr/lib/libXCTestBundleInject.dylib"
        XCTAssertTrue(TestHostIsolation.isVerifiedHostLaunch(withLibrary))
        let before = try await settledPolicy()
        XCTAssertEqual(before, .accessory)
        XCTAssertFalse(NSApp.isActive)
        AppActivation.activate()
        XCTAssertFalse(NSApp.isActive)
        let after = try await settledPolicy()
        XCTAssertEqual(after, .accessory)
    }

    /// The policy once web-content processes settle. While WebKit starts or stops one, an
    /// accessory app's `activationPolicy()` reads another value for a moment though nothing set
    /// it: a bare accessory app that only opens and closes web views does it about once per web
    /// view (2026-11-20). In the full suite the tests just before this one blink for up to 434 ms,
    /// about 100 ms before it runs, and a one-shot read here failed in two full runs of seven.
    /// Rain sets no other policy in the test host, so a real change stays and still fails here.
    private func settledPolicy() async throws -> NSApplication.ActivationPolicy {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while NSApp.activationPolicy() != .accessory, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return NSApp.activationPolicy()
    }

    func testProductionDecisionActivatesAndTheTestHostDoesNot() {
        XCTAssertEqual(AppActivation.decision(isXCTestHost: false), .activate)
        XCTAssertEqual(AppActivation.decision(isXCTestHost: true), .suppress)
        var activations = 0
        AppActivation.perform(.activate) { activations += 1 }
        AppActivation.perform(.suppress) { activations += 1 }
        XCTAssertEqual(activations, 1)
    }

    private func realApplicationSupportRain() throws -> URL {
        let root = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        )
        return resolved(root.appendingPathComponent("Rain", isDirectory: true))
    }

    private func resolved(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }
}
