// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels
import XCTest

final class URLNormalizerTests: XCTestCase {
    func testGoldenCases() {
        XCTAssertEqual(
            key("https://Bücher.Example/Path"),
            "https://bücher.example/Path"
        )
        XCTAssertEqual(
            key("https://[2001:DB8::1]/path"),
            "https://[2001:db8::1]/path"
        )
        XCTAssertEqual(
            key("https://example.com:8080/a"),
            "https://example.com:8080/a"
        )
        XCTAssertEqual(
            key("HTTPS://Example.COM:443/a"),
            "https://example.com/a"
        )
        XCTAssertEqual(
            key("http://Example.com:80/a"),
            "http://example.com/a"
        )
        XCTAssertEqual(key("https://example.com"), "https://example.com")
        XCTAssertEqual(key("https://example.com/"), "https://example.com/")
        XCTAssertNotEqual(key("https://example.com"), key("https://example.com/"))
        XCTAssertEqual(
            key("https://example.com/a%2Fb?Q=%3A#ZZ"),
            "https://example.com/a%2Fb?Q=%3A"
        )
    }

    private func key(_ string: String) -> String {
        URLNormalizer.dedupeKey(URL(string: string)!)
    }
}
