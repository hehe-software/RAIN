// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import WebKit

/// Window-owned, memory-only LRU. Tokens prevent a late WebKit callback from
/// resurrecting an image after close, unload, document replacement, or purge.
@MainActor
final class TabOverviewSnapshotStore {
    /// Card pictures are this many points wide.
    static let snapshotWidth: CGFloat = 520
    private struct Entry {
        let image: NSImage
        let bytes: Int
        var access: UInt64
    }
    private struct Request {
        weak var session: BrowserSession?
        let token: UUID
    }
    private var sessions: [UUID: Request] = [:]
    private var entries: [UUID: Entry] = [:]
    private var tokens: [UUID: UUID] = [:]
    // Tokens invalidate callbacks after removal or purge. Registrations hold
    // only weak references and a future capture installs a new token.
    private var lifecycleTokens: [UUID: UUID] = [:]
    private var pending: [UUID: Request] = [:]
    private var inFlight: Set<UUID> = []
    private var clock: UInt64 = 0
    private let countLimit = 80
    private let byteLimit = 48 * 1024 * 1024
    var onChange: (() -> Void)?
    var count: Int { entries.count }
    var approximateBytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }
    var tabIDs: Set<UUID> { Set(entries.keys).union(tokens.keys) }

    func image(for id: UUID) -> NSImage? {
        if sessions[id]?.session?.isSensitive == true { remove(id); return nil }
        clock &+= 1
        entries[id]?.access = clock
        return entries[id]?.image
    }

    /// Adopt an already validated opening capture before its zoom hands off.
    func install(_ image: NSImage, for session: BrowserSession) {
        guard !session.closed, !session.isSensitive else { remove(session.id); return }
        // Supersede older pending captures of this document.
        tokens[session.id] = nil
        pending[session.id] = nil
        trackLifecycle(of: session)
        store(image, for: session.id)
    }

    private func store(_ image: NSImage, for id: UUID) {
        clock &+= 1
        let bytes = image.representations.reduce(0) {
            $0 + max(0, $1.pixelsWide) * max(0, $1.pixelsHigh) * 4
        }
        let pixelHeight = Int(ceil(520 * image.size.height / max(1, image.size.width)))
        entries[id] = Entry(image: image, bytes: max(bytes, 520 * pixelHeight * 4), access: clock)
        while entries.count > countLimit || approximateBytes > byteLimit {
            guard let oldest = entries.min(by: { $0.value.access < $1.value.access })?.key else { break }
            entries[oldest] = nil
            if pending[oldest] == nil, !inFlight.contains(oldest) { tokens[oldest] = nil }
        }
        onChange?()
    }

    /// Only a page on screen may be photographed. A start page, error page, crash or
    /// unloaded space is a native view over a blank web view, whose snapshot is white.
    static func canCapture(_ session: BrowserSession) -> Bool {
        // A floating tab's page shows its video alone, which is not the tab's picture.
        guard !session.closed, !session.isSensitive, showsWebContent(session), session.floatingVideo == nil,
              session.runtime?.isMainFrameProvisional != true,
              let web = session.webView else { return false }
        return web.bounds.width > 1 && web.bounds.height > 1
    }

    /// The web view, not a native page, is what the tab shows. While a navigation is
    /// still provisional the old page stays on screen, so its picture still matches.
    static func showsWebContent(_ session: BrowserSession) -> Bool {
        session.showingPage && !session.pageCrashed && session.failedLoad == nil
            && session.protectionError == nil && !session.presentsUnloadedSpace
    }

    func capture(_ session: BrowserSession) {
        guard !session.closed, !session.isSensitive else { remove(session.id); return }
        guard Self.canCapture(session) else { return }
        let token = UUID()
        tokens[session.id] = token
        trackLifecycle(of: session)
        pending[session.id] = Request(session: session, token: token)
        drain()
    }

    func remove(_ id: UUID) {
        entries[id] = nil
        tokens[id] = nil
        pending[id] = nil
        sessions[id] = nil
        lifecycleTokens[id] = nil
    }

    func purge() {
        sessions.removeAll()
        lifecycleTokens.removeAll()
        entries.removeAll()
        tokens.removeAll()
        pending.removeAll()
        // Keep physical in-flight requests counted until WebKit calls back.
    }

    private func trackLifecycle(of session: BrowserSession) {
        let id = session.id
        sessions[id] = Request(session: session, token: UUID())
        guard !session.closed, lifecycleTokens[id] == nil else { return }
        let token = UUID()
        lifecycleTokens[id] = token
        withObservationTracking {
            _ = session.runtime
            _ = session.closed
            _ = session.isSensitive
            _ = session.faviconDocumentGeneration
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycleTokens[id] == token else { return }
                self.lifecycleTokens[id] = nil
                self.remove(id)
                // A future capture registers again; removed tabs retain no metadata.
                self.onChange?()
            }
        }
    }

    private func drain() {
        while inFlight.count < 4,
              let (id, request) = pending.first(where: { !inFlight.contains($0.key) }) {
            pending[id] = nil
            guard let session = request.session, !session.isSensitive, let web = session.webView else { continue }
            inFlight.insert(id)
            let document = session.faviconDocumentGeneration
            let configuration = WKSnapshotConfiguration()
            // Keep the full page aspect ratio. Cards and transition layers crop
            // the retained image; the zoom never stretches one axis independently.
            configuration.rect = web.bounds
            configuration.snapshotWidth = NSNumber(value: Double(Self.snapshotWidth))
            web.takeSnapshot(with: configuration) { [weak self, weak session, weak web] image, _ in
                guard let self else { return }
                self.inFlight.remove(id)
                defer {
                    if self.tokens[id] == request.token, self.pending[id] == nil {
                        self.tokens[id] = nil
                    }
                    self.drain()
                }
                guard self.tokens[id] == request.token,
                      let session, let web, session.webView === web,
                      session.faviconDocumentGeneration == document,
                      Self.canCapture(session), let image else { return }
                self.store(image, for: id)
            }
        }
    }
}
