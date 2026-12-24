// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if DEBUG
import Foundation

/// Startup sweep for preference suites that hosted test runs leave behind.
///
/// Tests create per-run `UserDefaults` suites — `TestHostIsolation`'s plus the ones
/// the sidebar, spaces, reader and playback tests inject — and each suite
/// materializes a plist in the shared app container's `Library/Preferences/`.
/// `removePersistentDomain` clears cfprefsd's copy, but a killed test host's file
/// stays on disk. Normal Debug browsing plists live in the same directory, so eligibility
/// is a closed list: one of seven known per-run suite prefixes followed by a
/// canonical UUID, plus a modification date older than the threshold. Everything
/// else — the host's main plist, the normal sidebar and space domains,
/// `rain-reader-unused.plist`, every `com.apple.*`, any backup — is never touched.
///
/// A second sweep removes the per-run temporary folders hosted tests leave in
/// `<tmp>/`: `TestHostIsolation`'s filter roots and support directory, the playlist
/// rule-list fixtures, the app-session and Shields test folders, and the space
/// operations databases. Eligibility is a closed list of prefixes followed by a
/// canonical UUID, and a folder is removed only once its newest entry is older than
/// the same threshold. The current run's own folders are kept.
///
/// Like the store markers, the scan runs under `TestHostStoreRegistry`'s flock so
/// test hosts from different worktrees sharing this container never sweep at once.
/// Release builds and normal Debug launches never reach this code: the call site is
/// `#if DEBUG` + `isXCTestHost`, and the sweep checks the host again before opening
/// the directory that also holds normal Debug preferences.
enum TestHostPreferenceSweep {
    /// A leftover this old no longer belongs to a run that could still be in flight.
    /// Matches the store registry's threshold.
    static let staleThreshold: TimeInterval = 2 * 60 * 60

    /// `Library/Preferences/` inside the app container: the sandbox maps `~` to the
    /// container home, which is where a sandboxed app's `UserDefaults` suites live.
    static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
    }

    /// The seven per-run suite prefixes, then a canonical UUID (uppercase or
    /// lowercase hex), then `.plist`. Anchored, so nothing else in the directory
    /// matches — the current run's own suite included (it is too fresh anyway).
    private static func isEligiblePreferenceName(_ name: String) -> Bool {
        let bundleID = Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac"
        let prefixes = [
            "\(bundleID).sidebar.tests.", "\(bundleID).spaces.tests.", "\(bundleID).testhost.",
            "rain-reader-settings-", "rain-page-zoom-deferred-", "rain-page-zoom-", "rain.playback.",
        ]
        guard let prefix = prefixes.first(where: { name.hasPrefix($0) }) else { return false }
        return name.dropFirst(prefix.count).wholeMatch(of: #/^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\.plist$/#) != nil
    }

    /// One of the known per-run temporary folder prefixes, then a canonical UUID
    /// (uppercase or lowercase hex). `space-ops-` needs its test name first, so the
    /// name — lowercase letters and hyphens — precedes the UUID; a bare
    /// `space-ops-<UUID>` cannot be produced by the tests and is not eligible.
    /// Anchored, so no other temporary item matches.
    private static let eligibleTestFolderName = #/^(?:RainTestFilters-|RainTestHost-|rain-playlist-rules-|app-session-|rain-shields-popover-|rain-shields-|rain-runtime-|space-ops-[a-z-]+-)[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/#

    /// Startup sweep, XCTest host only. The name match, mtime check, cfprefsd flush
    /// and deletion all happen off the calling actor under the shared flock. Best
    /// effort: an unreadable or undeletable file is left for a later sweep.
    /// `directory` is a parameter so tests can point the sweep at a seeded temp
    /// directory instead of the real Preferences. Returns the names deleted.
    @discardableResult
    static func sweepStaleFiles(
        directory: URL = defaultDirectory,
        now: Date = Date(),
        threshold: TimeInterval = staleThreshold
    ) async -> [String] {
        // The directory also holds the user's real preferences: never sweep outside
        // the XCTest host, whatever any call site decided.
        guard TestHostIsolation.isXCTestHost else { return [] }
        return await TestHostStoreRegistry.locked(TestHostStoreRegistry.markerDirectory) {
            sweepLocked(directory: directory, now: now, threshold: threshold)
        }
    }

    nonisolated private static func sweepLocked(directory: URL, now: Date, threshold: TimeInterval) -> [String] {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]
        ) else { return [] }
        let cutoff = now.addingTimeInterval(-threshold)
        var removed: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            guard isEligiblePreferenceName(name) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            // Drop cfprefsd's copy of the suite before removing its file.
            UserDefaults().removePersistentDomain(forName: String(name.dropLast(".plist".count)))
            do {
                try fileManager.removeItem(at: url)
                removed.append(name)
            } catch {
                // A failed deletion keeps the file for a later sweep.
            }
        }
        return removed
    }

    /// Startup sweep of per-run test folders, hosted test launches only. A directory
    /// directly in `directory` is eligible when its name is one of the known per-run
    /// prefixes plus a canonical UUID; it is removed only when the newest modification
    /// date of the folder and every entry inside it is older than `threshold`. The
    /// current run's own folders (`keeping`) are never removed, nor is a file or
    /// symlink with an eligible name. Best effort: a failed scan or deletion keeps the
    /// folder for a later sweep. Returns the names removed.
    @discardableResult
    static func sweepStaleTestFolders(
        directory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date(),
        threshold: TimeInterval = staleThreshold,
        keeping: Set<URL> = defaultKeeping
    ) async -> [String] {
        guard TestHostIsolation.isXCTestHost || TestHostIsolation.isUITestLaunch else { return [] }
        return await TestHostStoreRegistry.locked(TestHostStoreRegistry.markerDirectory) {
            sweepTestFoldersLocked(directory: directory, now: now, threshold: threshold, keeping: keeping)
        }
    }

    /// The current run's own folders: the filter-root parent and the test host's
    /// support directory. Both are under `tmp`, so both must survive the sweep.
    private static var defaultKeeping: Set<URL> {
        var keeping: Set<URL> = []
        if let filterRoot = TestHostIsolation.filterStorageDirectory?.deletingLastPathComponent() {
            keeping.insert(filterRoot)
        }
        if let support = TestHostIsolation.testHostSupportDirectory {
            keeping.insert(support)
        }
        return keeping
    }

    nonisolated private static func sweepTestFoldersLocked(
        directory: URL,
        now: Date,
        threshold: TimeInterval,
        keeping: Set<URL>
    ) -> [String] {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [
                .contentModificationDateKey,
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
            ]
        ) else { return [] }
        let cutoff = now.addingTimeInterval(-threshold)
        let keptPaths = Set(keeping.map(\.standardizedFileURL.path))
        var removed: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            guard name.wholeMatch(of: eligibleTestFolderName) != nil else { continue }
            guard !keptPaths.contains(url.standardizedFileURL.path) else { continue }
            guard let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
            ),
                values.isDirectory == true,
                values.isRegularFile != true,
                values.isSymbolicLink != true else { continue }
            guard isTestFolderStale(url, cutoff: cutoff, fileManager: fileManager) else { continue }
            do {
                try fileManager.removeItem(at: url)
                removed.append(name)
            } catch {
                // A failed deletion keeps the folder for a later sweep.
            }
        }
        return removed
    }

    /// True when the folder and every entry inside it are older than `cutoff`.
    /// Stops at the first fresh entry. A scan that fails or exceeds the entry cap is
    /// not stale: an unknown newest date must keep the folder.
    nonisolated private static func isTestFolderStale(
        _ root: URL,
        cutoff: Date,
        fileManager: FileManager
    ) -> Bool {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let rootModified = try? root.resourceValues(forKeys: Set(keys)).contentModificationDate else {
            return false
        }
        guard rootModified < cutoff else { return false }
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in false }
        ) else { return false }
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            guard visited <= 500 else { return false }
            guard let modified = try? url.resourceValues(forKeys: Set(keys)).contentModificationDate else {
                return false
            }
            if modified >= cutoff { return false }
        }
        return true
    }
}
#endif
