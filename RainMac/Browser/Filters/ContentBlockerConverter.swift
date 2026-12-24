// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//
//  ContentBlockerConverter.swift
//  Rain
//

import Foundation
import RainAdblockFFI

nonisolated enum ContentBlockerConverter {
    static func convert(listText: String) -> (json: String, ruleCount: Int)? {
        var count: UInt32 = 0
        let ptr = listText.withCString {
            rain_adblock_convert_to_content_blocking($0, listText.utf8.count, &count)
        }
        guard let ptr else { return nil }
        defer { rain_adblock_free_string(ptr) }
        return (String(cString: ptr), Int(count))
    }

    static var engineVersion: String {
        String(cString: rain_adblock_version())
    }
}
