// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import CryptoKit
import XCTest
@testable import RainMac

@MainActor
final class StorageLayoutFlowTests: XCTestCase {
    /// Regression: universal purchase shares a container with iPad Rain. Native
    /// startup used to delete its scriptlets and consume its other browser files.
    func testNativeStartupAndWritesLeaveIPadFilesUntouched() async throws {
        let files = FileManager.default
        let applicationSupport = files.temporaryDirectory
            .appendingPathComponent("rain-container-flow-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: applicationSupport, withIntermediateDirectories: true)
        let previousSupport = StorageLayout.applicationSupportDirectoryOverride
        let previousFilters = BrowserFilterStorage.rootOverride
        StorageLayout.applicationSupportDirectoryOverride = applicationSupport
        BrowserFilterStorage.rootOverride = nil
        defer {
            BrowserFilterStorage.rootOverride = previousFilters
            StorageLayout.applicationSupportDirectoryOverride = previousSupport
            try? files.removeItem(at: applicationSupport)
        }

        let iosRoot = applicationSupport.appendingPathComponent("Rain", isDirectory: true)
        let iosPaths = [
            "rain.sqlite", "config.json", "Browser/resources.json", "Browser/resources.meta.json",
            "Browser/compiled.json", "Browser/engine.dat", "Browser/lists/easylist.txt",
            "Browser/lists/easylist.meta.json", "Playlist/config.json"
        ]
        var iosDigests: [String: Data] = [:]
        for path in iosPaths {
            let url = iosRoot.appendingPathComponent(path)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = Data("iPad data: \(path)".utf8)
            try bytes.write(to: url)
            iosDigests[path] = Data(SHA256.hash(data: bytes))
        }
        let originalTree = try files.subpathsOfDirectory(atPath: iosRoot.path).sorted()
        let macRoot = applicationSupport.appendingPathComponent("RainMac", isDirectory: true)
        let support = try XCTUnwrap(StorageLayout.supportDirectory)
        XCTAssertEqual(support, macRoot)

        let library = try await BrowserLibraryStore.open(at: support.appendingPathComponent("library.sqlite"))
        defer { try? library.databaseQueue.close() }
        let page = URL(string: "https://container.example.invalid/")!
        try await library.recordVisit(url: page, title: "Mac visit", date: Date(), privacy: .normal)
        let history = try await library.history(matching: "", limit: 10)
        XCTAssertEqual(history.map(\.url), [page])

        let sessionURL = support.appendingPathComponent("session.json")
        let sessions = SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, seal: .testing)
        let absentSession = try await sessions.load()
        XCTAssertNil(absentSession)
        let tabID = UUID()
        let space = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        var snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: space)],
            spaces: [try Session2SpaceState(
                space: space, tabs: [try Session2Tab(id: tabID, url: page)],
                pinnedTabs: [], selectedTabID: tabID, splits: []
            )],
            essentials: []
        )
        snapshot.interactionStates[tabID] = SessionInteractionState(
            data: Data([1, 2, 3]), url: page, profileID: BrowserProfile.personalID, touched: Date()
        )
        try await sessions.schedule(snapshot)
        try await sessions.flush()
        let restored = try await sessions.load()
        XCTAssertEqual(restored, snapshot)
        XCTAssertEqual(restored?.interactionStates, snapshot.interactionStates)

        // The iPad's config, resource pair and index are never candidates for loading.
        XCTAssertNil(RainConfiguration.storedDocument())
        XCTAssertNil(CompiledRuleIndex.load())
        AdblockResources.prepareStorage()
        XCTAssertEqual(AdblockResources.currentJSON(), try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON()))
        // Cleanup still works for obsolete files in the native layout itself.
        try Data("native legacy resource".utf8).write(to: AdblockResources.storedURL)
        try Data("native legacy metadata".utf8).write(to: AdblockResources.metaURL)
        AdblockResources.prepareStorage()
        XCTAssertFalse(files.fileExists(atPath: AdblockResources.storedURL.path))
        XCTAssertFalse(files.fileExists(atPath: AdblockResources.metaURL.path))
        try CompiledRuleIndex(identifiers: [], byList: [:], fingerprint: "mac-flow").save()
        XCTAssertEqual(CompiledRuleIndex.load()?.fingerprint, "mac-flow")
        try Data("native engine".utf8).write(to: BrowserFilterStorage.engineURL)
        try Data("native list".utf8).write(to: BrowserFilterStorage.listTextURL("easylist"))
        try Data("{}".utf8).write(to: BrowserFilterStorage.listMetaURL("easylist"))

        let config = RainConfigDocument(resources: .init(enabled: true))
        try await RainConfiguration.accept(config)
        XCTAssertEqual(RainConfiguration.storedDocument(), config)
        let startPage = StartPageSettingsStore()
        var settings = StartPageSettings()
        settings.layout = .grid
        try startPage.write(settings, profileID: BrowserProfile.personalID)
        XCTAssertEqual(startPage.load(profileID: BrowserProfile.personalID), settings)
        try files.createDirectory(at: PlaylistArtwork.thumbnailsDirectory, withIntermediateDirectories: true)
        try Data([0x1]).write(to: PlaylistArtwork.thumbnailsDirectory.appendingPathComponent("flow.jpg"))

        for path in [
            "library.sqlite", "session.json", "session.json.interaction-state", "Browser/compiled.json",
            "Browser/engine.dat", "Browser/lists/easylist.txt", "Browser/lists/easylist.meta.json",
            "config.json", "StartPage/\(BrowserProfile.personalID.uuidString)-page.json", "Playlist/thumbs/flow.jpg"
        ] {
            XCTAssertTrue(files.fileExists(atPath: macRoot.appendingPathComponent(path).path), path)
        }
        XCTAssertEqual(try files.subpathsOfDirectory(atPath: iosRoot.path).sorted(), originalTree)
        for path in iosPaths {
            let bytes = try Data(contentsOf: iosRoot.appendingPathComponent(path))
            XCTAssertEqual(Data(SHA256.hash(data: bytes)), iosDigests[path], path)
        }

        try checkInstanceHandoff(in: applicationSupport)
    }

    private func checkInstanceHandoff(in directory: URL) throws {
        let nativeInfo: [String: Any] = ["CFBundleSupportedPlatforms": ["MacOSX"]]
        let native = try bundle(in: directory, name: "Native", info: nativeInfo)
        let executable = native.appendingPathComponent("Contents/MacOS/Rain")
        XCTAssertTrue(InstanceGuard.isNativeMacRain(bundleURL: native, executableURL: executable))
        let platformOnly = try bundle(in: directory, name: "PlatformOnly", info: ["DTPlatformName": "macosx"])
        XCTAssertTrue(InstanceGuard.isNativeMacRain(
            bundleURL: platformOnly, executableURL: platformOnly.appendingPathComponent("Contents/MacOS/Rain")
        ))
        let ipad = try bundle(in: directory, name: "IPad", info: [
            "CFBundleSupportedPlatforms": ["iPhoneOS"], "DTPlatformName": "iphoneos", "LSRequiresIPhoneOS": true
        ])
        XCTAssertFalse(InstanceGuard.isNativeMacRain(bundleURL: ipad, executableURL: ipad.appendingPathComponent("Rain")))
        // Even native-looking metadata cannot admit an executable inside Wrapper.
        XCTAssertFalse(InstanceGuard.isNativeMacRain(
            bundleURL: native, executableURL: native.appendingPathComponent("Wrapper/Rain.app/Rain")
        ))
        let requiresIOS = try bundle(in: directory, name: "RequiresIOS", info: [
            "CFBundleSupportedPlatforms": ["MacOSX"], "LSRequiresIPhoneOS": true
        ])
        XCTAssertFalse(InstanceGuard.isNativeMacRain(bundleURL: requiresIOS, executableURL: executable))
        let wrapper = try bundle(in: directory, name: "WrapperWithoutInfo", info: nil)
        XCTAssertFalse(InstanceGuard.isNativeMacRain(bundleURL: wrapper, executableURL: executable))
        let empty = try bundle(in: directory, name: "EmptyInfo", info: [:])
        XCTAssertFalse(InstanceGuard.isNativeMacRain(bundleURL: empty, executableURL: executable))
        XCTAssertFalse(InstanceGuard.isNativeMacRain(bundleURL: nil, executableURL: executable))
        XCTAssertFalse(InstanceGuard.isNativeMacRain(bundleURL: native, executableURL: nil))
    }

    private func bundle(in directory: URL, name: String, info: [String: Any]?) throws -> URL {
        let url = directory.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        if let info {
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
        }
        return url
    }
}
