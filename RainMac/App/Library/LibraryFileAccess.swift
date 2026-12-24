// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Owns exactly one access lease. Rendering carries references, never open files.
final class LibraryFileAccess: @unchecked Sendable {
    let url: URL
    // Workspace completion and cancellation may release on different threads.
    private let lock = NSLock()
    private var accessing: Bool

    init?(_ reference: LibraryFileReference) {
        var stale = false
        let resolved = reference.bookmark.flatMap {
            try? URL(resolvingBookmarkData: $0, options: .withSecurityScope,
                     relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        guard let url = resolved ?? reference.destination else { return nil }
        self.url = url
        accessing = url.startAccessingSecurityScopedResource()
        guard FileManager.default.fileExists(atPath: url.path) else { close(); return nil }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if accessing { url.stopAccessingSecurityScopedResource(); accessing = false }
    }
    deinit { close() }
}
