// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Sanitized article. `html` is inserted as markup; `title` and `byline` are escaped.
nonisolated struct ReaderArticle: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: URL
    let title: String
    let byline: String
    let html: String

    init(id: UUID = UUID(), url: URL, title: String, byline: String, html: String) {
        self.id = id
        self.url = url
        self.title = title
        self.byline = byline
        self.html = html
    }

    /// `allowRemoteImages` is false when the originating tab's content rules could not be
    /// attached. The document then contains no remote image URL.
    func document(settings: BrowserReaderSettings, dark: Bool, allowRemoteImages: Bool = true, automaticColors: (background: String, text: String)? = nil) -> String {
        let settings = settings.clamped()
        let colors = settings.theme == .automatic ? (automaticColors ?? settings.theme.colors(dark: dark)) : settings.theme.colors(dark: dark)
        let size = String(
            format: "%.2f",
            locale: Locale(identifier: "en_US_POSIX"),
            settings.scale * 20
        )
        let scheme = dark ? "dark" : "light"
        let bylineText = byline.trimmingCharacters(in: .whitespacesAndNewlines)
        let attribution = bylineText.isEmpty ? (url.host ?? "") : bylineText
        let bylineHTML = attribution.isEmpty ? "" : "<p class=\"byline\">\(Self.escape(attribution))</p>"
        let markup = allowRemoteImages ? html : Self.strippingRemoteImages(html)
        let imageSource = allowRemoteImages ? "img-src https: http:" : "img-src 'none'"
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \(imageSource); style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <title>\(Self.escape(title))</title><style>
        :root { color-scheme: \(scheme); --reader-size: \(size)px; }
        body { margin:0; padding:20px 20px 60px; background:\(colors.background); color:\(colors.text); font-family:\(settings.font.css); font-size:var(--reader-size); line-height:1.4; overflow-wrap:break-word; }
        article { max-width:680px; margin:auto; } h1 { font-size:1.3em; line-height:1.2; margin:0 0 1em; } h2 { font-size:1.1em; line-height:1.3; }
        .source,.byline,small,time { font:14px -apple-system,sans-serif; opacity:.65; } small time,time small { opacity:1; } a { color:inherit; } img { max-width:100%; height:auto; } figure { margin:1.5em 0; } blockquote { margin:1em 0; padding-left:1em; border-left:3px solid currentColor; } pre { white-space:pre-wrap; } table { max-width:100%; display:block; overflow:auto; }
        </style></head><body><article><h1>\(Self.escape(title))</h1>\(bylineHTML)\(markup)</article></body></html>
        """
    }

    /// Drops `<img>` elements so a document rendered without content rules cannot request them.
    static func strippingRemoteImages(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<img\\b[^>]*>", options: [.caseInsensitive]) else {
            return html
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "")
    }

    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
