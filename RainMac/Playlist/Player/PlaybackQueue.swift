// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Folder order plus one session of shuffle and repeat. Shuffle never
/// rewrites the stored folder order.
enum PlaybackRepeatMode: Equatable, Sendable {
    case off
    case all
    case one
}

struct PlaybackQueue: Equatable, Sendable {
    var folderID: UUID = PlaylistFolder.defaultID
    var order: [UUID] = []
    var shuffledOrder: [UUID]?
    var isShuffle = false
    var repeatMode: PlaybackRepeatMode = .off

    var playbackOrder: [UUID] { shuffledOrder ?? order }

    mutating func setShuffle(_ on: Bool, currentID: UUID?) {
        guard isShuffle != on else { return }
        isShuffle = on
        guard on else {
            shuffledOrder = nil
            return
        }
        var shuffled = order.shuffled()
        if let currentID, let index = shuffled.firstIndex(of: currentID), index != 0 {
            shuffled.remove(at: index)
            shuffled.insert(currentID, at: 0)
        }
        shuffledOrder = shuffled
    }

    mutating func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    /// Keeps the current shuffle cycle, drops missing ids, and appends new ones.
    mutating func replaceOrder(_ newOrder: [UUID]) {
        order = newOrder
        guard isShuffle else {
            shuffledOrder = nil
            return
        }
        var kept = (shuffledOrder ?? []).filter { newOrder.contains($0) }
        let added = newOrder.filter { !kept.contains($0) }
        kept.append(contentsOf: added)
        shuffledOrder = kept
    }

    func next(after id: UUID) -> UUID? {
        let list = playbackOrder
        guard !list.isEmpty else { return nil }
        guard let index = list.firstIndex(of: id) else { return list.first }
        if index + 1 < list.count { return list[index + 1] }
        switch repeatMode {
        case .all: return list.first
        case .off, .one: return nil
        }
    }

    func previous(before id: UUID) -> UUID? {
        let list = playbackOrder
        guard !list.isEmpty else { return nil }
        guard let index = list.firstIndex(of: id) else { return list.last }
        if index > 0 { return list[index - 1] }
        switch repeatMode {
        case .all: return list.last
        case .off, .one: return nil
        }
    }
}
