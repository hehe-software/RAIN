// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//  Production signposts. OSSignposter records only while Instruments is attached.
//

import Foundation
import OSLog

enum LaunchSignpost {
    struct Interval {
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "Launch")
    private static let poster = OSSignposter(logger: logger)

    static func begin(_ name: StaticString) -> Interval {
        Interval(name: name, state: poster.beginInterval(name))
    }

    static func end(_ interval: Interval) {
        poster.endInterval(interval.name, interval.state)
    }

    static func event(_ name: StaticString) {
        poster.emitEvent(name)
    }
}
