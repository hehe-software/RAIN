// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import CryptoKit

/// Serial file store for one session document.
/// `SessionStore` is this store bound to schema 1. Schema 2 is `SessionStoreOf<SessionSnapshot2>`.
/// The caller supplies the file URL. Missing files stay missing until a document is published.
/// Publication runs synchronously on this actor (not the main actor): cancellation drops work
/// that has not started, and a write that has started finishes before any other flush runs.
actor SessionStoreOf<Document: SessionDocument> {
    private let fileURL: URL
    private var clearedInteractionProfiles: [UUID: Date] = [:]
    private let debounceNanoseconds: UInt64
    /// Seals the interaction-state sidecar. Nil: no sidecar is kept (mac-session-state-at-rest D4).
    private let seal: SessionStateSeal?

    private var pendingSnapshot: Document?
    private var pendingData: Data?
    private var pendingGeneration: UInt64 = 0
    private var invalidatedThrough: UInt64 = 0
    private var debounceTask: Task<Void, Never>?
    private var lastFailure: SessionStoreError?

    /// Most recent publish failure. Cleared only after a later publish replaces the file.
    var lastWriteFailure: SessionStoreError? { lastFailure }

    /// `seal` defaults to this build's session-state key, which the test host doesn't have.
    init(fileURL: URL, debounceNanoseconds: UInt64 = 300_000_000, seal: SessionStateSeal? = .thisBuild) {
        self.fileURL = fileURL
        self.debounceNanoseconds = debounceNanoseconds
        self.seal = seal
    }

    /// `nil` when the file is absent. Leaves the session untouched.
    func load() async throws -> Document? {
        // A plain sidecar from older Rain never outlives a load, whatever else fails or is
        // missing (mac-session-state-at-rest D5). After a good read it's already sealed.
        SessionDisk.removePlainPinsCopy(for: fileURL)
        defer { InteractionStateDisk.retirePlain(for: fileURL, seal: seal) }
        // Serialized with staging/publication: cleanup must not unlink an active temp.
        try SessionDisk.removeAbandonedTemporaries(in: fileURL.deletingLastPathComponent())
        guard var document: Document = try SessionDisk.read(from: fileURL) else { return nil }
        if var snapshot = document as? SessionSnapshot2 {
            snapshot.interactionStates = InteractionStateDisk.read(
                for: fileURL, expectedSessionData: try snapshot.encodedData(), seal: seal)
            snapshot.folders = FoldersDisk.read(for: fileURL)
            document = snapshot as! Document
        }
        return document
    }

    /// Revocation is applied to every future write too, including snapshots already
    /// queued in the main-actor pipeline before Clear was admitted.
    func clearInteractionStates(profileID: UUID) throws {
        clearedInteractionProfiles[profileID] = Date()
        try SessionDisk.removeAbandonedTemporaries(in: fileURL.deletingLastPathComponent())
        try SessionDisk.removePinsMigrationBackup(for: fileURL)
        try InteractionStateDisk.clear(profileID: profileID, for: fileURL, seal: seal)
    }

    /// Validates and encodes, then replaces any pending debounced write with `snapshot`.
    /// A thrown error leaves the previous pending write and the file as they were.
    func schedule(_ snapshot: Document) throws {
        let data: Data
        do {
            data = try snapshot.encodedData()
        } catch {
            throw Document.storeError(error)
        }
        pendingGeneration &+= 1
        let generation = pendingGeneration
        pendingSnapshot = snapshot
        pendingData = data
        armDebounce(generation)
    }

    /// Publishes the newest pending snapshot before returning to the caller.
    /// A failed publish is restored if it is still the newest non-cancelled generation,
    /// and this call throws that failure before any later flush can observe the store.
    func flush() async throws {
        debounceTask?.cancel()
        debounceTask = nil
        do {
            try commitAllPending()
        } catch SessionStoreError.cancelled {
            throw SessionStoreError.cancelled
        } catch {
            let wrapped = Document.storeError(error)
            lastFailure = wrapped
            throw wrapped
        }
    }

    /// Drops a pending snapshot that has not entered publication.
    /// Synchronous publication on this actor cannot be cancelled midway.
    func cancelPending() {
        debounceTask?.cancel()
        debounceTask = nil
        invalidatedThrough = pendingGeneration
        pendingSnapshot = nil
        pendingData = nil
    }

    private func armDebounce(_ generation: UInt64) {
        debounceTask?.cancel()
        let delay = debounceNanoseconds
        debounceTask = Task {
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self.performDebounced(generation)
        }
    }

    private func performDebounced(_ generation: UInt64) {
        guard generation == pendingGeneration,
              generation > invalidatedThrough,
              pendingSnapshot != nil
        else { return }
        do {
            try commitOne()
        } catch SessionStoreError.cancelled {
        } catch {
            lastFailure = Document.storeError(error)
        }
    }

    /// Publishes until nothing newer remains. Synchronous so a flush cannot resume
    /// between a failed write and the restore of that generation.
    private func commitAllPending() throws {
        while pendingSnapshot != nil {
            try commitOne()
        }
    }

    private func commitOne() throws {
        guard let snapshot = pendingSnapshot,
              let data = pendingData,
              pendingGeneration > invalidatedThrough
        else {
            pendingSnapshot = nil
            pendingData = nil
            return
        }
        let generation = pendingGeneration
        pendingSnapshot = nil
        pendingData = nil
        let destination = fileURL
        let directory = destination.deletingLastPathComponent()
        do {
            let temp = try SessionDisk.stage(
                data,
                directory: directory,
                maximumEncodedBytes: Document.maximumEncodedBytes
            )
            defer { SessionDisk.discard(temp) }
            if let snapshot = snapshot as? SessionSnapshot2 {
                let states = snapshot.interactionStates.filter {
                    guard let cleared = clearedInteractionProfiles[$0.value.profileID] else { return true }
                    return $0.value.touched > cleared
                }
                let stamp = try FileManager.default.attributesOfItem(atPath: temp.path)[.modificationDate] as? Date
                try InteractionStateDisk.write(states, sessionData: data, sessionStamp: stamp, to: destination, seal: seal)
                // Before the session itself: a crash between the two leaves tabs loose,
                // never missing (mac-sidebar-folders F4).
                try FoldersDisk.write(snapshot.folders, to: destination)
            }
            try finish(temp: temp, generation: generation, destination: destination)
        } catch {
            if pendingSnapshot == nil,
               pendingGeneration == generation,
               generation > invalidatedThrough {
                pendingSnapshot = snapshot
                pendingData = data
            }
            throw Document.storeError(error)
        }
    }

    /// No await between the generation check and the rename, so a newer flush or cancel
    /// cannot publish after a snapshot that was staged earlier. With synchronous publication
    /// those mutations also cannot land until this call returns.
    private func finish(temp: URL, generation: UInt64, destination: URL) throws {
        if generation <= invalidatedThrough {
            throw SessionStoreError.cancelled
        }
        if pendingGeneration != generation {
            return
        }
        try SessionDisk.publish(temp: temp, to: destination)
        lastFailure = nil
    }
}

/// Schema 1 store. The app still names this type. Schema 2 uses `SessionStoreOf<SessionSnapshot2>`.
typealias SessionStore = SessionStoreOf<SessionSnapshot>

private enum SessionDisk {
    /// The copy that 3.39's one-time pins-to-tiles migration kept (no longer written since
    /// pins stay in their session, 2026-11-24). A privacy clear still removes an old one.
    static func removePinsMigrationBackup(for source: URL) throws {
        let directory = source.deletingLastPathComponent()
        for name in ["session.pre-pins", "session.pre-pins.json", "session.pre-pins.json.interaction-state"] {
            let url = directory.appendingPathComponent(name)
            do { try FileManager.default.removeItem(at: url) }
            catch { if !isConfirmedMissing(error) { throw error } }
        }
    }

    /// The pins backup's sidecar is plain and no build reads it (mac-session-state-at-rest D5).
    static func removePlainPinsCopy(for source: URL) {
        try? FileManager.default.removeItem(
            at: source.deletingLastPathComponent().appendingPathComponent("session.pre-pins.json.interaction-state"))
    }

    static func read<Document: SessionDocument>(from fileURL: URL) throws -> Document? {
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fm.attributesOfItem(atPath: fileURL.path)
        } catch {
            if isConfirmedMissing(error) {
                return nil
            }
            throw SessionStoreError.readFailed(code: (error as NSError).code)
        }
        if (attributes[.type] as? FileAttributeType) == .typeDirectory {
            throw SessionStoreError.readFailed(code: CocoaError.fileReadUnknown.rawValue)
        }
        if let number = attributes[.size] as? NSNumber,
           number.int64Value > Int64(Document.maximumEncodedBytes) {
            throw SessionStoreError.oversize
        }
        do {
            let data = try Data(contentsOf: fileURL)
            return try Document.loaded(from: data)
        } catch let error as SessionStoreError {
            throw error
        } catch {
            if isConfirmedMissing(error) {
                return nil
            }
            throw SessionStoreError.readFailed(code: (error as NSError).code)
        }
    }

    static func removeAbandonedTemporaries(in directory: URL) throws {
        let fm = FileManager.default
        let entries: [URL]
        do { entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch {
            if isConfirmedMissing(error) { return }
            throw error
        }
        for entry in entries where entry.lastPathComponent.hasPrefix(".rain-session-")
            && entry.lastPathComponent.hasSuffix(".tmp") {
            try fm.removeItem(at: entry)
        }
    }

    static func stage(_ data: Data, directory: URL, maximumEncodedBytes: Int) throws -> URL {
        if data.count > maximumEncodedBytes {
            throw SessionStoreError.oversize
        }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        } else {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let temp = directory.appendingPathComponent(".rain-session-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: temp)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        } catch {
            discard(temp)
            throw error
        }
        return temp
    }

    /// Mode 0600 is set on the staged file. Replacement publishes that metadata and
    /// does no further fallible work after the bytes are in place.
    static func publish(temp: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(
                destination,
                withItemAt: temp,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
        } else {
            try fm.moveItem(at: temp, to: destination)
        }
    }

    static func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Absent only for ENOENT or NSFileReadNoSuchFileError. Other failures stay errors.
    static func isConfirmedMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           ns.code == CocoaError.fileReadNoSuchFile.rawValue || ns.code == CocoaError.fileNoSuchFile.rawValue {
            return true
        }
        return ns.domain == NSPOSIXErrorDomain && ns.code == Int(POSIXError.ENOENT.rawValue)
    }
}

/// Sidecar publication precedes JSON publication. A crash between renames loses only
/// optional history: the digest rejects a mismatched pair. Older Rain ignores this file.
/// `session.json.folders` (mac-sidebar-folders F4): not bound to the session's bytes, so it
/// survives an older build rewriting `session.json`; matched to tabs by id on load.
private enum FoldersDisk {
    static func url(for session: URL) -> URL { session.appendingPathExtension("folders") }

    static func read(for session: URL) -> SessionFolders {
        let url = url(for: session)
        guard let data = try? Data(contentsOf: url) else { return SessionFolders() }
        if let folders = SessionFolders.decoded(data) { return folders }
        // A newer build's folders are kept aside rather than overwritten by this one.
        if SessionFolders.isNewer(data) {
            let aside = session.appendingPathExtension("folders-newer")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: url, to: aside)
        }
        return SessionFolders()
    }

    static func write(_ folders: SessionFolders, to session: URL) throws {
        let url = url(for: session)
        guard !folders.isEmpty else {
            do { try FileManager.default.removeItem(at: url) }
            catch { if !SessionDisk.isConfirmedMissing(error) { throw error } }
            return
        }
        let data = try folders.encoded()
        guard data.count <= SessionFolders.maximumBytes else { throw SessionStoreError.writeFailed(code: Int(EFBIG)) }
        if let current = try? Data(contentsOf: url), current == data { return }
        let temp = try SessionDisk.stage(data, directory: session.deletingLastPathComponent(), maximumEncodedBytes: SessionFolders.maximumBytes)
        defer { SessionDisk.discard(temp) }
        try SessionDisk.publish(temp: temp, to: url)
    }
}

/// Each tab's `WKWebView.interactionState`, which can hold a POSTed form's body in clear, so the
/// file is sealed (mac-session-state-at-rest D3): `SessionStateSeal`'s header and AES-GCM box
/// around the binary plist older Rain wrote plain. Without a key, nothing is kept (D4).
private enum InteractionStateDisk {
    private struct Envelope: Codable {
        let sessionDigest: Data
        let sessionStamp: Date?
        let states: [UUID: SessionInteractionState]
    }
    // Binary plist stores opaque bytes directly, without base64 expansion.
    private static let maximumBytes = SessionInteractionState.maximumTotalBytes + SessionSnapshot2.maximumEncodedBytes
        + 512 * 1024 + SessionStateSeal.overhead

    static func url(for session: URL) -> URL {
        session.appendingPathExtension("interaction-state")
    }

    static func read(for session: URL, expectedSessionData: Data? = nil, seal: SessionStateSeal?) -> [UUID: SessionInteractionState] {
        let sidecar = url(for: session)
        guard let size = try? FileManager.default.attributesOfItem(atPath: sidecar.path)[.size] as? NSNumber,
              size.intValue <= maximumBytes,
              let stored = try? Data(contentsOf: sidecar), stored.count <= maximumBytes else { return [:] }
        let legacy = SessionStateSeal.isPlain(stored)
        let plain = legacy ? stored : seal?.open(stored)
        let states = decoded(plain, for: session, expectedSessionData: expectedSessionData)
        if legacy { reseal(stored, matched: states != nil, at: sidecar, seal: seal) }
        return states ?? [:]
    }

    private static func decoded(_ plain: Data?, for session: URL, expectedSessionData: Data?) -> [UUID: SessionInteractionState]? {
        guard let plain,
              let envelope = try? PropertyListDecoder().decode(Envelope.self, from: plain),
              let sessionData = try? Data(contentsOf: session),
              envelope.sessionDigest == Data(SHA256.hash(data: expectedSessionData ?? sessionData)),
              let stamp = try? FileManager.default.attributesOfItem(atPath: session.path)[.modificationDate] as? Date,
              envelope.sessionStamp == stamp else { return nil }
        return SessionInteractionState.bounded(envelope.states)
    }

    /// Older Rain wrote the sidecar plain: it's read this once, then sealed in place with the
    /// same bytes, or removed when there's no key or it no longer matches its session (D5).
    private static func reseal(_ plain: Data, matched: Bool, at sidecar: URL, seal: SessionStateSeal?) {
        if matched, let sealed = try? seal?.seal(plain),
           let temp = try? SessionDisk.stage(sealed, directory: sidecar.deletingLastPathComponent(), maximumEncodedBytes: maximumBytes) {
            defer { SessionDisk.discard(temp) }
            if (try? SessionDisk.publish(temp: temp, to: sidecar)) != nil { return }
        }
        try? FileManager.default.removeItem(at: sidecar)
    }

    /// A plain sidecar a load couldn't use (its session missing or unreadable, or itself too
    /// large): sealed in place with a key, so a session kept for recovery keeps it, else removed.
    static func retirePlain(for session: URL, seal: SessionStateSeal?) {
        let sidecar = url(for: session)
        guard let handle = try? FileHandle(forReadingFrom: sidecar) else { return }
        let head = (try? handle.read(upToCount: 8)) ?? Data()
        try? handle.close()
        guard SessionStateSeal.isPlain(head) else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: sidecar.path)[.size] as? NSNumber)?.intValue
        if let size, size <= maximumBytes, let plain = try? Data(contentsOf: sidecar) {
            reseal(plain, matched: true, at: sidecar, seal: seal)
        } else {
            try? FileManager.default.removeItem(at: sidecar)
        }
    }

    static func write(_ states: [UUID: SessionInteractionState], sessionData: Data, sessionStamp: Date?, to session: URL,
                      seal: SessionStateSeal?) throws {
        let destination = url(for: session)
        let states = SessionInteractionState.bounded(states)
        let sealed: Data?
        if states.isEmpty {
            sealed = nil
        } else {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let plain = try encoder.encode(Envelope(sessionDigest: Data(SHA256.hash(data: sessionData)), sessionStamp: sessionStamp, states: states))
            // Sealed before staging: no temporary file holds the plaintext.
            sealed = try seal?.seal(plain)
        }
        guard let sealed else {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            return
        }
        let temp = try SessionDisk.stage(sealed, directory: destination.deletingLastPathComponent(), maximumEncodedBytes: maximumBytes)
        defer { SessionDisk.discard(temp) }
        try SessionDisk.publish(temp: temp, to: destination)
    }

    static func clear(profileID: UUID, for session: URL, seal: SessionStateSeal?) throws {
        let destination = url(for: session)
        guard FileManager.default.fileExists(atPath: destination.path) else { return }
        // Corrupt/mismatched sidecars are discarded as well, never preserved by Clear.
        let states = read(for: session, seal: seal).filter { $0.value.profileID != profileID }
        if states.isEmpty {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
        } else {
            let stamp = try FileManager.default.attributesOfItem(atPath: session.path)[.modificationDate] as? Date
            try write(states, sessionData: Data(contentsOf: session), sessionStamp: stamp, to: session, seal: seal)
        }
    }
}
