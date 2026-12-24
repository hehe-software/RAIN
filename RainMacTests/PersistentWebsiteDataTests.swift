// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit
import XCTest
@testable import RainMac

/// On-disk cookie, localStorage, and IndexedDB removal for one disposable named store.
/// The private nonpersistent store is a comparison only. No other WebKit profile is enumerated or removed.
@MainActor
final class PersistentWebsiteDataTests: XCTestCase {
    private var storeID: UUID?
    private var namedStore: WKWebsiteDataStore?
    private var privateStore: WKWebsiteDataStore?
    private var normalView: WKWebView?
    private var privateView: WKWebView?
    private var waiter: NavigationWaiter?
    private var controller: WebsiteDataController?
    private var server: LoopbackPage?

    override func tearDown() async throws {
        autoreleasepool {
            normalView?.stopLoading()
            privateView?.stopLoading()
            normalView?.navigationDelegate = nil
            privateView?.navigationDelegate = nil
            normalView = nil
            privateView = nil
            waiter = nil
            controller = nil
            namedStore = nil
            privateStore = nil
        }
        server?.stop()
        server = nil
        if let storeID {
            var removeError: Error?
            for attempt in 0..<10 {
                let done = expectation(description: "remove named website data store \(attempt)")
                let box = ErrorBox()
                WKWebsiteDataStore.remove(forIdentifier: storeID) { error in
                    box.error = error
                    box.didComplete = true
                    done.fulfill()
                }
                await fulfillment(of: [done], timeout: 10)
                guard box.didComplete else {
                    throw FixtureError.navigation("named store removal timed out")
                }
                if box.error == nil {
                    removeError = nil
                    break
                }
                removeError = box.error
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            self.storeID = nil
            if let removeError {
                throw removeError
            }
        }
        try await super.tearDown()
    }

    func testNamedPersistentStoreClearRemovesSeededStorageAndKeepsPrivateStore() async throws {
        executionTimeAllowance = 60
        let token = UUID().uuidString.lowercased()
        let cookieName = "rain_cookie"
        let storageKey = "rain_local"
        let dbName = "rain_db"
        let storeName = "rain_rows"
        let recordKey = "rain_key"
        let normalCookie = "normal-cookie-\(token)"
        let privateCookie = "private-cookie-\(token)"
        let normalStorage = "normal-storage-\(token)"
        let privateStorage = "private-storage-\(token)"
        let normalRecord = "normal-record-\(token)"
        let privateRecord = "private-record-\(token)"

        let server = try LoopbackPage()
        self.server = server
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))

        let identifier = UUID()
        storeID = identifier
        let namedStore = WKWebsiteDataStore(forIdentifier: identifier)
        let privateStore = WKWebsiteDataStore.nonPersistent()
        self.namedStore = namedStore
        self.privateStore = privateStore
        let namedPersistent = namedStore.isPersistent
        let privatePersistent = privateStore.isPersistent
        XCTAssertTrue(namedPersistent)
        XCTAssertFalse(privatePersistent)

        var normalView: WKWebView? = try await open(store: namedStore, url: page)
        self.normalView = normalView
        weak var firstNormalView = normalView
        let privateView = try await open(store: privateStore, url: page)
        self.privateView = privateView

        _ = try await call(try XCTUnwrap(normalView), body: Self.seedScript, arguments: [
            "cookieName": cookieName,
            "cookieValue": normalCookie,
            "maxAge": 3600,
            "storageKey": storageKey,
            "storageValue": normalStorage,
            "dbName": dbName,
            "storeName": storeName,
            "recordKey": recordKey,
            "recordValue": normalRecord
        ])
        _ = try await call(privateView, body: Self.seedScript, arguments: [
            "cookieName": cookieName,
            "cookieValue": privateCookie,
            "maxAge": 3600,
            "storageKey": storageKey,
            "storageValue": privateStorage,
            "dbName": dbName,
            "storeName": storeName,
            "recordKey": recordKey,
            "recordValue": privateRecord
        ])

        let normalBefore = try await read(try XCTUnwrap(normalView), cookieName: cookieName, storageKey: storageKey, dbName: dbName, storeName: storeName, recordKey: recordKey)
        let privateBefore = try await read(privateView, cookieName: cookieName, storageKey: storageKey, dbName: dbName, storeName: storeName, recordKey: recordKey)
        guard normalBefore.cookie == normalCookie,
              normalBefore.storage == normalStorage,
              normalBefore.record == normalRecord,
              normalBefore.databases == [dbName],
              privateBefore.cookie == privateCookie,
              privateBefore.storage == privateStorage,
              privateBefore.record == privateRecord,
              privateBefore.databases == [dbName] else {
            XCTFail("setup not stored normal=\(normalBefore) private=\(privateBefore)")
            return
        }

        releaseNormalView(&normalView)
        let released = firstNormalView == nil
        XCTAssertNil(firstNormalView)
        guard released else {
            throw FixtureError.navigation("first normal web view still retained")
        }

        let controller = WebsiteDataController(store: namedStore)
        self.controller = controller
        let finished = expectation(description: "named store clear finished")
        let clearBox = ClearBox()
        let ticket = try controller.beginClear()
        Task { @MainActor in
            await ticket.value
            clearBox.completed = true
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        guard clearBox.completed else {
            throw FixtureError.navigation("named store clear timed out")
        }
        let revision = controller.completedRevision
        let clearing = controller.isClearing
        XCTAssertEqual(revision, 1)
        XCTAssertFalse(clearing)

        let reread = try await open(store: namedStore, url: page)
        self.normalView = reread
        let normalAfter = try await read(reread, cookieName: cookieName, storageKey: storageKey, dbName: dbName, storeName: storeName, recordKey: recordKey)
        let privateAfter = try await read(privateView, cookieName: cookieName, storageKey: storageKey, dbName: dbName, storeName: storeName, recordKey: recordKey)
        XCTAssertNil(normalAfter.cookie)
        XCTAssertNil(normalAfter.storage)
        XCTAssertNil(normalAfter.record)
        XCTAssertEqual(normalAfter.databases, [])
        XCTAssertEqual(privateAfter.cookie, privateCookie)
        XCTAssertEqual(privateAfter.storage, privateStorage)
        XCTAssertEqual(privateAfter.record, privateRecord)
        XCTAssertEqual(privateAfter.databases, [dbName])
    }

    @MainActor
    private func open(store: WKWebsiteDataStore, url: URL) async throws -> WKWebView {
        let configuration = BrowserRuntime.makeWebViewConfiguration()
        configuration.websiteDataStore = store
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        let waiter = NavigationWaiter()
        self.waiter = waiter
        webView.navigationDelegate = waiter
        let done = expectation(description: "owned origin finished")
        waiter.finish = { done.fulfill() }
        guard webView.load(URLRequest(url: url)) != nil else {
            throw FixtureError.navigation("WKWebView.load returned nil")
        }
        await fulfillment(of: [done], timeout: 10)
        guard waiter.completed else {
            throw FixtureError.navigation("owned origin timed out")
        }
        if let error = waiter.error {
            throw FixtureError.navigation(error)
        }
        return webView
    }

    @MainActor
    private func releaseNormalView(_ view: inout WKWebView?) {
        autoreleasepool {
            view?.stopLoading()
            view?.navigationDelegate = nil
            view = nil
            normalView = nil
            waiter = nil
        }
    }

    @MainActor
    private func call(_ webView: WKWebView, body: String, arguments: [String: Any]) async throws -> [String: Any] {
        let done = expectation(description: "script finished")
        let box = ResultBox()
        webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
            box.result = result
            box.completed = true
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 10)
        guard box.completed, let result = box.result else {
            throw FixtureError.script("script callback timed out")
        }
        let value = try result.get()
        guard let dictionary = value as? [String: Any] else {
            throw FixtureError.script("script returned \(String(describing: value))")
        }
        if let message = dictionary["error"] as? String {
            throw FixtureError.script(message)
        }
        return dictionary
    }

    @MainActor
    private func read(
        _ webView: WKWebView,
        cookieName: String,
        storageKey: String,
        dbName: String,
        storeName: String,
        recordKey: String
    ) async throws -> StorageSnapshot {
        let dictionary = try await call(webView, body: Self.readScript, arguments: [
            "cookieName": cookieName,
            "storageKey": storageKey,
            "dbName": dbName,
            "storeName": storeName,
            "recordKey": recordKey
        ])
        let databases = dictionary["databases"] as? [String] ?? []
        return StorageSnapshot(
            cookie: dictionary["cookie"] as? String,
            storage: dictionary["storage"] as? String,
            record: dictionary["record"] as? String,
            databases: databases
        )
    }

    private struct StorageSnapshot: CustomStringConvertible {
        var cookie: String?
        var storage: String?
        var record: String?
        var databases: [String]
        var description: String {
            "cookie=\(cookie ?? "nil") storage=\(storage ?? "nil") record=\(record ?? "nil") databases=\(databases)"
        }
    }

    private enum FixtureError: Error, CustomStringConvertible {
        case navigation(String)
        case script(String)
        var description: String {
            switch self {
            case .navigation(let message), .script(let message):
                return message
            }
        }
    }

    /// Nested reference types do not inherit the suite's actor isolation.
    @MainActor
    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
        private(set) var error: String?
        private(set) var completed = false
        var finish: (() -> Void)?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            complete()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            self.error = error.localizedDescription
            complete()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            self.error = error.localizedDescription
            complete()
        }

        private func complete() {
            guard !completed else { return }
            completed = true
            finish?()
        }
    }

    @MainActor
    private final class ResultBox {
        var result: Result<Any, Error>?
        var completed = false
    }

    @MainActor
    private final class ErrorBox {
        var error: Error?
        var didComplete = false
    }

    @MainActor
    private final class ClearBox {
        var completed = false
    }

    private static let seedScript = """
    try {
      document.cookie = cookieName + "=" + cookieValue + "; Max-Age=" + maxAge + "; Path=/";
      localStorage.setItem(storageKey, storageValue);
      const opened = await new Promise((resolve, reject) => {
        const request = indexedDB.open(dbName);
        request.onupgradeneeded = () => {
          const db = request.result;
          if (!db.objectStoreNames.contains(storeName)) db.createObjectStore(storeName);
        };
        request.onsuccess = () => resolve(request.result);
        request.onerror = () => reject(request.error || new Error("indexedDB open failed"));
      });
      try {
        await new Promise((resolve, reject) => {
          const tx = opened.transaction(storeName, "readwrite");
          tx.objectStore(storeName).put(recordValue, recordKey);
          tx.oncomplete = () => resolve(true);
          tx.onerror = () => reject(tx.error || new Error("indexedDB write failed"));
          tx.onabort = () => reject(tx.error || new Error("indexedDB write aborted"));
        });
      } finally {
        opened.close();
      }
      return { seeded: true };
    } catch (error) {
      return { error: String(error) };
    }
    """

    private static let readScript = """
    try {
      let cookie = null;
      for (const part of (document.cookie ? document.cookie.split("; ") : [])) {
        const eq = part.indexOf("=");
        if (eq > 0 && part.slice(0, eq) === cookieName) cookie = part.slice(eq + 1);
      }
      const storage = localStorage.getItem(storageKey);
      const listed = await indexedDB.databases();
      const databases = listed.map((db) => db.name).filter((name) => name === dbName);
      let record = null;
      if (databases.length > 0) {
        const opened = await new Promise((resolve, reject) => {
          const request = indexedDB.open(dbName);
          request.onsuccess = () => resolve(request.result);
          request.onerror = () => reject(request.error || new Error("indexedDB open failed"));
        });
        try {
          record = await new Promise((resolve, reject) => {
            const tx = opened.transaction(storeName, "readonly");
            const request = tx.objectStore(storeName).get(recordKey);
            request.onsuccess = () => resolve(request.result == null ? null : String(request.result));
            request.onerror = () => reject(request.error || new Error("indexedDB read failed"));
          });
        } finally {
          opened.close();
        }
      }
      return { cookie: cookie, storage: storage, record: record, databases: databases };
    } catch (error) {
      return { error: String(error) };
    }
    """
}

/// One inert document on an ephemeral 127.0.0.1 port. Owned sockets only.
private final class LoopbackPage: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private let exited = DispatchSemaphore(value: 0)
    private var stopped = false

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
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
        _ = exited.wait(timeout: .now() + .seconds(2))
    }

    private func serve() {
        defer { exited.signal() }
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { return }
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            var yes: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
            var receiveTimeout = timeval(tv_sec: 2, tv_usec: 0)
            var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
            var buffer = [UInt8](repeating: 0, count: 1024)
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else {
                close(client)
                continue
            }
            let body = "<!doctype html><html><head><title>fixture</title></head><body><p>fixture</p></body></html>"
            let response = "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = response.withCString { write(client, $0, strlen($0)) }
            close(client)
        }
    }
}
