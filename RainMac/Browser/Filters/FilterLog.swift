// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import OSLog

enum FilterLog {
    static func log(_ category: String, _ message: String) {
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: category)
            .log("\(message, privacy: .public)")
    }
}
