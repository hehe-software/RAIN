// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

@MainActor
final class ProtectionGateTests: XCTestCase {
    private var directory: URL!
    private var store: WKContentRuleListStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-protection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("rules", isDirectory: true)
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        store = try XCTUnwrap(WKContentRuleListStore(url: storeURL))
    }

    override func tearDownWithError() throws {
        store = nil
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testMissingMalformedAndEmptyBaselinesFail() async throws {
        let missing = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        do {
            _ = try await missing.load()
            XCTFail("missing lists were accepted")
        } catch let error as ProtectionError {
            guard case .missing = error else {
                XCTFail("expected missing, got \(error)")
                return
            }
        }

        try write("not-json", blockJSON(filter: "ok"))
        let malformed = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        do {
            _ = try await malformed.load()
            XCTFail("malformed list was accepted")
        } catch is ProtectionError {
        } catch {
            XCTFail("unexpected \(error)")
        }

        try write("[]", blockJSON(filter: "keep"))
        let empty = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        do {
            _ = try await empty.load()
            XCTFail("empty list was accepted")
        } catch let error as ProtectionError {
            guard case .invalid = error else {
                XCTFail("expected invalid, got \(error)")
                return
            }
        }

        let hideOnly = """
        [{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":"#x"}}]
        """
        try hideOnly.write(to: directory.appendingPathComponent("easylist.json"), atomically: true, encoding: .utf8)
        let noBlock = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        do {
            _ = try await noBlock.load()
            XCTFail("list without a block action was accepted")
        } catch is ProtectionError {
        }
    }

    private func stepConcurrentLoadAndRetryShareOneInstall() async throws {
        
        try write(blockJSON(filter: "one"), blockJSON(filter: "two"))
        let gate = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        let first = Task { try await gate.load() }
        let second = Task { try await gate.load() }
        let retried = Task { try await gate.retry() }
        let lists = try await [first.value, second.value, retried.value]
        for list in lists {
            XCTAssertEqual(list.count, 2)
        }
        let compiled = gate.compilationCount
        XCTAssertEqual(compiled, 2)
        _ = try await gate.retry()
        let compiledAgain = gate.compilationCount
        XCTAssertEqual(compiledAgain, 2)
    }

    func testUnchangedRulesAreReusedAndFailedReplacementKeepsThem() async throws {
        let easy = blockJSON(filter: "listed")
        let privacy = blockJSON(filter: "pixel")
        try write(easy, privacy)
        let gate = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        let first = try await gate.load()
        XCTAssertEqual(first.count, 2)
        let compiled = gate.compilationCount
        XCTAssertEqual(compiled, 2)

        let cached = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        let again = try await cached.load()
        XCTAssertEqual(again.count, 2)
        let compiledAgain = cached.compilationCount
        XCTAssertEqual(compiledAgain, 0)

        let easyID = ProtectionGate.cacheIdentifier(name: "easylist", contents: Data(easy.utf8))
        let privacyID = ProtectionGate.cacheIdentifier(name: "easyprivacy", contents: Data(privacy.utf8))
        try "[]".write(to: directory.appendingPathComponent("easylist.json"), atomically: true, encoding: .utf8)
        let replacement = ProtectionGate(resourceDirectory: directory, ruleStore: store)
        do {
            _ = try await replacement.load()
            XCTFail("bad replacement was activated")
        } catch is ProtectionError {
        }
        let compiledReplacement = replacement.compilationCount
        XCTAssertEqual(compiledReplacement, 0)
        let keptEasy = await lookup(easyID)
        let keptPrivacy = await lookup(privacyID)
        XCTAssertNotNil(keptEasy)
        XCTAssertNotNil(keptPrivacy)
    
        try await stepConcurrentLoadAndRetryShareOneInstall()
}

    func testShippedListsCompileAndBlockOnLoopback() async throws {
        executionTimeAllowance = 300
        let root = try XCTUnwrap(Bundle.main.resourceURL)
        let candidates = [
            root.appendingPathComponent("Browser/Resources/first-run"),
            root.appendingPathComponent("Resources/first-run"),
            root.appendingPathComponent("first-run"),
        ]
        let bundled = try XCTUnwrap(candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("easylist.json").path)
                && FileManager.default.fileExists(atPath: $0.appendingPathComponent("easyprivacy.json").path)
        })
        let gate = ProtectionGate(resourceDirectory: bundled, ruleStore: store)
        let started = Date()
        let lists = try await gate.load()
        XCTAssertEqual(lists.count, 2)
        let compiled = gate.compilationCount
        XCTAssertEqual(compiled, 2)
        let second = try await gate.load()
        XCTAssertEqual(second.count, 2)
        let compiledAgain = gate.compilationCount
        XCTAssertEqual(compiledAgain, 2, "unchanged shipped lists compiled again in \(Date().timeIntervalSince(started))s")

        let server = try LoopbackFixture()
        defer { server.stop() }
        let page = "http://127.0.0.1:\(server.port)/"
        let configuration = BrowserRuntime.makeWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        for list in lists {
            configuration.userContentController.add(list)
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        let navigation = NavigationWaiter()
        webView.navigationDelegate = navigation
        let finished = expectation(description: "page")
        navigation.finish = { finished.fulfill() }
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: page))))
        await fulfillment(of: [finished], timeout: 30)
        let snapshot = try await webView.evaluateJavaScript(
            """
            JSON.stringify({
              ok: window.__ok === true,
              ad: window.__ad === true,
              adDisplay: getComputedStyle(document.getElementById('AC_ad')).display,
              keepDisplay: getComputedStyle(document.getElementById('keep')).display
            })
            """
        ) as? String
        let body = try XCTUnwrap(snapshot?.data(using: .utf8))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(parsed["ok"] as? Bool, true)
        XCTAssertEqual(parsed["ad"] as? Bool, false)
        XCTAssertEqual(parsed["adDisplay"] as? String, "none")
        XCTAssertEqual(parsed["keepDisplay"] as? String, "block")
        XCTAssertEqual(server.adRequests, 0)
        XCTAssertGreaterThan(server.okRequests, 0)
        _ = webView
    }

    private func write(_ easylist: String, _ easyprivacy: String) throws {
        try easylist.write(to: directory.appendingPathComponent("easylist.json"), atomically: true, encoding: .utf8)
        try easyprivacy.write(to: directory.appendingPathComponent("easyprivacy.json"), atomically: true, encoding: .utf8)
    }

    private func blockJSON(filter: String) -> String {
        #"[{"trigger":{"url-filter":"\#(filter)"},"action":{"type":"block"}}]"#
    }

    private func lookup(_ identifier: String) async -> WKContentRuleList? {
        let store = store
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                store?.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                    continuation.resume(returning: list)
                }
            }
        }
    }
}

private final class NavigationWaiter: NSObject, WKNavigationDelegate {
    var finish: (() -> Void)?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish?()
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish?()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish?()
    }
}

/// Serves one page, one allowed script, and one EasyList-matching script on 127.0.0.1.
private final class LoopbackFixture: @unchecked Sendable {
    let port: UInt16
    private var okCount = 0
    private var adCount = 0
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false

    var okRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return okCount
    }

    var adRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return adCount
    }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
        }
        var boundAddr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        self.fd = fd
        port = UInt16(bigEndian: boundAddr.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        if already { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    private func serve() {
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { return }
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = read(client, &buffer, buffer.count)
            let request = count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : ""
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let response: String
            if path.contains("ad_pos=") {
                lock.lock()
                adCount += 1
                lock.unlock()
                response = Self.payload("application/javascript", "window.__ad=true")
            } else if path.contains("ok.js") {
                lock.lock()
                okCount += 1
                lock.unlock()
                response = Self.payload("application/javascript", "window.__ok=true")
            } else {
                response = Self.payload("text/html", """
                <!doctype html><html><body>
                <div id="AC_ad" style="display:block">ad</div>
                <div id="keep" style="display:block">keep</div>
                <script src="/ok.js"></script>
                <script src="/ad_pos=1.js"></script>
                </body></html>
                """)
            }
            _ = response.withCString { write(client, $0, strlen($0)) }
            close(client)
        }
    }

    private static func payload(_ type: String, _ body: String) -> String {
        "HTTP/1.0 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }
}
