// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Schedules the sleep timer. Tests advance a manual clock instead of waiting.
@MainActor
protocol PlaybackScheduling: AnyObject {
    @discardableResult
    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> UUID
    func cancel(_ token: UUID)
}

@MainActor
final class SystemPlaybackScheduler: PlaybackScheduling {
    private var work: [UUID: DispatchWorkItem] = [:]

    @discardableResult
    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.work[id] = nil
                action()
            }
        }
        work[id] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return id
    }

    func cancel(_ token: UUID) {
        work[token]?.cancel()
        work[token] = nil
    }
}

/// Fires due actions when `advance(by:)` crosses their deadline.
@MainActor
final class ManualPlaybackScheduler: PlaybackScheduling {
    private var now: TimeInterval = 0
    private var pending: [UUID: (due: TimeInterval, action: @MainActor () -> Void)] = [:]

    @discardableResult
    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        pending[id] = (now + seconds, action)
        return id
    }

    func cancel(_ token: UUID) {
        pending[token] = nil
    }

    func advance(by seconds: TimeInterval) {
        guard seconds > 0 else { return }
        now += seconds
        let due = pending
            .filter { $0.value.due <= now }
            .sorted { $0.value.due < $1.value.due }
        for (id, entry) in due {
            guard pending[id] != nil else { continue }
            pending[id] = nil
            entry.action()
        }
    }
}
