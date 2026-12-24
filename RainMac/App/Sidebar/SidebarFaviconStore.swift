// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Neutral site mark used only after a lookup finishes with no image.
enum SidebarSiteIcon {
    static let globe: NSImage = SidebarSymbol.image(
        "globe",
        pointSize: ChromeTokens.faviconRow,
        description: "Site"
    )
}

/// In-memory favicons for sidebar rows. WebKit has no public favicon API, and the
/// sidebar's `faviconForTab` hook was never set, so every row drew a monogram.
/// A page's own `/favicon.ico` (or its `<link rel="icon">` when a web view is live)
/// is fetched into a bounded memory cache. Nothing is written to disk.
@MainActor
final class SidebarFaviconStore {
    static let shared = SidebarFaviconStore()

    private static var privateStore: SidebarFaviconStore?
    private static var privateUsers = 0

    static func acquirePrivate() -> SidebarFaviconStore {
        privateUsers += 1
        if privateStore == nil { privateStore = SidebarFaviconStore() }
        return privateStore!
    }

    static func releasePrivate() {
        privateUsers = max(0, privateUsers - 1)
        if privateUsers == 0 {
            privateStore?.reset()
            privateStore?.session.invalidateAndCancel()
            privateStore = nil
        }
    }

    private struct Metadata {
        var missingUntil: Date?
        var document: UUID?
        var token = UUID()
        var accessed = Date()
    }
    private struct CachedImage {
        let image: NSImage
        let cost: Int
    }
    private var images: [String: CachedImage] = [:]
    /// Least recently used first. Bounded to 500 entries alongside `images`.
    private var imageRecency: [String] = []
    private var imageCost = 0
    private let imageCountLimit = 500
    private let imageCostLimit = 16 * 1024 * 1024
    private var metadata: [String: Metadata] = [:]
    private var pending: [String: Task<Void, Never>] = [:]
    private var listeners: [UUID: (String) -> Void] = [:]
    // Shared stores may serve several windows. Keep delivery and queued DOM
    // work paused until every active sidebar transition has finished.
    private var updateSuspensions: Set<UUID> = []
    private var deferredNotifications: Set<String> = []
    private var updateWaiters: [CheckedContinuation<Void, Never>] = []

    func suspendUpdates() -> UUID {
        let token = UUID()
        updateSuspensions.insert(token)
        return token
    }

    func resumeUpdates(_ token: UUID) {
        guard updateSuspensions.remove(token) != nil, updateSuspensions.isEmpty else { return }
        let waiters = updateWaiters
        updateWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        let keys = deferredNotifications
        deferredNotifications.removeAll()
        for key in keys { notify(key) }
    }

    private func waitForUpdates() async {
        while !updateSuspensions.isEmpty, !Task.isCancelled {
            await withCheckedContinuation { updateWaiters.append($0) }
        }
    }

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    private func touch(_ key: String) {
        if metadata[key] == nil, metadata.count >= 1_000,
           let oldest = metadata.min(by: { $0.value.accessed < $1.value.accessed })?.key {
            pending.removeValue(forKey: oldest)?.cancel()
            metadata[oldest] = nil
            removeImage(for: oldest)
        }
        if metadata[key] == nil { metadata[key] = Metadata() }
        metadata[key]?.accessed = Date()
    }

    /// Origin key, `scheme://host:port/`. Empty when the address cannot have an icon.
    static func key(for url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        let scheme = (parts.scheme ?? "").lowercased()
        guard scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), !host.isEmpty else { return "" }
        parts.scheme = scheme
        parts.host = host
        parts.path = "/"
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.string ?? ""
    }

    func image(for key: String) -> NSImage? {
        guard !key.isEmpty else { return nil }
        if metadata[key] != nil { touch(key) }
        guard let cached = images[key] else { return nil }
        touchImage(key)
        return cached.image
    }

    func isMissing(_ key: String) -> Bool {
        (metadata[key]?.missingUntil ?? .distantPast) > Date()
    }

    /// The completed miss/cancellation's document, for origin-scoped retries.
    /// An in-flight replacement lookup must not be disturbed by another listener.
    struct FailedLookup {
        let document: UUID?
    }

    func failedLookup(for key: String) -> FailedLookup? {
        guard images[key] == nil, pending[key] == nil,
              let entry = metadata[key] else { return nil }
        return FailedLookup(document: entry.document)
    }

    /// Test and success path. A stored image wins over an in-flight fetch.
    func store(_ image: NSImage, for key: String) {
        guard !key.isEmpty, Self.hasVisiblePixels(image) else { return }
        touch(key)
        pending.removeValue(forKey: key)?.cancel()
        metadata[key]?.token = UUID()
        metadata[key]?.missingUntil = nil
        cacheImage(image, for: key)
        notify(key)
    }

    /// Some sites return a valid, fully transparent icon. Keep the site fallback.
    private static func hasVisiblePixels(_ image: NSImage) -> Bool {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return rendered && stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] > 0 }
    }

    private static func cost(_ image: NSImage) -> Int {
        image.representations.map { max(0, $0.pixelsWide) * max(0, $0.pixelsHigh) * 4 }.max() ?? 0
    }

    private func touchImage(_ key: String) {
        imageRecency.removeAll { $0 == key }
        imageRecency.append(key)
    }

    private func removeImage(for key: String) {
        if let removed = images.removeValue(forKey: key) { imageCost -= removed.cost }
        imageRecency.removeAll { $0 == key }
    }

    private func cacheImage(_ image: NSImage, for key: String) {
        removeImage(for: key)
        let cost = Self.cost(image)
        images[key] = CachedImage(image: image, cost: cost)
        imageCost += cost
        touchImage(key)
        while images.count > imageCountLimit || imageCost > imageCostLimit {
            guard let oldest = imageRecency.first else { break }
            removeImage(for: oldest)
        }
    }

    func reset() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        images.removeAll()
        imageRecency.removeAll()
        imageCost = 0
        metadata.removeAll()
        deferredNotifications.removeAll()
        let waiters = updateWaiters
        updateWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    @discardableResult
    func addListener(_ body: @escaping (String) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = body
        return id
    }

    func removeListener(_ id: UUID) {
        listeners[id] = nil
    }

    /// A newly committed/finished document gets a DOM attempt even after an ICO miss.
    func resolve(pageURL: URL, webView: WKWebView?, document: UUID? = nil,
                 isDocumentCurrent: @escaping () -> Bool = { true }) {
        let key = Self.key(for: pageURL)
        guard !key.isEmpty, image(for: key) == nil else { return }
        let newDocument = webView != nil && document != nil && metadata[key]?.document != document
        guard newDocument || (!isMissing(key) && pending[key] == nil) else { return }
        touch(key)
        pending.removeValue(forKey: key)?.cancel()
        let token = UUID()
        metadata[key]?.token = token
        metadata[key]?.document = document
        let requiresDocument = webView != nil
        pending[key] = Task { @MainActor [weak self, weak webView] in
            guard let self else { return }
            await self.waitForUpdates()
            // A document may change while motion defers the DOM attempt. Validate
            // before starting JavaScript as well as after each suspension point.
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.metadata[key]?.token == token &&
                (!requiresDocument || (webView?.url.map { Self.key(for: $0) == key } == true && isDocumentCurrent()))
            }
            guard current() else { self.finishStale(key, token: token); return }
            let link = await Self.linkIcon(in: webView)
            guard current() else { self.finishStale(key, token: token); return }
            let fetched = await self.fetch(link ?? Self.faviconURL(for: pageURL))
            guard current() else { self.finishStale(key, token: token); return }
            self.pending[key] = nil
            if let fetched {
                self.cacheImage(fetched, for: key)
                self.metadata[key]?.missingUntil = nil
            } else {
                self.metadata[key]?.missingUntil = Date().addingTimeInterval(600)
            }
            self.notify(key)
        }
    }

    private func finishStale(_ key: String, token: UUID) {
        guard metadata[key]?.token == token else { return }
        pending[key] = nil
        // Retain the failed identity so listeners retry other documents only.
        notify(key)
    }

    private func notify(_ key: String) {
        guard updateSuspensions.isEmpty else { deferredNotifications.insert(key); return }
        for listener in Array(listeners.values) {
            listener(key)
        }
    }

    private static func faviconURL(for page: URL) -> URL? {
        guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = (parts.scheme ?? "").lowercased()
        guard scheme == "http" || scheme == "https", parts.host != nil else { return nil }
        parts.scheme = scheme
        parts.path = "/favicon.ico"
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.url
    }

    /// Public `evaluateJavaScript`. Nil when the view has no document or no icon link.
    private static func linkIcon(in webView: WKWebView?) async -> URL? {
        guard let webView, webView.url != nil else { return nil }
        let script = """
        (function() {
          var nodes = document.querySelectorAll('link[rel]');
          for (var i = 0; i < nodes.length; i++) {
            var rel = (nodes[i].rel || '').toLowerCase();
            if (rel.indexOf('icon') !== -1 && nodes[i].href) return nodes[i].href;
          }
          return '';
        })()
        """
        let value: Any? = await withCheckedContinuation { continuation in
            var completed = false
            let timeout = DispatchWorkItem {
                guard !completed else { return }
                completed = true
                continuation.resume(returning: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout)
            webView.evaluateJavaScript(script) { result, _ in
                guard !completed else { return }
                completed = true
                timeout.cancel()
                continuation.resume(returning: result)
            }
        }
        guard let string = value as? String, !string.isEmpty, let url = URL(string: string) else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private func fetch(_ url: URL?) async -> NSImage? {
        guard let url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  response.expectedContentLength <= 1_000_000 else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard !Task.isCancelled, data.count < 1_000_000 else { return nil }
                data.append(byte)
            }
            guard !data.isEmpty else { return nil }
            guard let image = NSImage(data: data), image.isValid, image.size.width > 1, image.size.height > 1 else {
                return nil
            }
            return Self.hasVisiblePixels(image) ? image : nil
        } catch {
            return nil
        }
    }
}
