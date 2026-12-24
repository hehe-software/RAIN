// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation
import WebKit

/// One explicit website-data store. Clearing stays alive if Settings closes, and Quit can drain it.
@MainActor
@Observable
final class WebsiteDataController {
    enum Failure: Error {
        case suspended
    }

    private(set) var isClearing = false
    private(set) var isSuspended = false
    private(set) var completedRevision: UInt64 = 0
    /// A privacy preflight can fail before WebKit removal is admitted.
    private(set) var failedRevision: UInt64 = 0

    func noteClearFailure() { failedRevision &+= 1 }

    private let remove: @MainActor () async -> Void
    /// When set, `beginClear(store:)` calls this instead of `WKWebsiteDataStore.removeData`. Tests record the store.
    private let removeStore: (@MainActor (WKWebsiteDataStore) async -> Void)?
    /// One worker per admitted store. The controller's own `remove` uses `ObjectIdentifier(self)`.
    private var admissions: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(
        remove: @escaping @MainActor () async -> Void,
        removeStore: (@MainActor (WKWebsiteDataStore) async -> Void)? = nil
    ) {
        self.remove = remove
        self.removeStore = removeStore
    }

    /// Retains `store` for the life of this controller, including an in-flight removal.
    /// `removeData` reports completion only; it has no error callback.
    convenience init(store: WKWebsiteDataStore) {
        self.init { @MainActor in
            await Self.removeAll(from: store)
        }
    }

    /// Starts or joins the in-flight removal of this controller's own store.
    /// The returned task only waits; cancelling it leaves the worker running.
    func beginClear() throws -> Task<Void, Never> {
        try admit(key: ObjectIdentifier(self)) { await self.remove() }
    }

    /// Starts or joins a removal of `store`. A different store admitted while this one runs is its own operation.
    func beginClear(store: WKWebsiteDataStore) throws -> Task<Void, Never> {
        let removeStore = self.removeStore
        return try admit(key: ObjectIdentifier(store)) {
            if let removeStore {
                await removeStore(store)
            } else {
                await Self.removeAll(from: store)
            }
        }
    }

    private static func removeAll(from store: WKWebsiteDataStore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.removeData(
                ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                modifiedSince: Date.distantPast,
                completionHandler: { continuation.resume() }
            )
        }
    }

    private func admit(key: ObjectIdentifier, _ remove: @escaping @MainActor () async -> Void) throws -> Task<Void, Never> {
        guard !isSuspended else { throw Failure.suspended }
        let worker: Task<Void, Never>
        if let existing = admissions[key] {
            worker = existing
        } else {
            isClearing = true
            let started = Task { @MainActor in
                await remove()
                self.admissions[key] = nil
                self.completedRevision += 1
                self.isClearing = !self.admissions.isEmpty
            }
            admissions[key] = started
            worker = started
        }
        return Task { @MainActor in
            await worker.value
        }
    }

    func suspend() {
        isSuspended = true
    }

    func resume() {
        isSuspended = false
    }

    /// Freezes admission, then waits for every clear that was already accepted.
    func suspendAndDrain() async {
        suspend()
        let pending = Array(admissions.values)
        for worker in pending {
            await worker.value
        }
    }
}
