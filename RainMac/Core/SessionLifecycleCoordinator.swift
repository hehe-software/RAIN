// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// When a normal session may be restored, edited, or published.
/// The coordinator owns its load, apply, and capture closures. Callers weakly capture the workspace.
/// It does not present UI, choose file paths, or tear the process down: a successful
/// `prepareToQuit()` stays frozen so the app can terminate, and a failed launch stays on the original file.
/// `SessionLifecycleCoordinator` is this coordinator bound to schema 1.
@MainActor
final class SessionLifecycleCoordinatorOf<Document: SessionDocument> {
    enum Phase: Equatable, Sendable {
        case loading
        case writable
        case preservingOriginal
        case terminating
    }

    private(set) var phase: Phase = .loading
    private(set) var lastFailure: SessionStoreError?
    var onFailure: ((SessionStoreError) -> Void)?

    /// False while launching or quitting. True once the session is writable or the original file is being left untouched.
    var canMutate: Bool {
        !isQuitting && (phase == .writable || phase == .preservingOriginal)
    }

    private let loadSnapshot: @MainActor () async throws -> Document?
    private let makePipeline: @MainActor () -> SessionSavePipelineOf<Document>
    private let applyInitial: @MainActor (Document?) throws -> Void
    private let captureSnapshot: @MainActor () throws -> Document

    private var pipeline: SessionSavePipelineOf<Document>?
    private var didBindPipeline = false
    private var bootstrapTask: Task<Void, Never>?
    private var quitTask: Task<Void, Error>?
    private var captureTask: Task<Void, Never>?
    private var isQuitting = false
    private var acceptsSaves = false
    private var changeTicket: UInt64 = 0
    private var deliveredTicket: UInt64 = 0

    init(
        store: SessionStoreOf<Document>,
        applyInitial: @escaping @MainActor (Document?) throws -> Void,
        capture: @escaping @MainActor () throws -> Document
    ) {
        self.loadSnapshot = { try await store.load() }
        self.makePipeline = { SessionSavePipelineOf(store: store) }
        self.applyInitial = applyInitial
        self.captureSnapshot = capture
    }

    init(
        load: @escaping @MainActor () async throws -> Document?,
        pipeline: SessionSavePipelineOf<Document>,
        applyInitial: @escaping @MainActor (Document?) throws -> Void,
        capture: @escaping @MainActor () throws -> Document
    ) {
        self.loadSnapshot = load
        self.pipeline = pipeline
        self.makePipeline = { pipeline }
        self.applyInitial = applyInitial
        self.captureSnapshot = capture
    }

    /// Shared bootstrap. A second caller waits for the same load and apply; nothing is loaded from `init`.
    func start() async {
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.bootstrap()
        }
        bootstrapTask = task
        await task.value
    }

    /// Coalesces into one capture on a later main-actor turn. The snapshot is read then, not here.
    func stateChanged() {
        changeTicket &+= 1
        armCapture()
    }

    /// Freezes edits immediately. Duplicate callers share one capture and flush.
    /// Failure restores the phase from before this attempt and leaves the pipeline able to save again.
    func prepareToQuit() async throws {
        if let quitTask {
            try await quitTask.value
            return
        }
        isQuitting = true
        deliveredTicket = changeTicket
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else {
                throw SessionStoreError.cancelled
            }
            try await self.runQuit()
        }
        quitTask = task
        try await task.value
    }

    private func bootstrap() async {
        let snapshot: Document?
        do {
            snapshot = try await loadSnapshot()
        } catch {
            failLaunch(Self.normalizeRead(error))
            return
        }
        do {
            try applyInitial(snapshot)
        } catch {
            failLaunch(Self.normalizeRead(error))
            return
        }
        // stateChanged during apply is part of restoration, not a new edit.
        deliveredTicket = changeTicket
        acceptsSaves = true
        phase = .writable
    }

    private func failLaunch(_ error: SessionStoreError) {
        deliveredTicket = changeTicket
        phase = .preservingOriginal
        record(error)
    }

    private func performScheduledCapture() {
        captureTask = nil
        let ticket = changeTicket
        guard acceptsSaves, !isQuitting, phase == .writable, ticket != deliveredTicket else {
            return
        }
        deliveredTicket = ticket
        do {
            let snapshot = try captureSnapshot()
            savingPipeline().enqueue(snapshot)
        } catch {
            record(Self.normalizeWrite(error))
        }
        if changeTicket != deliveredTicket, acceptsSaves, !isQuitting, phase == .writable {
            armCapture()
        }
    }

    private func armCapture() {
        guard captureTask == nil else { return }
        captureTask = Task { @MainActor [weak self] in
            await Task.yield()
            self?.performScheduledCapture()
        }
    }

    private func runQuit() async throws {
        await start()
        let baseline = phase
        phase = .terminating
        do {
            try await persistQuit(from: baseline)
        } catch {
            abortQuit(restoring: baseline)
            throw error
        }
    }

    private func persistQuit(from baseline: Phase) async throws {
        guard baseline == .writable else { return }
        let snapshot: Document
        do {
            snapshot = try captureSnapshot()
        } catch {
            let failure = Self.normalizeWrite(error)
            record(failure)
            throw failure
        }
        try await savingPipeline().finish(with: snapshot)
        lastFailure = nil
    }

    /// Runs before the quit task finishes, so a waiter can start another attempt without joining this failure.
    private func abortQuit(restoring baseline: Phase) {
        pipeline?.resume()
        phase = baseline
        isQuitting = false
        quitTask = nil
    }

    private func savingPipeline() -> SessionSavePipelineOf<Document> {
        let pipeline = self.pipeline ?? makePipeline()
        self.pipeline = pipeline
        if !didBindPipeline {
            didBindPipeline = true
            pipeline.onFailure = { [weak self] error in
                self?.observePipelineFailure(error)
            }
        }
        return pipeline
    }

    private func observePipelineFailure(_ error: SessionStoreError) {
        lastFailure = error
        onFailure?(error)
    }

    private func record(_ error: SessionStoreError) {
        lastFailure = error
        onFailure?(error)
    }

    /// Load and apply are reads. `storeError` reports an unknown error as a write, so that code becomes `readFailed`.
    private static func normalizeRead(_ error: Error) -> SessionStoreError {
        let mapped = Document.storeError(error)
        if case .writeFailed(let code) = mapped {
            return .readFailed(code: code)
        }
        return mapped
    }

    private static func normalizeWrite(_ error: Error) -> SessionStoreError {
        Document.storeError(error)
    }
}

/// Schema 1 coordinator. The app still names this type.
/// Schema 2 uses `SessionLifecycleCoordinatorOf<SessionSnapshot2>`.
typealias SessionLifecycleCoordinator = SessionLifecycleCoordinatorOf<SessionSnapshot>
