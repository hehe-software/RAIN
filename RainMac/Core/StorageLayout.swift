// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Native Mac files live beside the iPad app's `Rain` directory, never inside it.
/// Defaults and WebKit stores deliberately keep their existing shared identities.
nonisolated enum StorageLayout {
    private final class Overrides: @unchecked Sendable {
        let lock = NSLock()
        var browserDirectory: URL?
        #if DEBUG
        var applicationSupportDirectory: URL?
        #endif
    }

    private static let overrides = Overrides()

    /// Existing filter-test seam, also used by config and Playlist artwork.
    static var browserDirectoryOverride: URL? {
        get { overrides.lock.withLock { overrides.browserDirectory } }
        set { overrides.lock.withLock { overrides.browserDirectory = newValue } }
    }

    #if DEBUG
    /// Replaces Application Support itself, so a flow test exercises the shipping
    /// `RainMac` layout even inside the otherwise isolated Debug test host.
    static var applicationSupportDirectoryOverride: URL? {
        get { overrides.lock.withLock { overrides.applicationSupportDirectory } }
        set { overrides.lock.withLock { overrides.applicationSupportDirectory = newValue } }
    }
    #endif

    static var supportDirectory: URL? {
        #if DEBUG
        if let base = applicationSupportDirectoryOverride { return macDirectory(in: base) }
        if TestHostIsolation.isXCTestHost || TestHostIsolation.isUITestLaunch {
            return TestHostIsolation.testHostSupportDirectory
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            .map { macDirectory(in: $0) }
    }

    /// Filter callers historically fall back to temporary storage when support
    /// is unavailable; the app delegate still reports that startup failure.
    private static var availableSupportDirectory: URL {
        supportDirectory ?? macDirectory(in: FileManager.default.temporaryDirectory)
    }

    static var browserDirectory: URL {
        if let directory = browserDirectoryOverride { return directory }
        #if DEBUG
        if applicationSupportDirectoryOverride == nil,
           let directory = TestHostIsolation.filterStorageDirectory {
            return directory
        }
        #endif
        return availableSupportDirectory.appendingPathComponent("Browser", isDirectory: true)
    }

    // Keep the existing filter override's sibling config and artwork paths, so
    // hosted tests retain their separate support and filter directories.
    static var configurationFileURL: URL {
        browserDirectory.deletingLastPathComponent().appendingPathComponent("config.json")
    }

    static var playlistThumbnailsDirectory: URL {
        configurationFileURL.deletingLastPathComponent()
            .appendingPathComponent("Playlist/thumbs", isDirectory: true)
    }

    static var startPageRoot: URL { availableSupportDirectory }

    private static func macDirectory(in applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("RainMac", isDirectory: true)
    }
}
