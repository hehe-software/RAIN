// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Security
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class WebAuthnProbeTests: XCTestCase {
    func testPlatformAuthenticatorAndConditionalMediationProbe() async throws {
        let server = try PlaylistFixtureServer()
        server.setRoutes(["/probe": "<title>WebAuthn fixture</title>"])
        defer { server.stop() }
        let configuration = BrowserRuntime.makeWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        defer { view.stopLoading() }
        view.load(URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/probe")!))
        for _ in 0..<300 {
            if !view.isLoading && view.url?.path == "/probe" { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let results = try await view.callAsyncJavaScript("""
        const credential = globalThis.PublicKeyCredential;
        return {
          platform: credential ? await credential.isUserVerifyingPlatformAuthenticatorAvailable() : false,
          conditional: credential?.isConditionalMediationAvailable ? await credential.isConditionalMediationAvailable() : false
        };
        """, arguments: [:], in: nil, contentWorld: .page)
        let result = try XCTUnwrap(results as? [String: Bool])
        let entitlement = "com.apple.developer.web-browser.public-key-credential"
        let entitled: Bool
        if let task = SecTaskCreateFromSelf(nil) {
            entitled = (SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) as? Bool) == true
        } else { entitled = false }
        let platform = try XCTUnwrap(result["platform"])
        let conditional = try XCTUnwrap(result["conditional"])
        XCTContext.runActivity(named: "Signed host WebAuthn availability") { activity in
            let attachment = XCTAttachment(string: "browser entitlement=\(entitled); platform authenticator=\(platform); conditional mediation=\(conditional)")
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
        if entitled { XCTAssertTrue(platform, "An entitled browser must expose the platform authenticator") }
    }
}
