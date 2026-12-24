// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import WebKit
@testable import RainMac

/// Loopback HTTP fixture. One process, an ephemeral port.
/// Unknown paths, including favicon requests, are 404.
final class PlaylistFixtureServer: @unchecked Sendable {
    struct Hit: Equatable {
        var method: String
        var path: String
        var cookie: String?
        var bytesWritten: Int
        var authorization: String? = nil
    }

    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var routes: [String: String] = [:]
    private var typedRoutes: [String: (body: String, type: String, headers: [String: String])] = [:]
    private var routesCacheable = true
    private var noContentPaths: Set<String> = []
    private var images: [String: Data] = [:]
    private var redirects: [String: String] = [:]
    private var blobs: [String: Blob] = [:]
    private var hits: [Hit] = []
    private var receivedRequests: [String: Int] = [:]
    private var basicRoutes: [String: String] = [:]
    private var stopped = false
    private var heldPath: String?
    private var heldRequestSeen = false
    private let heldResponse = DispatchSemaphore(value: 0)

    private struct Blob {
        var count: Int
        var type: String
        var headStatus: String
    }

    init(bindHost: String = "127.0.0.1", port requestedPort: UInt16 = 0) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requestedPort.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr(bindHost))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EPERM)
        }
        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        self.fd = fd
        port = UInt16(bigEndian: boundAddress.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    /// A provisional load can be stopped before any response commits. The hold is bounded.
    func holdResponse(at path: String) {
        lock.lock()
        heldPath = path
        heldRequestSeen = false
        lock.unlock()
    }

    var hasHeldRequest: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heldRequestSeen
    }

    func releaseResponse() { heldResponse.signal() }

    func setRoutes(_ routes: [String: String], cacheable: Bool = true) {
        lock.lock()
        self.routes = routes
        routesCacheable = cacheable
        lock.unlock()
    }

    /// A small typed response, including CORS headers for stylesheet fixtures.
    func serveRoute(path: String, body: String, contentType: String, headers: [String: String] = [:]) {
        lock.lock(); defer { lock.unlock() }
        typedRoutes[path] = (body, contentType, headers)
    }

    func serveNoContent(path: String) {
        lock.lock()
        noContentPaths.insert(path)
        lock.unlock()
    }

    func servePNG(path: String, data: Data) {
        lock.lock()
        images[path] = data
        lock.unlock()
    }

    func requireBasicAuth(at path: String, authorization: String) {
        lock.lock()
        basicRoutes[path] = authorization
        lock.unlock()
    }

    func redirect(_ path: String, to location: String) {
        lock.lock()
        redirects[path] = location
        lock.unlock()
    }

    /// HEAD answers 405. GET ignores `Range` and writes `count` bytes, stopping if the client closes.
    func serveUnbounded(path: String, bytes count: Int, type: String) {
        lock.lock()
        blobs[path] = Blob(count: count, type: type, headStatus: "405 Method Not Allowed")
        lock.unlock()
    }

    /// HEAD and GET both answer 200 with `type`. GET writes `count` zero bytes.
    func serveMedia(path: String, bytes count: Int, type: String = "video/mp4") {
        lock.lock()
        blobs[path] = Blob(count: count, type: type, headStatus: "200 OK")
        lock.unlock()
    }

    /// Count on receipt, including requests whose response is still held.
    func receivedRequestCount(at path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return receivedRequests[path, default: 0]
    }

    func recordedHits() -> [Hit] {
        lock.lock()
        let copy = hits
        lock.unlock()
        return copy
    }

    func bytesWritten(for path: String) -> Int {
        recordedHits().filter { $0.path == path }.reduce(0) { $0 + $1.bytesWritten }
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        if already { return }
        heldResponse.signal()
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
            Thread { [weak self] in self?.handle(client) }.start()
        }
    }

    private func handle(_ client: Int32) {
        var yes: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = read(client, &buffer, buffer.count)
        let request = count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : ""
        let method = Self.method(of: request)
        let path = Self.path(of: request)
        let cookie = Self.header("Cookie", in: request)
        let authorization = Self.header("Authorization", in: request)
        lock.lock()
        let requiredAuthorization = basicRoutes[path]
        let noContent = noContentPaths.contains(path)
        let body = routes[path]
        let typed = typedRoutes[path]
        let cacheable = routesCacheable
        let image = images[path]
        let location = redirects[path]
        let blob = blobs[path]
        receivedRequests[path, default: 0] += 1
        let hold = heldPath == path
        if hold { heldRequestSeen = true }
        let done = stopped
        lock.unlock()
        if done {
            close(client)
            return
        }
        if hold { _ = heldResponse.wait(timeout: .now() + 8) }
        let written: Int
        if let requiredAuthorization, authorization != requiredAuthorization {
            written = Self.writeString("HTTP/1.0 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Rain\"\r\nContent-Type: text/html\r\nContent-Length: 12\r\nConnection: close\r\n\r\nUnauthorized", to: client)
        } else if noContent {
            written = Self.writeString("HTTP/1.0 204 No Content\r\nConnection: close\r\n\r\n", to: client)
        } else if let image {
            let header = "HTTP/1.0 200 OK\r\nContent-Type: image/png\r\nContent-Length: \(image.count)\r\nConnection: close\r\n\r\n"
            var response = Data(header.utf8)
            response.append(image)
            written = response.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                var total = 0
                while total < raw.count {
                    let sent = write(client, base.advanced(by: total), raw.count - total)
                    guard sent > 0 else { break }
                    total += sent
                }
                return total
            }
        } else if let blob {
            written = Self.writeBlob(blob, method: method, to: client)
        } else if let location {
            written = Self.writeString(Self.redirect(location), to: client)
        } else if let typed {
            let extra = typed.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
            let response = "HTTP/1.0 200 OK\r\nContent-Type: \(typed.type)\r\n\(extra)Content-Length: \(typed.body.utf8.count)\r\nConnection: close\r\n\r\n\(typed.body)"
            written = Self.writeString(response, to: client)
        } else if let body {
            written = Self.writeString(Self.ok(body, cacheable: cacheable), to: client)
        } else {
            written = Self.writeString(Self.missing(), to: client)
        }
        lock.lock()
        hits.append(Hit(method: method, path: path, cookie: cookie, bytesWritten: written, authorization: authorization))
        lock.unlock()
        close(client)
    }

    private static func writeBlob(_ blob: Blob, method: String, to client: Int32) -> Int {
        if method == "HEAD" {
            if blob.headStatus.hasPrefix("405") || blob.headStatus.hasPrefix("501") {
                return writeString(
                    "HTTP/1.0 \(blob.headStatus)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    to: client
                )
            }
            let header = "HTTP/1.0 200 OK\r\nContent-Type: \(blob.type)\r\nContent-Length: \(blob.count)\r\nConnection: close\r\n\r\n"
            return writeString(header, to: client)
        }
        let header = "HTTP/1.0 200 OK\r\nContent-Type: \(blob.type)\r\nContent-Length: \(blob.count)\r\nConnection: close\r\n\r\n"
        var sndbuf: Int32 = 16 * 1024
        setsockopt(client, SOL_SOCKET, SO_SNDBUF, &sndbuf, socklen_t(MemoryLayout.size(ofValue: sndbuf)))
        var written = writeString(header, to: client)
        var remaining = blob.count
        let chunk = [UInt8](repeating: 0, count: 8192)
        while remaining > 0 {
            let amount = min(remaining, chunk.count)
            let sent = chunk.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(client, base, amount)
            }
            if sent <= 0 { break }
            written += sent
            remaining -= sent
        }
        return written
    }

    @discardableResult
    private static func writeString(_ text: String, to client: Int32) -> Int {
        text.utf8.withContiguousStorageIfAvailable { buffer in
            write(client, buffer.baseAddress, buffer.count)
        } ?? text.withCString { pointer in
            write(client, pointer, strlen(pointer))
        }
    }

    private static func method(of request: String) -> String {
        let line = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? request
        return line.split(separator: " ").first.map(String.init) ?? ""
    }

    private static func path(of request: String) -> String {
        let line = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? request
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        let raw = String(parts[1])
        let path = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        return path.isEmpty ? "/" : path
    }

    private static func header(_ name: String, in request: String) -> String? {
        let prefix = name.lowercased() + ":"
        for line in request.split(separator: "\r\n").dropFirst() {
            let text = String(line)
            guard text.lowercased().hasPrefix(prefix) else { continue }
            return text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func ok(_ body: String, cacheable: Bool) -> String {
        payload("200 OK", "text/html; charset=utf-8", body, cacheable: cacheable)
    }

    private static func missing() -> String {
        payload("404 Not Found", "text/plain; charset=utf-8", "")
    }

    private static func redirect(_ location: String) -> String {
        "HTTP/1.0 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }

    private static func payload(_ status: String, _ type: String, _ body: String, cacheable: Bool = true) -> String {
        let cacheHeaders = cacheable ? "" : "Cache-Control: no-store\r\nPragma: no-cache\r\n"
        return "HTTP/1.0 \(status)\r\nContent-Type: \(type)\r\n\(cacheHeaders)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }
}

enum PlaylistTestRules {
    /// Rule-list roots compiled by the running suite. Suites clear them from `tearDown`,
    /// after the returned lists, their detectors, and their stores have been released.
    @MainActor
    private static var roots: [URL] = []

    /// Removes every rule-list root compiled so far. Call only once the lists are released:
    /// WebKit must not still hold a store writing into a root that is being deleted.
    @MainActor
    static func removeCompiledRoots() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
    }

    @MainActor
    static func compile(blocking pattern: String, identifier: String = "rain.playlist.test") async throws -> WKContentRuleList {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-playlist-rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        guard let store = WKContentRuleListStore(url: root) else {
            throw POSIXError(.ENOENT)
        }
        let previous = ContentRuleListIO.storeOverride
        ContentRuleListIO.storeOverride = store
        defer { ContentRuleListIO.storeOverride = previous }
        let body: [[String: Any]] = [[
            "trigger": ["url-filter": pattern],
            "action": ["type": "block"],
        ]]
        let data = try JSONSerialization.data(withJSONObject: body)
        let json = String(decoding: data, as: UTF8.self)
        try await ContentRuleListIO.compile(identifier: identifier, json: json)
        guard let list = await ContentRuleListIO.lookUp(identifier: identifier) else {
            throw POSIXError(.ENOENT)
        }
        return list
    }
}

// MARK: - Clip fixture

/// Six-second silent clip generated on first use, cached in the temporary
/// directory. Nothing here is from a site. Shared by the playback suites.
enum ClipFixture {
    private static let cache = Cache()

    static func mp4() async throws -> URL {
        try await cache.file()
    }

    private actor Cache {
        var url: URL?

        func file() async throws -> URL {
            if let url, FileManager.default.fileExists(atPath: url.path), fileSize(url) > 1_000 {
                return url
            }
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent("rain-f4b-clip.mp4")
            if FileManager.default.fileExists(atPath: destination.path), fileSize(destination) > 1_000 {
                url = destination
                return destination
            }
            try? FileManager.default.removeItem(at: destination)
            try await Writer.write(to: destination, seconds: 6)
            let size = fileSize(destination)
            guard size > 1_000 else { throw ClipError.tooSmall(size) }
            url = destination
            return destination
        }

        private func fileSize(_ url: URL) -> Int {
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        }
    }
}

private enum ClipError: Error, CustomStringConvertible {
    case writer(String)
    case tooSmall(Int)
    case append(Int)
    case buffer

    var description: String {
        switch self {
        case .writer(let message): return message
        case .tooSmall(let size): return "clip too small (\(size) bytes)"
        case .append(let frame): return "could not append frame \(frame)"
        case .buffer: return "could not allocate a frame"
        }
    }
}

private enum Writer {
    static func write(to destination: URL, seconds: Double) async throws {
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 24_000,
                AVVideoMaxKeyFrameIntervalKey: 8,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264BaselineAutoLevel,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
        )
        guard writer.canAdd(input) else { throw ClipError.writer("input refused") }
        writer.add(input)
        guard writer.startWriting() else {
            throw ClipError.writer(writer.error?.localizedDescription ?? "start failed")
        }
        writer.startSession(atSourceTime: .zero)

        let frameCount = Int(seconds * 8)
        let queue = DispatchQueue(label: "rain.f4b.clip")
        let state = WriteState()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = ResumeOnce()
            queue.asyncAfter(deadline: .now() + 20) {
                guard !state.finished else { return }
                state.finished = true
                writer.cancelWriting()
                once.resume(continuation, .failure(ClipError.writer("timed out")))
            }
            input.requestMediaDataWhenReady(on: queue) {
                guard !state.finished else { return }
                while input.isReadyForMoreMediaData {
                    if state.frame >= frameCount {
                        state.finished = true
                        input.markAsFinished()
                        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: 8))
                        writer.finishWriting {
                            if writer.status == .completed {
                                once.resume(continuation, .success(()))
                            } else {
                                let message = writer.error?.localizedDescription ?? "status \(writer.status.rawValue)"
                                once.resume(continuation, .failure(ClipError.writer(message)))
                            }
                        }
                        return
                    }
                    guard let buffer = pixelBuffer(frame: state.frame) else {
                        state.finished = true
                        writer.cancelWriting()
                        once.resume(continuation, .failure(ClipError.buffer))
                        return
                    }
                    let time = CMTime(value: CMTimeValue(state.frame), timescale: 8)
                    guard adaptor.append(buffer, withPresentationTime: time) else {
                        state.finished = true
                        writer.cancelWriting()
                        once.resume(continuation, .failure(ClipError.append(state.frame)))
                        return
                    }
                    state.frame += 1
                }
            }
        }
    }

    private static func pixelBuffer(frame: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytes = CVPixelBufferGetBytesPerRow(buffer) * 64
        memset(base, Int32(40 + (frame % 80)), bytes)
        return buffer
    }
}

private final class WriteState: @unchecked Sendable {
    var frame = 0
    var finished = false
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<Void, Error>, _ result: Result<Void, Error>) {
        lock.lock()
        let already = resumed
        resumed = true
        lock.unlock()
        guard !already else { return }
        continuation.resume(with: result)
    }
}

