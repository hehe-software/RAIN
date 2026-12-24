// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// `address`, `url`, `scrubbed` and `isClick` are adapted from Search's `AgentRules`
// (`Sources/Search/AgentControl.swift`, revision a504a1d): Search's licence follows.
//
// MIT License
//
// Copyright (c) 2026 Office Commun
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import AppKit

/// The plain rules of the agent bridge, kept apart so they can be tested without a socket
/// or a window (mac-agent-bridge D3, D9).
enum AgentRules {
    static let maximumAddressBytes = 4 * 1024

    /// An address an agent may open: http or https with a host, no name or password in it,
    /// at most 4 KB. A bare host is taken as https.
    static func address(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumAddressBytes else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
        else { return nil }
        return url
    }

    /// An address with any query or fragment value named like a password, a code or a token
    /// replaced by "redacted". A sign-in sent by GET, or a link back from one, carries them.
    static func url(_ text: String) -> String {
        // A name and password before the host never leave either.
        let text = text.replacingOccurrences(of: #"(?<=://)[^/?#@\s]*@"#, with: "", options: .regularExpression)
        guard var parts = URLComponents(string: text) else {
            // Unparsable: keep only what comes before any query or fragment.
            return String(text.prefix { $0 != "?" && $0 != "#" })
        }
        let named = #"pass|pwd|^pw\d*$|^p$|mdp|kennwort|contrase|senha|parol|wachtwoord|losen|salasana|haslo|otp|code|token|secret|auth|key|session|sig|cvc|cvv|card|pin$"#
        func hidden(_ items: [URLQueryItem]) -> [URLQueryItem] {
            items.map { item in
                guard item.value?.isEmpty == false,
                      item.name.range(of: named, options: [.regularExpression, .caseInsensitive]) != nil else { return item }
                return URLQueryItem(name: item.name, value: "redacted")
            }
        }
        var changed = false
        if let items = parts.queryItems {
            let kept = hidden(items)
            if kept != items { parts.queryItems = kept; changed = true }
        }
        // access_token=… after the #, as OAuth hands it back.
        if let fragment = parts.fragment, fragment.contains("=") {
            var inner = URLComponents()
            inner.query = fragment
            if let items = inner.queryItems {
                let kept = hidden(items)
                if kept != items {
                    var rebuilt = URLComponents()
                    rebuilt.queryItems = kept
                    if let query = rebuilt.query { parts.fragment = query; changed = true }
                }
            }
        }
        return changed ? (parts.string ?? text) : text
    }

    /// Every address inside a piece of text, scrubbed as `url(_:)` does.
    static func scrubbed(_ text: String) -> String {
        guard let found = try? NSRegularExpression(pattern: #"[a-zA-Z][a-zA-Z0-9+.\-]*://[^\s"'<>]+"#) else { return text }
        var out = text
        for match in found.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard var range = Range(match.range, in: out) else { continue }
            while range.lowerBound < range.upperBound, ".,;:!?)".contains(out[out.index(before: range.upperBound)]) {
                range = range.lowerBound..<out.index(before: range.upperBound)
            }
            out.replaceSubrange(range, with: url(String(out[range])))
        }
        return out
    }

    /// The registrable part of a host for the activity log: never a path or a query.
    static func loggedHost(_ url: URL?) -> String? {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return nil }
        // A dev server on this Mac: its port tells two apps apart (mac-agent-bridge D33).
        if AgentTestOrigins.isLocal(url, extra: []) { return AgentTestOrigins.loggedHost(url) }
        return PublicSuffix.registrableDomain(host: host)
    }

    /// A click on the consent panel that came from a person: a mouse event in that window,
    /// on that control, newer than `after`. A press through Accessibility arrives with no
    /// mouse event, and is refused. Events made up by a process the owner trusted with
    /// Accessibility look like a hand's and are out of what this can tell.
    static func isClick(_ event: NSEvent?, on view: NSView?, in window: NSWindow?, after: TimeInterval) -> Bool {
        guard let event, let view, let window, view.window === window,
              [.leftMouseDown, .leftMouseUp].contains(event.type),
              event.windowNumber == window.windowNumber, event.timestamp > after else { return false }
        return view.bounds.contains(view.convert(event.locationInWindow, from: nil))
    }
}
