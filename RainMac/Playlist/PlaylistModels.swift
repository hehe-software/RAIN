// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// HLS versus a single media file. Nil on a page-only item, which has no stream yet.
nonisolated enum PlaylistStreamKind: String, Codable, Sendable, Equatable {
    case hls
    case file

    /// Path and content-type split. This does not contact the network.
    static func classify(url: URL, contentType: String?) -> PlaylistStreamKind {
        let path = url.path.lowercased()
        if url.pathExtension.lowercased() == "m3u8" || path.hasSuffix(".m3u8") {
            return .hls
        }
        let type = contentType?.lowercased() ?? ""
        if type.contains("application/vnd.apple.mpegurl") || type.contains("application/x-mpegurl") {
            return .hls
        }
        return .file
    }
}

/// Preparation bookkeeping. Raw values match the source states.
nonisolated enum PlaylistStorageState: String, Codable, Sendable, Equatable {
    case none
    case pending
    case active
    case ready
    case invalid
}

nonisolated struct PlaylistItem: Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var subtitle: String
    var pageURL: URL?
    var streamURL: URL?
    var streamKind: PlaylistStreamKind?
    var thumbnailURL: URL?
    var duration: Double?
    var dateAdded: Date
    var order: Int
    var folderID: UUID
    var lastPosition: Double
    var lastPlayed: Date?
    var storageState: PlaylistStorageState
    var storageBookmark: Data?
    var storageBytes: Int64
    /// The library is shared. Hidden recovery uses the originating profile.
    var browserProfileID: UUID? = nil
}

nonisolated struct PlaylistFolder: Identifiable, Equatable, Sendable {
    /// Stable id seeded by `mac-v2-library-parity`.
    static let defaultID = PlaylistSchema.defaultFolderID

    /// Visible title of `defaultID`. Reads use this even if the stored title differs.
    static let defaultTitle = PlaylistSchema.defaultFolderTitle

    let id: UUID
    var title: String
    var order: Int
}

/// Media the browser can offer to the library. `isLive` is rejected before any write.
nonisolated struct PlaylistCandidate: Equatable, Sendable {
    var title: String
    var subtitle: String
    var pageURL: URL?
    var streamURL: URL?
    var contentType: String?
    var thumbnailURL: URL?
    var duration: Double?
    var isLive: Bool
    var browserProfileID: UUID? = nil

    init(
        title: String,
        subtitle: String = "",
        pageURL: URL? = nil,
        streamURL: URL? = nil,
        contentType: String? = nil,
        thumbnailURL: URL? = nil,
        duration: Double? = nil,
        isLive: Bool = false,
        browserProfileID: UUID? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.pageURL = pageURL
        self.streamURL = streamURL
        self.contentType = contentType
        self.thumbnailURL = thumbnailURL
        self.duration = duration
        self.isLive = isLive
        self.browserProfileID = browserProfileID
    }

    init(media: DetectedMedia) {
        self.init(
            title: media.name,
            subtitle: AddressResolver.hostForDisplay(media.pageSrc),
            pageURL: media.pageSrc,
            streamURL: media.src,
            contentType: media.mimeType,
            thumbnailURL: media.thumbnail,
            duration: media.duration,
            isLive: media.isLive
        )
    }
}

nonisolated enum PlaylistArtwork {
    /// Frames from a later preparation step are written here as `<item id>.jpg`.
    static var thumbnailsDirectory: URL {
        StorageLayout.playlistThumbnailsDirectory
    }
}

extension PlaylistItem {
    /// Artwork views read this, never `thumbnailURL` directly.
    /// Nil stays nil. A remote URL is unchanged. A file URL is re-rooted to
    /// `thumbnailsDirectory` plus its last path component when that file exists.
    var artworkURL: URL? {
        artworkURL(thumbnailsDirectory: PlaylistArtwork.thumbnailsDirectory)
    }

    func artworkURL(thumbnailsDirectory: URL) -> URL? {
        guard let url = thumbnailURL else { return nil }
        guard url.isFileURL else { return url }
        let current = thumbnailsDirectory.appendingPathComponent(url.lastPathComponent)
        return FileManager.default.fileExists(atPath: current.path) ? current : nil
    }
}
