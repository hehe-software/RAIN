// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if DEBUG
import Foundation
import WebKit

/// Marker files for website data stores a hosted test run materializes.
///
/// xcodebuild usually kills the test host instead of quitting it, so
/// `TestHostIsolation.cleanUpBeforeTermination()` rarely runs and every run leaks its
/// per-run stores. Each store materialized through `ProfileDataStores` in the XCTest
/// host leaves a marker `<tmp>/rain-test-stores/<uuid>` holding the creation date and
/// the owning process ID. The next test-host startup sweeps markers older than
/// `staleThreshold` whose process is gone.
///
/// Several test hosts from different worktrees share the container, so every file
/// step (marker write, sweep scan, marker revalidation, marker deletion) runs under
/// an exclusive `flock` on `<marker dir>/.lock`. The lock is released while awaiting
/// WebKit; before acting on a candidate after an await, the marker is re-read under
/// the lock and compared to the scanned snapshot. A changed marker wins: it belongs
/// to a live owner now and is kept. Release builds and normal Debug launches never
/// reach this code; the call sites are `#if DEBUG` and `mark` checks the host.
enum TestHostStoreRegistry {
    /// A marker this old with a dead owner is a leftover. Younger markers belong to
    /// runs that may still be in flight from another worktree sharing this container.
    static let staleThreshold: TimeInterval = 2 * 60 * 60

    /// `<NSTemporaryDirectory()>/rain-test-stores`. One file per store UUID.
    static var markerDirectory: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("rain-test-stores", isDirectory: true)
    }

    /// Test seam: runs on the main actor right after a successful store removal,
    /// before the marker is revalidated. Lets a test refresh a marker mid-sweep.
    @MainActor static var storeRemovedForTesting: ((UUID) async -> Void)?

    /// Real liveness check. `ESRCH` means gone. `EPERM` (e.g. sandbox) reports alive:
    /// the safe direction, since an ambiguous marker is kept, never swept.
    nonisolated static func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// XCTest host only: records that this process materialized `identifier`.
    static func mark(identifier: UUID) {
        guard TestHostIsolation.isXCTestHost || TestHostIsolation.isUITestLaunch else { return }
        let directory = markerDirectory
        let fd = acquireLock(directory: directory)
        writeMarker(directory: directory, identifier: identifier, date: Date(), processID: ProcessInfo.processInfo.processIdentifier)
        releaseLock(fd)
    }

    /// Marker format: ISO 8601 creation date, newline, process ID. One small write.
    /// The caller (usually `mark` or the sweep) serializes writes under the lock.
    nonisolated static func writeMarker(directory: URL, identifier: UUID, date: Date, processID: Int32) {
        let text = "\(ISO8601DateFormatter().string(from: date))\n\(processID)\n"
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(text.utf8).write(
            to: directory.appendingPathComponent(identifier.uuidString, isDirectory: false),
            options: .atomic
        )
    }

    /// Startup sweep, XCTest host only. Marker reads and deletion happen off the main
    /// thread under the shared flock; WebKit store removal is called on the main
    /// actor with the lock released. An identifier without a marker, a marker younger
    /// than the threshold, and a marker whose process is alive are never swept. A
    /// marker is deleted only after its store's removal succeeded or the store turned
    /// out to be gone already, and only when the marker still matches its snapshot.
    /// Returns the identifiers whose store removal succeeded.
    @MainActor
    @discardableResult
    static func sweepStaleStores(
        directory: URL = markerDirectory,
        now: Date = Date(),
        threshold: TimeInterval = staleThreshold,
        isAlive: @escaping @Sendable (Int32) -> Bool = processIsAlive
    ) async -> [UUID] {
        let snapshots = await locked(directory) {
            Self.staleMarkerSnapshots(directory: directory, now: now, threshold: threshold, isAlive: isAlive)
        }
        guard !snapshots.isEmpty else { return [] }
        let existing: Set<UUID> = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.fetchAllDataStoreIdentifiers { identifiers in
                continuation.resume(returning: Set(identifiers))
            }
        }
        var removed: [UUID] = []
        for candidate in snapshots where existing.contains(candidate.identifier) {
            // Revalidate under the lock before touching the store: a refreshed marker
            // means a live owner re-marked it after the scan. Skip changed markers.
            let current = await locked(directory) { Self.markerContents(directory: directory, identifier: candidate.identifier) }
            guard current == candidate.contents else { continue }
            guard await removeWhenReleased(candidate.identifier) else { continue }
            // A failure keeps the marker for a later sweep.
            if let callback = storeRemovedForTesting { await callback(candidate.identifier) }
            removed.append(candidate.identifier)
            // The store is gone: drop the marker if it is still the one we scanned.
            await locked(directory) {
                guard Self.markerContents(directory: directory, identifier: candidate.identifier) == candidate.contents else { return }
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent(candidate.identifier.uuidString, isDirectory: false)
                )
            }
        }
        // Markers whose store was already gone are safe to drop (with revalidation).
        for candidate in snapshots where !existing.contains(candidate.identifier) {
            await locked(directory) {
                guard Self.markerContents(directory: directory, identifier: candidate.identifier) == candidate.contents else { return }
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent(candidate.identifier.uuidString, isDirectory: false)
                )
            }
        }
        return removed
    }

    /// Current marker text, or nil if missing or unreadable.
    nonisolated private static func markerContents(directory: URL, identifier: UUID) -> String? {
        try? String(
            contentsOf: directory.appendingPathComponent(identifier.uuidString, isDirectory: false),
            encoding: .utf8
        )
    }

    /// Markers older than the threshold whose process is dead, with their full text,
    /// so a later revalidation can prove the marker did not change across the awaits.
    /// Unparseable names and contents are kept: in doubt, the marker stays.
    nonisolated private static func staleMarkerSnapshots(
        directory: URL,
        now: Date,
        threshold: TimeInterval,
        isAlive: (Int32) -> Bool
    ) -> [(identifier: UUID, contents: String)] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let cutoff = now.addingTimeInterval(-threshold)
        let formatter = ISO8601DateFormatter()
        var stale: [(identifier: UUID, contents: String)] = []
        for name in names {
            guard let identifier = UUID(uuidString: name) else { continue }
            let marker = directory.appendingPathComponent(name, isDirectory: false)
            guard let text = try? String(contentsOf: marker, encoding: .utf8) else { continue }
            let fields = text.split(whereSeparator: \.isNewline).map(String.init)
            guard let dateField = fields.first,
                  let pidField = fields.dropFirst().first,
                  let created = formatter.date(from: dateField),
                  let pid = Int32(pidField) else { continue }
            guard created < cutoff, !isAlive(pid) else { continue }
            stale.append((identifier: identifier, contents: text))
        }
        return stale
    }

    /// Removal fails while some turn still holds the store; give WebKit a few turns.
    @MainActor
    private static func removeWhenReleased(_ identifier: UUID) async -> Bool {
        for _ in 0..<20 {
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: identifier)
                return true
            } catch {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return false
    }

    /// Runs file work off the main thread under the exclusive interprocess flock.
    /// `TestHostPreferenceSweep` shares the same lock, so concurrent test hosts
    /// serialize store and plist sweeps on the one lock file.
    nonisolated static func locked<T>(
        _ directory: URL,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await Task.detached(priority: .utility) {
            let fd = Self.acquireLock(directory: directory)
            defer { Self.releaseLock(fd) }
            return work()
        }.value
    }

    /// Exclusive `flock` on `<directory>/.lock`, or -1 if it cannot be opened. A dead
    /// holder's lock is released by the kernel, so a killed sweeper blocks nobody.
    nonisolated private static func acquireLock(directory: URL) -> Int32 {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 {
            flock(fd, LOCK_EX)
        }
        return fd
    }

    nonisolated private static func releaseLock(_ fd: Int32) {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }
}
#endif
