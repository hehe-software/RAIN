// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// A Favorite (bookmark) dragged from the Bookmarks window onto an essentials grid.
enum FavoriteDrag {
    static let pasteboardType = NSPasteboard.PasteboardType("hehe.software.rain.mac.favorite")

    static func itemProvider(for url: URL) -> NSItemProvider {
        let provider = NSItemProvider()
        let payload = Data(url.absoluteString.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: pasteboardType.rawValue, visibility: .all) { completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }

    static func write(_ url: URL, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(url.absoluteString, forType: pasteboardType)
    }

    static func url(from pasteboard: NSPasteboard) -> URL? {
        if let string = pasteboard.string(forType: pasteboardType) {
            return validated(string)
        }
        guard let data = pasteboard.data(forType: pasteboardType) else { return nil }
        return url(from: data)
    }

    static func url(from data: Data) -> URL? {
        guard let string = String(data: data, encoding: .utf8) else { return nil }
        return validated(string)
    }

    private static func validated(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), SessionTab.isCommittedWebURL(url) else { return nil }
        return url
    }
}

/// External URL/text drops. Internal tab and Favorite payloads keep their own routing.
enum BrowserDrop {
    static let types: [NSPasteboard.PasteboardType] = [.URL, .string]

    static func text(from pasteboard: NSPasteboard) -> String? {
        guard let text = pasteboard.string(forType: .URL) ?? pasteboard.string(forType: .string) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func webURL(from pasteboard: NSPasteboard) -> URL? {
        guard let text = text(from: pasteboard) else { return nil }
        if let url = URL(string: text), LinkCapture.isOpenable(url) { return url }
        guard !text.contains(where: \.isWhitespace), !text.contains("://"),
              text.contains(".") || text.lowercased().hasPrefix("localhost"),
              let url = URL(string: "https://" + text), LinkCapture.isOpenable(url) else { return nil }
        return url
    }
}
