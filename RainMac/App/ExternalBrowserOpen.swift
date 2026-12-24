// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import UniformTypeIdentifiers

/// Holds the document-open sandbox grant until the tab (or queued open) releases it.
final class OpenHTMLDocument {
    let url: URL
    private let scoped: Bool

    init(url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }
}

@MainActor
enum ExternalBrowserOpen {
    case web(URL)
    case html(OpenHTMLDocument)

    static func parse(_ url: URL) -> Self? {
        if isWebURL(url) { return .web(url) }
        guard url.isFileURL else { return nil }
        let document = OpenHTMLDocument(url: url)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        if url.pathExtension.lowercased() == "webloc" {
            let limit = 64 * 1024
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size >= 0, size <= limit,
                  let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: limit),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                  let dictionary = plist as? [String: Any],
                  let value = dictionary["URL"] as? String,
                  let target = URL(string: value), isWebURL(target) else { return nil }
            _ = document // Retain the grant through the read.
            return .web(target)
        }
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .html) || type.identifier == "public.xhtml" else { return nil }
        return .html(document)
    }

    static func isWebURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return (scheme == "http" || scheme == "https")
            && SessionTab.isCommittedWebURL(url)
            && AddressResolver.resolve(url.absoluteString, engine: .current) == url
    }
}
