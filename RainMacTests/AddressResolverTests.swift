// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

final class AddressResolverTests: XCTestCase {
    func testWhitespaceQueryIsEscapedForTheChosenEngine() {
        let google = AddressResolver.resolve("  a&b=c d  ", engine: .google)
        XCTAssertEqual(google?.host(), "www.google.com")
        XCTAssertEqual(google?.path, "/search")
        let items = URLComponents(url: google!, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items, [URLQueryItem(name: "q", value: "a&b=c d")])
        XCTAssertTrue(google?.absoluteString.contains("a%26b%3Dc%20d") == true)

        let start = AddressResolver.resolve("cats & dogs", engine: .startpage)
        let startItems = URLComponents(url: start!, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(startItems?.first?.name, "query")
        XCTAssertEqual(startItems?.first?.value, "cats & dogs")
        XCTAssertEqual(start?.host(), "www.startpage.com")
    }

    func testLocationVersusSearchAmbiguity() {
        XCTAssertNil(AddressResolver.resolve("   \n", engine: .bing))
        XCTAssertEqual(
            AddressResolver.resolve("localhost:8080/a b", engine: .google)?.host(),
            "www.google.com"
        )
        // Regression: a typed dev server got https:// and failed. Local
        // hosts get http://, every other bare host https:// (mac-certificate-warnings).
        XCTAssertEqual(
            AddressResolver.resolve("localhost:8080/docs", engine: .bing)?.absoluteString,
            "http://localhost:8080/docs"
        )
        XCTAssertEqual(
            AddressResolver.resolve("127.0.0.1", engine: .duckDuckGo)?.absoluteString,
            "http://127.0.0.1"
        )
        XCTAssertEqual(AddressResolver.resolve("[::1]:3000", engine: .google)?.absoluteString, "http://[::1]:3000")
        XCTAssertEqual(AddressResolver.location("api.localhost:5173")?.scheme, "http")
        XCTAssertEqual(AddressResolver.location("jira.corp.local")?.scheme, "https", "company .local hosts keep https")
        XCTAssertEqual(AddressResolver.resolve("[draft]", engine: .google)?.host(), "www.google.com")
        XCTAssertEqual(AddressResolver.location("example.com")?.scheme, "https")
        XCTAssertEqual(AddressResolver.location("10.0.0.1.example.com")?.scheme, "https")
        XCTAssertEqual(AddressResolver.resolve("https://localhost:8443", engine: .google)?.scheme, "https")
        XCTAssertEqual(AddressResolver.resolve("http://", engine: .google)?.host(), "www.google.com")
        XCTAssertEqual(
            AddressResolver.resolve("https://example.com/a?q=1#f", engine: .bing)?.absoluteString,
            "https://example.com/a?q=1#f"
        )
        XCTAssertEqual(AddressResolver.resolve("http://example.com", engine: .google)?.scheme, "http")
        XCTAssertEqual(AddressResolver.hostForDisplay(URL(string: "https://www.Example.com/x")), "Example.com")
        XCTAssertEqual(AddressResolver.hostForDisplay(nil), "")
    }
}
