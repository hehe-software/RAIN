// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import XCTest
@testable import RainMac

final class DarkModePolicyTests: XCTestCase {
    func testBundledFixesArePresent() async {
        // Regression (2026-10-21): the global *.json ignore kept dark-fixes.json out of git,
        // and the loader silently fell back to an empty table.
        let bundled = await DarkModeFixes.load()
        XCTAssertNotNil(bundled.match(host: "www.darkreader.org"), "bundled dark-fixes.json missing or empty")
    }
}
