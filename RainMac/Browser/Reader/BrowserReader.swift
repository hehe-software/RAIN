// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit

/// What the shell reads. Updated whenever the Reader probes, extracts, hides, or resets.
struct ReaderAvailability: Equatable, Sendable {
    var isReaderable = false
    var isShowing = false
    var isPreparing = false
}

/// Probes and extracts in the isolated `RainReader` content world.
/// `reset()` bumps the generation so an in-flight extract cannot publish a stale article.
@MainActor
final class BrowserReader {
    private(set) var isAvailable = false
    private(set) var article: ReaderArticle?
    private(set) var isPreparing = false
    var error: String?
    var onChange: (() -> Void)?

    private var generation = UUID()
    private var showToken = UUID()
    /// Captured by `showReader` before the extract task is scheduled.
    var documentGeneration: UUID { generation }
    #if DEBUG
    /// Test seam. The extract task awaits this before it validates the captured generation.
    var beforeShowForTesting: (@MainActor () async -> Void)?
    #endif
    private static let world = WKContentWorld.world(name: "RainReader")
    private static let readerableSource = script("Readability-readerable")
    private static let articleSource = script("Readability") + "\n" + script("purify.min")

    private static func script(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js", subdirectory: "Browser/Reader"),
              let source = try? String(contentsOf: url, encoding: .utf8),
              !source.isEmpty else { return "" }
        return source
    }

    func reset() {
        generation = UUID()
        showToken = UUID()
        isAvailable = false
        article = nil
        isPreparing = false
        error = nil
        publish()
    }

    func hide() {
        showToken = UUID()
        let changed = article != nil || error != nil || isPreparing
        article = nil
        error = nil
        isPreparing = false
        if changed { publish() }
    }

    /// Reverses a still-visible exit without extraction or a new article identity.
    func restore(_ retained: ReaderArticle, document: UUID) {
        guard document == generation else { return }
        showToken = UUID()
        article = retained
        error = nil
        isPreparing = false
        publish()
    }

    /// Applies the readerable result only when this document is still current.
    @discardableResult
    func probe(_ webView: WKWebView) async -> Bool {
        let token = generation
        guard !Self.readerableSource.isEmpty else {
            guard token == generation else { return false }
            isAvailable = false
            publish()
            return true
        }
        let result = try? await evaluate(Self.readerableSource + "\n;isProbablyReaderable(document)", in: webView)
        guard token == generation else { return false }
        isAvailable = Self.isTrue(result)
        publish()
        return true
    }

    /// `document` is the generation captured before this task was scheduled.
    /// Entry and completion both reject a stale document and a provisional navigation.
    func show(
        _ webView: WKWebView,
        document: UUID,
        navigationIsPending: @MainActor () -> Bool
    ) async {
        guard document == generation, !navigationIsPending() else { return }
        guard !isPreparing, let url = webView.url else { return }
        let token = showToken
        isPreparing = true
        publish()
        defer {
            if token == showToken, document == generation {
                isPreparing = false
                publish()
            }
        }
        guard !Self.articleSource.isEmpty else {
            error = "This page couldn’t be opened in Reader."
            return
        }
        let script = Self.articleSource + """
        \n;(function() {
          if (document.getElementsByTagName('*').length > 50000) return null;
          const article = new Readability(document.cloneNode(true), {maxElemsToParse:50000}).parse();
          if (!article || article.length < 140) return null;
          const html = DOMPurify.sanitize(article.content, {
            ALLOWED_TAGS:['p','div','span','h1','h2','h3','h4','h5','h6','ul','ol','li','blockquote','pre','code','strong','b','em','i','u','s','br','hr','a','img','figure','figcaption','table','thead','tbody','tr','td','th','sup','sub','small','time','cite','abbr','mark','del','ins'],
            ALLOWED_ATTR:['href','src','alt','title','colspan','rowspan'],
            ALLOWED_URI_REGEXP:/^https?:\\/\\//i, ALLOW_DATA_ATTR:false
          });
          if (html.length > 1000000) return null;
          return {title:article.title || document.title, byline:article.byline || '', html:html};
        })()
        """
        do {
            let result = try await evaluate(script, in: webView)
            guard token == showToken, document == generation, !navigationIsPending(), webView.url == url else { return }
            guard let value = Self.dictionary(result),
                  let html = value["html"] as? String, !html.isEmpty else {
                error = "Reader isn’t available for this page."
                isAvailable = false
                return
            }
            error = nil
            article = ReaderArticle(
                url: url,
                title: value["title"] as? String ?? "",
                byline: value["byline"] as? String ?? "",
                html: html
            )
            // The defer publishes the article and final preparation state together.
        } catch {
            guard token == showToken, document == generation, !navigationIsPending() else { return }
            self.error = "This page couldn’t be opened in Reader."
        }
    }

    private func publish() {
        onChange?()
    }

    private func evaluate(_ source: String, in webView: WKWebView) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(source, in: nil, in: Self.world) { result in
                continuation.resume(with: result)
            }
        }
    }

    private static func isTrue(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        if let dictionary = value as? [String: Any] { return dictionary }
        guard let dictionary = value as? NSDictionary else { return nil }
        var result: [String: Any] = [:]
        result.reserveCapacity(dictionary.count)
        for (key, entry) in dictionary {
            guard let key = key as? String else { return nil }
            result[key] = entry
        }
        return result
    }
}
