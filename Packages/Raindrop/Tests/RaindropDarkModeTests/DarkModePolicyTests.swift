// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RaindropDarkMode

final class DarkModePolicyTests: XCTestCase {
    func testFixDomainWalkAndWildcardSpecificity() {
        let fixes = DarkModeFixes(fixes: [
            "example.com": ["id": "parent"], "news.example.com": ["id": "news"],
            "www.other.org": ["id": "www"], "*.wild.*": ["id": "broad"],
            "*.specific.wild.*": ["id": "specific"]
        ])
        for (host, expected) in [
            ("WWW.EXAMPLE.COM.", "parent"), ("deep.news.example.com", "news"),
            ("deep.other.org", "www"), ("a.specific.wild.net", "specific"),
            ("www.a.wild.net.", "broad"), ("unmatched.org", nil), ("", nil)
        ] {
            XCTAssertEqual((fixes.match(host: host) as? [String: String])?["id"], expected, host)
        }
    }
    func testStylesheetHostAndConnectedAddressBoundary() {
        let refusedHosts = ["localhost", "localhost.", "printer", "printer.local", "a.internal", "a.home.arpa", "home.arpa",
                            "a.localhost", "127.0.0.1", "2130706433", "127.1", "0x7f000001", "0x7f.0.0.1", "0177.0.0.1", ".example.com", "example.com..", "[::1]", "[::ffff:127.0.0.1]"]
        for host in refusedHosts {
            XCTAssertFalse(DarkModeStylesheetPolicy.allows(url: URL(string: "https://\(host)/a.css")!), host)
        }
        for raw in ["http://example.com/a.css", "file:///a.css", "https://user:pass@example.com/a.css"] {
            XCTAssertFalse(DarkModeStylesheetPolicy.allows(url: URL(string: raw)!), raw)
        }
        XCTAssertTrue(DarkModeStylesheetPolicy.allows(url: URL(string: "https://cdn.example.com/a.css")!))
        let refusedAddresses = ["0.0.0.0", "0.255.1.1", "10.0.0.1", "127.0.0.1", "100.64.0.1", "100.127.255.254",
            "169.254.1.1", "172.16.0.1", "172.31.255.254", "192.168.1.1", "224.0.0.1", "239.1.1.1", "255.255.255.255",
            "192.0.0.1", "192.0.2.1", "198.18.0.1", "198.51.100.1", "203.0.113.1", "240.0.0.1",
            "::ffff:192.0.0.1", "::ffff:192.0.2.1", "::ffff:198.18.0.1", "::ffff:198.51.100.1", "::ffff:203.0.113.1", "::ffff:240.0.0.1",
            "2001::1", "2001:2::1", "2001:db8::1", "2002::1", "64:ff9b::1", "64:ff9b:1::1", "100::1",
            "fc00::1", "fdff::1", "fe80::1", "febf::1", "::1", "::", "ff02::1",
            "::ffff:127.0.0.1", "::ffff:10.1.1.1", "::ffff:100.64.0.1", "::ffff:169.254.0.1",
            "::ffff:172.16.0.1", "::ffff:192.168.0.1", "::ffff:0.0.0.0", "::ffff:224.0.0.1", "invalid"]
        for address in refusedAddresses { XCTAssertFalse(DarkModeStylesheetPolicy.isPublic(address: address), address) }
        XCTAssertFalse(DarkModeStylesheetPolicy.isPublic(address: nil))
        for address in ["8.8.8.8", "1.1.1.1", "100.63.255.254", "100.128.0.1", "172.15.255.254", "172.32.0.1",
                        "2606:4700:4700::1111", "::ffff:8.8.8.8"] {
            XCTAssertTrue(DarkModeStylesheetPolicy.isPublic(address: address), address)
        }
    }
}
