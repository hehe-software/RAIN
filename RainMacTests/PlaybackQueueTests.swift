// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

final class PlaybackQueueTests: XCTestCase {
    func testRepeatOffAllAndOne() {
        let ids = [UUID(), UUID(), UUID()]
        var queue = PlaybackQueue()
        queue.order = ids

        XCTAssertEqual(queue.repeatMode, .off)
        XCTAssertEqual(queue.next(after: ids[0]), ids[1])
        XCTAssertNil(queue.next(after: ids[2]))
        XCTAssertNil(queue.previous(before: ids[0]))
        XCTAssertEqual(queue.previous(before: ids[2]), ids[1])

        queue.cycleRepeatMode()
        XCTAssertEqual(queue.repeatMode, .all)
        XCTAssertEqual(queue.next(after: ids[2]), ids[0])
        XCTAssertEqual(queue.previous(before: ids[0]), ids[2])

        queue.cycleRepeatMode()
        XCTAssertEqual(queue.repeatMode, .one)
        XCTAssertEqual(queue.next(after: ids[0]), ids[1])
        XCTAssertNotEqual(queue.next(after: ids[1]), ids[1])
        XCTAssertNil(queue.next(after: ids[2]))
        XCTAssertNil(queue.previous(before: ids[0]))

        queue.cycleRepeatMode()
        XCTAssertEqual(queue.repeatMode, .off)
    }

    func testShufflePlaysEachIdOnceAndKeepsStoredOrder() {
        let ids = (0..<6).map { _ in UUID() }
        var queue = PlaybackQueue()
        queue.order = ids
        let current = ids[3]
        queue.setShuffle(true, currentID: current)

        XCTAssertTrue(queue.isShuffle)
        XCTAssertEqual(queue.playbackOrder.first, current)
        XCTAssertEqual(queue.playbackOrder.count, ids.count)
        XCTAssertEqual(Set(queue.playbackOrder), Set(ids))
        XCTAssertEqual(queue.order, ids)

        var seen: [UUID] = []
        var cursor: UUID? = current
        while let id = cursor {
            XCTAssertFalse(seen.contains(id))
            seen.append(id)
            cursor = queue.next(after: id)
        }
        XCTAssertEqual(seen.count, ids.count)
        XCTAssertEqual(Set(seen), Set(ids))

        queue.setShuffle(false, currentID: current)
        XCTAssertFalse(queue.isShuffle)
        XCTAssertNil(queue.shuffledOrder)
        XCTAssertEqual(queue.playbackOrder, ids)
        XCTAssertEqual(queue.order, ids)
    }

    func testReplaceOrderKeepsExistingShuffleAndAppendsNewIds() {
        let ids = [UUID(), UUID(), UUID()]
        var queue = PlaybackQueue()
        queue.order = ids
        queue.setShuffle(true, currentID: ids[0])
        let shuffled = queue.playbackOrder
        let added = UUID()
        queue.replaceOrder(ids + [added])
        XCTAssertEqual(Array(queue.playbackOrder.dropLast()), shuffled)
        XCTAssertEqual(queue.playbackOrder.last, added)
        XCTAssertEqual(queue.order, ids + [added])
    }

    func testPreviousAtTheStart() {
        let ids = [UUID(), UUID(), UUID()]
        var queue = PlaybackQueue()
        queue.order = ids

        queue.repeatMode = .off
        XCTAssertNil(queue.previous(before: ids[0]))
        queue.repeatMode = .one
        XCTAssertNil(queue.previous(before: ids[0]))
        queue.repeatMode = .all
        XCTAssertEqual(queue.previous(before: ids[0]), ids[2])
    }
}
