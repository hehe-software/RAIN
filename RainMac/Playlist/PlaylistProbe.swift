// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFoundation
import Foundation
import UniformTypeIdentifiers

protocol PlaylistProbing: Sendable {
    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool
}

/// HEAD (or a ranged GET when HEAD is refused), then `AVURLAsset.load(.isPlayable)`.
///
/// The preflight stops when the headers arrive. A body that still flows is capped.
/// The asset request uses the same cap and a private transport: no process cookies,
/// and only the cookie header the caller took from the origin profile's store.
/// The user agent is AppleCoreMedia on Macintosh. It is not an iPhone agent.
nonisolated struct PlaylistProbe: PlaylistProbing {
    static let playbackUserAgent =
        "AppleCoreMedia/1.0.0 (Macintosh; U; Intel Mac OS X 15_0; en_us)"
    static let bodyByteLimit = 65_536

    private let timeout: TimeInterval

    init(timeout: TimeInterval = 3) {
        self.timeout = timeout
    }

    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        if Self.isRejected(url) { return false }
        guard let contentType = await fetchContentType(url, pageURL: pageURL) else { return false }
        guard Self.isMediaContentType(contentType, url: url) else { return false }
        return await assetIsPlayable(url, pageURL: pageURL, cookieHeader: cookieHeader)
    }

    private func fetchContentType(_ url: URL, pageURL: URL?) async -> String? {
        if let head = await perform("HEAD", url: url, pageURL: pageURL, range: false) {
            if Self.isSuccess(head.status) { return head.contentType ?? "" }
            if Self.isHeadRefused(head.status) {
                return await rangeGetContentType(url, pageURL: pageURL)
            }
            return nil
        }
        return await rangeGetContentType(url, pageURL: pageURL)
    }

    private func rangeGetContentType(_ url: URL, pageURL: URL?) async -> String? {
        guard let get = await perform("GET", url: url, pageURL: pageURL, range: true),
              Self.isSuccess(get.status)
        else { return nil }
        return get.contentType ?? ""
    }

    private func perform(
        _ method: String,
        url: URL,
        pageURL: URL?,
        range: Bool
    ) async -> PlaylistProbeResponse? {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = method
        request.setValue(Self.playbackUserAgent, forHTTPHeaderField: "User-Agent")
        if let pageURL {
            request.setValue(pageURL.absoluteString, forHTTPHeaderField: "Referer")
        }
        if range {
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        }
        let box = HeaderFetch(byteLimit: Self.bodyByteLimit)
        let session = URLSession(
            configuration: Self.configuration(timeout: timeout),
            delegate: box,
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }
        return await box.run(session: session, request: request)
    }

    private static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = RainNetwork.ephemeralConfiguration()
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return config
    }

    private static func isSuccess(_ status: Int) -> Bool {
        (200..<300).contains(status)
    }

    private static func isHeadRefused(_ status: Int) -> Bool {
        status == 405 || status == 501
    }

    static func isRejected(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "blob" || scheme == "data" || scheme == "javascript" { return true }
        let absolute = url.absoluteString.lowercased()
        return absolute.hasPrefix("blob:") || absolute.hasPrefix("mediasource:")
    }

    private static func isMediaContentType(_ raw: String, url: URL) -> Bool {
        let mime = raw.lowercased()
            .split(separator: ";")
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? ""
        if mime.hasPrefix("video/") || mime.hasPrefix("audio/") { return true }
        if mime == "application/vnd.apple.mpegurl"
            || mime == "application/x-mpegurl"
            || mime == "application/vnd.apple.mpegurl.audio"
        {
            return true
        }
        if mime == "application/mp4" || mime == "application/ogg" || mime == "application/x-ogg" {
            return true
        }
        if mime == "application/octet-stream" || mime == "binary/octet-stream" || mime.isEmpty {
            return PlaylistStreamKind.classify(url: url, contentType: mime.isEmpty ? nil : mime) == .hls
                || hasMediaPathExtension(url)
        }
        return PlaylistStreamKind.classify(url: url, contentType: mime) == .hls
    }

    private static func hasMediaPathExtension(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "m3u8", "mp4", "m4v", "m4a", "mp3", "mov", "aac", "webm", "ogg", "ogv", "wav", "flac":
            return true
        default:
            return false
        }
    }

    private func assetIsPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        guard let custom = Self.probeURL(for: url) else { return false }
        let loader = ProbeAssetLoader(
            original: url,
            pageURL: pageURL,
            cookieHeader: cookieHeader,
            timeout: timeout,
            byteLimit: Self.bodyByteLimit
        )
        let asset = AVURLAsset(url: custom, options: [
            AVURLAssetHTTPCookiesKey: PlaylistCookieJar.isolatedAssetCookies([])
        ])
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let playable = (try? await asset.load(.isPlayable)) ?? false
                _ = loader
                return playable
            }
            group.addTask { [timeout] in
                try? await Task.sleep(for: .seconds(timeout))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private static func probeURL(for url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = parts.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        parts.scheme = "rainprobe"
        return parts.url
    }
}

/// Stops a preflight once the status line is known. Any body that arrives is capped.
private final class HeaderFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let byteLimit: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PlaylistProbeResponse?, Never>?
    private var status: Int?
    private var contentType: String?
    private var accepted = 0

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
    }

    func run(session: URLSession, request: URLRequest) async -> PlaylistProbeResponse? {
        await withCheckedContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            lock.lock()
            status = http.statusCode
            contentType = http.value(forHTTPHeaderField: "Content-Type")
            lock.unlock()
        }
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let room = byteLimit - accepted
        if room <= 0 {
            lock.unlock()
            dataTask.cancel()
            return
        }
        accepted += min(room, data.count)
        let full = accepted >= byteLimit
        lock.unlock()
        if full { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let status = status
        let contentType = contentType
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        let response = status.map { PlaylistProbeResponse(status: $0, contentType: contentType) }
        continuation?.resume(returning: response)
    }
}

private struct PlaylistProbeResponse {
    var status: Int
    var contentType: String?
}

/// Serves `AVURLAsset` from a capped fetch. The custom scheme keeps WebKit's
/// cookie store and the process cookie jar out of the load.
private final class ProbeAssetLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "rain.playlist.probe")
    private let original: URL
    private let pageURL: URL?
    private let cookieHeader: String?
    private let timeout: TimeInterval
    private let byteLimit: Int
    private let lock = NSLock()
    private var cached: Result<LoadedBody, Error>?
    private var waiters: [CheckedContinuation<LoadedBody, Error>] = []
    private var loading = false
    private var session: URLSession?
    private var received = Data()
    private var contentType: String?
    private var status: Int?
    private var bodyContinuation: CheckedContinuation<LoadedBody, Error>?

    init(original: URL, pageURL: URL?, cookieHeader: String?, timeout: TimeInterval, byteLimit: Int) {
        self.original = original
        self.pageURL = pageURL
        self.cookieHeader = cookieHeader
        self.timeout = timeout
        self.byteLimit = byteLimit
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let offset = loadingRequest.dataRequest?.requestedOffset ?? 0
        if offset >= Int64(byteLimit) {
            loadingRequest.finishLoading(with: URLError(.cancelled))
            return true
        }
        Task {
            do {
                let body = try await self.load()
                self.fulfill(loadingRequest, body: body)
            } catch {
                loadingRequest.finishLoading(with: error)
            }
        }
        return true
    }

    private func fulfill(_ loadingRequest: AVAssetResourceLoadingRequest, body: LoadedBody) {
        if let info = loadingRequest.contentInformationRequest {
            info.isByteRangeAccessSupported = false
            info.contentType = Self.uti(for: body.contentType) ?? UTType.mpeg4Movie.identifier
            info.contentLength = Int64(body.bytes.count)
        }
        if let dataRequest = loadingRequest.dataRequest {
            let offset = max(0, Int(dataRequest.requestedOffset))
            if offset >= body.bytes.count {
                loadingRequest.finishLoading(with: URLError(.cancelled))
                return
            }
            let available = body.bytes.count - offset
            let asked = dataRequest.requestedLength > 0 ? dataRequest.requestedLength : available
            let count = min(available, asked)
            dataRequest.respond(with: body.bytes.subdata(in: offset..<(offset + count)))
        }
        loadingRequest.finishLoading()
    }

    private func load() async throws -> LoadedBody {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let cached {
                lock.unlock()
                continuation.resume(with: cached)
                return
            }
            waiters.append(continuation)
            let start = !loading
            loading = true
            lock.unlock()
            if start { startFetch() }
        }
    }

    private func startFetch() {
        var request = URLRequest(
            url: original,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = "GET"
        request.setValue(PlaylistProbe.playbackUserAgent, forHTTPHeaderField: "User-Agent")
        if let pageURL {
            request.setValue(pageURL.absoluteString, forHTTPHeaderField: "Referer")
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        request.setValue("bytes=0-\(max(0, byteLimit - 1))", forHTTPHeaderField: "Range")
        let config = RainNetwork.ephemeralConfiguration()
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        session.dataTask(with: request).resume()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            lock.lock()
            status = http.statusCode
            contentType = http.value(forHTTPHeaderField: "Content-Type")
            lock.unlock()
            if !(200..<300).contains(http.statusCode) {
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let room = byteLimit - received.count
        if room > 0 {
            received.append(data.prefix(room))
        }
        let full = received.count >= byteLimit
        lock.unlock()
        if full { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let status = status
        let contentType = contentType
        let bytes = received
        let waiters = waiters
        self.waiters = []
        let success = status.map { (200..<300).contains($0) } ?? false
        let result: Result<LoadedBody, Error>
        if success {
            result = .success(LoadedBody(bytes: bytes, contentType: contentType))
        } else {
            result = .failure(error ?? URLError(.badServerResponse))
        }
        cached = result
        lock.unlock()
        session.finishTasksAndInvalidate()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private static func uti(for mime: String?) -> String? {
        guard let mime else { return nil }
        let bare = mime.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? mime
        return UTType(mimeType: bare)?.identifier
    }
}

private struct LoadedBody: Sendable {
    var bytes: Data
    var contentType: String?
}
