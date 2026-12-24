// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Reading List previews taken on the Mac (`mac-new-tab-page` D11): the excerpt and word count
/// from the bundled Readability in Rain's own content world, and a picture drawn from the page
/// as rendered. No network request of its own, nothing from private windows, and no picture of
/// a page holding password or card fields.
@MainActor
enum ReadingListCapture {
    struct Result: Equatable, Sendable {
        var summary: String
        var words: Int?
        var thumbnail: Data?
    }

    private static let world = WKContentWorld.world(name: "RainReadingCapture")
    private static let readability: String = {
        guard let url = Bundle.main.url(forResource: "Readability", withExtension: "js", subdirectory: "Browser/Reader"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return source
    }()
    static let pictureSize = CGSize(width: 480, height: 300)

    /// Reading List items the New Tab page shows without a preview, by profile: the next load
    /// of one in a tab of that profile completes it once.
    static var pending: [UUID: Set<URL>] = [:]
    /// Set by the workspace: re-adds `url` with what was captured (the store keeps its date and
    /// read state on a second add).
    static var complete: ((BrowserSession, URL, UUID) -> Void)?

    /// A tab of `profileID` finished loading `url`.
    static func pageReady(_ session: BrowserSession, profileID: UUID?) {
        guard !session.isPrivate, let profileID, let url = session.webView?.url,
              pending[profileID]?.remove(url) != nil else { return }
        complete?(session, url, profileID)
    }

    static func capture(_ session: BrowserSession, url: URL) async -> Result? {
        guard !session.isPrivate, !session.closed, let webView = session.webView, webView.url == url else { return nil }
        let script = readability + """

        ;(() => {
          const meta = document.querySelector('meta[name="description"]') || document.querySelector('meta[property="og:description"]');
          let article = null;
          try { article = new Readability(document.cloneNode(true)).parse(); } catch (e) {}
          const text = (article && article.textContent) || (document.body ? document.body.innerText : '');
          const words = text.split(/\\s+/).filter(Boolean).length;
          const excerpt = ((article && article.excerpt) || (meta && meta.content) || '').trim();
          let rect = null;
          for (const img of Array.from(document.images)) {
            const r = img.getBoundingClientRect();
            if (r.width >= 200 && r.height >= 100 && r.top >= 0 && r.left >= 0 && r.bottom <= innerHeight && r.right <= innerWidth) {
              rect = [r.left, r.top, r.width, r.height]; break;
            }
          }
          const sensitive = !!document.querySelector('input[type="password"], input[autocomplete^="cc-"], input[autocomplete="one-time-code"]');
          return JSON.stringify({ excerpt: excerpt, words: words, rect: rect, sensitive: sensitive });
        })()
        """
        guard !readability.isEmpty,
              let value = try? await webView.evaluateJavaScript(script, in: nil, contentWorld: world) as? String,
              let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !session.closed, webView.url == url else { return nil }
        let summary = String(((object["excerpt"] as? String) ?? "").prefix(BrowserLibraryStore.maximumReadingListSummaryLength))
        let words = (object["words"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        var thumbnail: Data?
        // No picture of a page holding password, card or one-time-code fields (D11).
        let sensitive = session.isSensitive || (object["sensitive"] as? Bool ?? false)
        if !sensitive {
            let zoom = webView.pageZoom
            let rect: CGRect = {
                if let numbers = object["rect"] as? [Double], numbers.count == 4 {
                    return CGRect(x: numbers[0] * zoom, y: numbers[1] * zoom, width: numbers[2] * zoom, height: numbers[3] * zoom)
                }
                let width = webView.bounds.width
                return CGRect(x: 0, y: 0, width: width, height: min(webView.bounds.height, width * 10 / 16))
            }()
            thumbnail = await picture(of: webView, rect: rect)
            // The page may have moved on, or turned sensitive, while the picture was taken.
            if session.closed || webView.url != url || session.isSensitive { thumbnail = nil }
        }
        return Result(summary: summary, words: words, thumbnail: thumbnail)
    }

    private static func picture(of webView: WKWebView, rect: CGRect) async -> Data? {
        guard rect.width > 1, rect.height > 1 else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = rect
        configuration.afterScreenUpdates = false
        configuration.snapshotWidth = NSNumber(value: Double(pictureSize.width))
        guard let image = try? await webView.takeSnapshot(configuration: configuration),
              let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // Fill 480 × 300, centred.
        let target = pictureSize
        let scale = max(target.width / CGFloat(source.width), target.height / CGFloat(source.height))
        let drawn = CGSize(width: CGFloat(source.width) * scale, height: CGFloat(source.height) * scale)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(target.width), pixelsHigh: Int(target.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        context.cgContext.draw(source, in: CGRect(x: (target.width - drawn.width) / 2, y: (target.height - drawn.height) / 2,
                                                   width: drawn.width, height: drawn.height))
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}

/// Word counts for Reading List items, kept on this Mac only beside the page's settings, so
/// the record shared with iPhone and iPad keeps its shape (D11). Entries no longer in the
/// Reading List drop out when the page loads; a deleted profile's file goes with it.
enum ReadingListWords {
    static func url(root: URL = StorageLayout.startPageRoot, profileID: UUID) -> URL {
        root.appendingPathComponent("StartPage", isDirectory: true).appendingPathComponent("\(profileID.uuidString)-reading.json")
    }

    static func load(profileID: UUID, root: URL = StorageLayout.startPageRoot) -> [UUID: Int] {
        guard let data = try? Data(contentsOf: url(root: root, profileID: profileID)),
              let stored = try? JSONDecoder().decode([String: Int].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
    }

    static func record(_ words: Int, for entry: UUID, profileID: UUID, root: URL = StorageLayout.startPageRoot) {
        var all = load(profileID: profileID, root: root)
        all[entry] = words
        write(all, profileID: profileID, root: root)
    }

    /// Keeps only the counts of entries still in the Reading List.
    static func prune(keeping entries: Set<UUID>, profileID: UUID, root: URL = StorageLayout.startPageRoot) -> [UUID: Int] {
        let all = load(profileID: profileID, root: root)
        let kept = all.filter { entries.contains($0.key) }
        if kept.count != all.count { write(kept, profileID: profileID, root: root) }
        return kept
    }

    private static func write(_ words: [UUID: Int], profileID: UUID, root: URL) {
        let stored = Dictionary(uniqueKeysWithValues: words.map { ($0.key.uuidString, $0.value) })
        let target = url(root: root, profileID: profileID)
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(stored).write(to: target, options: .atomic)
    }

    /// Removes every New Tab page file of a deleted profile.
    static func removeProfileFiles(_ profileID: UUID, root: URL = StorageLayout.startPageRoot) {
        let directory = root.appendingPathComponent("StartPage", isDirectory: true)
        for name in ["\(profileID.uuidString).json", "\(profileID.uuidString)-page.json",
                     "\(profileID.uuidString)-reading.json", "\(profileID.uuidString)-background.png"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
