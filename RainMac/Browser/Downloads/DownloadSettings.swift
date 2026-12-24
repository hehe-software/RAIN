// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Where finished downloads are written. Off saves straight into the chosen folder.
enum DownloadSettings {
    static let askWhereToSaveKey = "browser_download_ask_where_to_save"
    /// Security-scoped bookmark (`URL.bookmarkData(options: .withSecurityScope)`) for a folder
    /// chosen in Settings. Absent means ~/Downloads.
    static let folderBookmarkKey = "browser_download_folder_bookmark"

    static var askWhereToSave: Bool {
        get { TestHostIsolation.defaults.bool(forKey: askWhereToSaveKey) }
        set { TestHostIsolation.defaults.set(newValue, forKey: askWhereToSaveKey) }
    }

    static var folderBookmark: Data? {
        get { TestHostIsolation.defaults.data(forKey: folderBookmarkKey) }
        set {
            if let newValue {
                TestHostIsolation.defaults.set(newValue, forKey: folderBookmarkKey)
            } else {
                TestHostIsolation.defaults.removeObject(forKey: folderBookmarkKey)
            }
        }
    }
}

/// The folder a download is written into. Holds security-scoped access until `stopAccessing`.
final class DownloadFolderAccess {
    let directory: URL
    /// Set when a saved folder could not be used and `directory` is the default Downloads folder.
    let notice: String?
    private let scopedURL: URL?
    private var stopped = false

    init(directory: URL, notice: String?, scopedURL: URL?) {
        self.directory = directory
        self.notice = notice
        self.scopedURL = scopedURL
    }

    func stopAccessing() {
        guard let scopedURL, !stopped else { return }
        stopped = true
        scopedURL.stopAccessingSecurityScopedResource()
    }

    deinit {
        stopAccessing()
    }
}

/// Where a download's bytes are created. `.fallback` is ~/Downloads after `preferred` could not be written.
enum PreparedWriteDirectory: Equatable {
    case directory(URL)
    case fallback(URL)
    case unavailable
}

/// Resolves the downloads folder stored in `DownloadSettings`.
enum DownloadFolder {
    /// One line the Downloads window shows when the saved folder cannot be used.
    static let unavailableNotice = "The chosen folder isn't available. Saving to Downloads."

    static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Bookmark for a directory the user chose. Nil when the folder cannot be recorded.
    static func bookmarkData(for url: URL) -> Data? {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        return try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    /// Resolves a security-scoped bookmark without prompting or mounting a volume.
    static let automaticBookmarkOptions: URL.BookmarkResolutionOptions = [
        .withSecurityScope, .withoutUI, .withoutMounting,
    ]

    /// Name of the saved folder, for the Settings popup. Nil when the choice is Downloads
    /// or the bookmark does not resolve to a URL. Callers on the hot path resolve off the main thread.
    static func displayName(bookmark: Data? = DownloadSettings.folderBookmark) -> String? {
        guard let url = locatedURL(bookmark) else { return nil }
        if sameDirectory(url, defaultDirectory()) { return nil }
        let name = url.lastPathComponent
        return name.isEmpty ? nil : name
    }

    /// The directory to write a download into.
    /// A missing bookmark uses ~/Downloads and sets no notice.
    /// A stale bookmark, a bookmark that does not resolve, a folder that is gone,
    /// or a folder that is not writable uses ~/Downloads, sets `notice`, and does not keep
    /// security-scoped access.
    /// A usable custom folder starts security-scoped access. Call `stopAccessing` after the write.
    static func resolve(bookmark: Data? = DownloadSettings.folderBookmark) -> DownloadFolderAccess {
        access(from: resolvedFolder(bookmark: bookmark))
    }

    /// Same decision as `resolve`, with the bookmark lookup off the caller's thread.
    /// Download admission uses this so a missing volume cannot stall the main thread.
    static func resolveOffMain(bookmark: Data?) async -> DownloadFolderAccess {
        let resolved = await Task.detached(priority: .userInitiated) {
            resolvedFolder(bookmark: bookmark)
        }.value
        return access(from: resolved)
    }

    /// Creates `preferred` when it is missing. A directory that cannot be created or written
    /// falls back to ~/Downloads. `.unavailable` when that fallback cannot be written either,
    /// or when `allowFallback` is false.
    static func prepareForWriting(_ preferred: URL, allowFallback: Bool = true) -> PreparedWriteDirectory {
        if ensureWritable(preferred) {
            return .directory(preferred)
        }
        guard allowFallback else { return .unavailable }
        let fallback = defaultDirectory()
        if sameDirectory(preferred, fallback) { return .unavailable }
        guard ensureWritable(fallback) else { return .unavailable }
        return .fallback(fallback)
    }

    private struct ResolvedFolder: Sendable {
        var directory: URL
        var notice: String?
        var scopedURL: URL?
    }

    private static func resolvedFolder(bookmark: Data?) -> ResolvedFolder {
        let fallback = defaultDirectory()
        guard let bookmark, !bookmark.isEmpty else {
            return ResolvedFolder(directory: fallback, notice: nil, scopedURL: nil)
        }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: automaticBookmarkOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ), !stale else {
            return ResolvedFolder(directory: fallback, notice: unavailableNotice, scopedURL: nil)
        }
        let started = url.startAccessingSecurityScopedResource()
        guard isDirectory(url), FileManager.default.isWritableFile(atPath: url.path) else {
            if started { url.stopAccessingSecurityScopedResource() }
            return ResolvedFolder(directory: fallback, notice: unavailableNotice, scopedURL: nil)
        }
        return ResolvedFolder(
            directory: url,
            notice: nil,
            scopedURL: started ? url : nil
        )
    }

    private static func access(from resolved: ResolvedFolder) -> DownloadFolderAccess {
        DownloadFolderAccess(
            directory: resolved.directory,
            notice: resolved.notice,
            scopedURL: resolved.scopedURL
        )
    }

    private static func locatedURL(_ bookmark: Data?) -> URL? {
        guard let bookmark, !bookmark.isEmpty else { return nil }
        var stale = false
        return try? URL(
            resolvingBookmarkData: bookmark,
            options: automaticBookmarkOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
    }

    private static func ensureWritable(_ url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return false
        }
        return isDirectory(url) && FileManager.default.isWritableFile(atPath: url.path)
    }

    static func sameDirectory(_ lhs: URL, _ rhs: URL) -> Bool {
        canonical(lhs) == canonical(rhs)
    }

    private static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}
