// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Darwin

/// Pure preflight and post-connection policy. DNS names alone never authorize a response.
public enum DarkModeStylesheetPolicy {
    public static let maximumBytes = 2 * 1024 * 1024
    public static func allows(url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let raw = url.host else { return false }
        var host = raw.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard host.count <= 253, host.contains("."), !host.contains(":"), !host.contains("["),
              host != "localhost", ![".local", ".internal", ".home.arpa", ".localhost"].contains(where: host.hasSuffix),
              host != "home.arpa" else { return false }
        var ipv4 = in_addr()
        guard inet_aton(host, &ipv4) != 1 else { return false }
        // Reject numeric/legacy IPv4 spellings as well as malformed DNS names.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        } && labels.last?.utf8.contains(where: { (97...122).contains($0) }) == true
    }
    public static func isPublic(address: String?) -> Bool {
        guard let address else { return false }
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            return publicIPv4(UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
            let mapped = bytes[12...15].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return publicIPv4(mapped)
        }
        // Unspecified, loopback, IPv4-compatible, ULA, link-local, multicast.
        if bytes[0..<12].allSatisfy({ $0 == 0 }) { return false }
        if bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80) || bytes[0] == 0xff { return false }
        // Exclude IETF assignments, documentation and unverified 6to4 tunnels.
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] & 0xfe == 0 { return false }
        if bytes[0...3] == [0x20, 0x01, 0x0d, 0xb8] || bytes[0...1] == [0x20, 0x02] { return false }
        // NAT64 (64:ff9b::/96, 64:ff9b:1::/48) and discard (100::/64)
        // are outside global unicast and are refused by the check below.
        // Only global unicast is public (also excludes site-local/reserved ranges).
        return bytes[0] & 0xe0 == 0x20
    }
    private static func publicIPv4(_ n: UInt32) -> Bool {
        let a = n >> 24, b = (n >> 16) & 255, c = (n >> 8) & 255
        return !(a == 0 || a == 10 || a == 127 || (a == 100 && (64...127).contains(b))
                 || (a == 169 && b == 254) || (a == 172 && (16...31).contains(b))
                 || (a == 192 && (b == 168 || (b == 0 && (c == 0 || c == 2))))
                 || (a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)))
                 || (a == 203 && b == 0 && c == 113) || a >= 224)
    }
}

/// One runtime, bounded per document. Cancellation answers every bridge request.
@MainActor
public final class DarkModeStylesheetFetcher {
    public init() {}
    private var operations: [UUID: DarkStylesheetRequest] = [:]
    private var pending: [(UUID, DarkStylesheetRequest)] = []
    private var count = 0
    private var generation = 0
    private var closed = false
    public var requestCount: Int { count }
    public func reset(count: Int = 0) {
        self.count = count; cancelPending()
    }
    public func cancelPending() {
        generation &+= 1
        let old = Array(operations.values) + pending.map { $0.1 }
        operations.removeAll(); pending.removeAll()
        for operation in old { operation.cancel() }
    }
    public func close() { closed = true; reset() }
    public func fetch(_ url: URL, allowed: @escaping @Sendable (URL) -> Bool) async -> String {
        guard !closed, count < 40,
              DarkModeStylesheetPolicy.allows(url: url), allowed(url) else { return "" }
        count += 1
        let id = UUID(), epoch = generation
        return await withCheckedContinuation { continuation in
            let request = DarkStylesheetRequest(url: url, allowed: allowed) { [weak self] css in
                Task { @MainActor in
                    guard let self else { continuation.resume(returning: ""); return }
                    self.operations.removeValue(forKey: id)
                    self.drain()
                    continuation.resume(returning: !self.closed && self.generation == epoch ? css : "")
                }
            }
            pending.append((id, request))
            drain()
        }
    }
    private func drain() {
        while !closed, operations.count < 4, !pending.isEmpty {
            let (id, request) = pending.removeFirst()
            operations[id] = request
            request.start()
        }
    }
}

private final class DarkStylesheetRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let allowed: @Sendable (URL) -> Bool
    private let completion: @Sendable (String) -> Void
    private let queue = OperationQueue()
    private var session: URLSession?
    private var data = Data()
    private var metricsPassed = false
    private var refused = false
    private let lock = NSLock()
    private var finished = false
    init(url: URL, allowed: @escaping @Sendable (URL) -> Bool, completion: @escaping @Sendable (String) -> Void) {
        self.url = url; self.allowed = allowed; self.completion = completion
        super.init()
        queue.maxConcurrentOperationCount = 1
    }
    func start() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        self.session = session
        session.dataTask(with: url).resume()
    }
    func cancel() { session?.invalidateAndCancel(); finish("") }
    private func finish(_ css: String) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true; lock.unlock()
        completion(css)
        session?.finishTasksAndInvalidate()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, DarkModeStylesheetPolicy.allows(url: url), allowed(url) else {
            refused = true; completionHandler(nil); task.cancel(); return
        }
        completionHandler(request)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.expectedContentLength <= Int64(DarkModeStylesheetPolicy.maximumBytes) else {
            refused = true; completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard self.data.count + data.count <= DarkModeStylesheetPolicy.maximumBytes else {
            refused = true; dataTask.cancel(); return
        }
        self.data.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        metricsPassed = !metrics.transactionMetrics.isEmpty && metrics.transactionMetrics.allSatisfy {
            // A proxy address cannot establish that the origin connection is public.
            !$0.isProxyConnection && DarkModeStylesheetPolicy.isPublic(address: $0.remoteAddress)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error == nil && !refused && metricsPassed ? String(data: data, encoding: .utf8) ?? "" : "")
    }
}
