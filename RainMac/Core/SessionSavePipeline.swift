// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Serializes session-document submission so an older write cannot land after a newer document or a quit flush.
/// Construct only after a successful load. A corrupt load must leave this pipeline unused so the file stays untouched.
/// `SessionSavePipeline` is this pipeline bound to schema 1.
@MainActor
final class SessionSavePipelineOf<Document: SessionDocument> {
    private(set) var lastFailure: SessionStoreError?
    private(set) var isFinishing = false

    /// Called once per failed submit or flush. Not invoked again for that attempt.
    var onFailure: ((SessionStoreError) -> Void)?

    private let submitSnapshot: @MainActor (Document) async throws -> Void
    private let flushStore: @MainActor () async throws -> Void

    private var pending: Document?
    private var revision: UInt64 = 0
    private var worker: Task<Void, Never>?
    private var finishTask: Task<Void, Error>?
    private var finalizing = false

    convenience init(store: SessionStoreOf<Document>) {
        self.init(
            submit: { snapshot in
                try await store.schedule(snapshot)
            },
            flush: {
                try await store.flush()
            }
        )
    }

    init(
        submit: @escaping @MainActor (Document) async throws -> Void,
        flush: @escaping @MainActor () async throws -> Void
    ) {
        submitSnapshot = submit
        flushStore = flush
    }

    /// Keeps only the latest snapshot. Ignored once finishing has frozen the pipeline.
    func enqueue(_ snapshot: Document) {
        guard !isFinishing else { return }
        revision &+= 1
        pending = snapshot
        arm()
    }

    /// Unfreezes after a finished attempt so a later enqueue or finish can save again.
    func resume() {
        guard !finalizing else { return }
        isFinishing = false
        finishTask = nil
    }

    /// Freezes enqueue, waits for the current worker, submits `finalSnapshot`, then flushes.
    /// A second call joins the same attempt until `resume`. Success stays frozen. Failure stays frozen and throws.
    func finish(with finalSnapshot: Document) async throws {
        if let finishTask {
            try await finishTask.value
            return
        }
        finalizing = true
        isFinishing = true
        let task = Task<Void, Error> { @MainActor [weak self] in
            defer { self?.finalizing = false }
            try await self?.performFinish(finalSnapshot)
        }
        finishTask = task
        try await task.value
    }

    private func arm() {
        guard worker == nil, !isFinishing, pending != nil else { return }
        worker = Task { @MainActor [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while !isFinishing {
            guard let snapshot = pending else { break }
            let ticket = revision
            pending = nil
            do {
                try await submitSnapshot(snapshot)
                lastFailure = nil
            } catch {
                record(error)
                // `onFailure` may enqueue while this worker is still running.
                let currentRevision = revision
                let hasPending = pending != nil
                if isFinishing {
                    break
                }
                if currentRevision != ticket, hasPending {
                    continue
                }
                if currentRevision == ticket {
                    pending = snapshot
                }
                break
            }
        }
        worker = nil
    }

    private func performFinish(_ finalSnapshot: Document) async throws {
        while let current = worker {
            await current.value
        }
        pending = nil
        worker = nil
        do {
            try await submitSnapshot(finalSnapshot)
            lastFailure = nil
        } catch {
            throw record(error)
        }
        do {
            try await flushStore()
        } catch {
            throw record(error)
        }
    }

    @discardableResult
    private func record(_ error: Error) -> SessionStoreError {
        let failure = Document.storeError(error)
        lastFailure = failure
        onFailure?(failure)
        return failure
    }
}

/// Schema 1 pipeline. The app still names this type. Schema 2 uses `SessionSavePipelineOf<SessionSnapshot2>`.
typealias SessionSavePipeline = SessionSavePipelineOf<SessionSnapshot>
