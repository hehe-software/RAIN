// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Media reported for one frame. `src` is nil for a page-only item.
/// Live media is detected and then rejected by the library.
struct DetectedMedia: Identifiable, Equatable, Sendable {
    var id: URL { src ?? pageSrc }
    var name: String
    var src: URL?
    var pageSrc: URL
    var pageTitle: String
    var duration: Double?
    var mimeType: String?
    /// `video.duration === Infinity` on the page. Live is not addable.
    var isLive: Bool = false
    /// Poster or share image, for the row artwork.
    var thumbnail: URL? = nil

    var isPageOnly: Bool { src == nil }

    static func parse(_ body: [String: Any]) -> DetectedMedia? {
        guard let pageSrcString = MediaReportBounds.string(body["pageSrc"], limit: MediaReportBounds.url),
              let pageSrc = URL(string: pageSrcString),
              PlaylistPageKey.make(pageSrc) != nil
        else { return nil }
        let src = playableSrc(MediaReportBounds.string(body["src"], limit: MediaReportBounds.url))
        let name = MediaReportBounds.string(body["name"], limit: MediaReportBounds.title) ?? ""
        let pageTitle = MediaReportBounds.string(body["pageTitle"], limit: MediaReportBounds.title) ?? ""
        let mime = MediaReportBounds.string(body["mimeType"], limit: MediaReportBounds.mime)
        return DetectedMedia(
            name: name.isEmpty ? pageTitle : name,
            src: src,
            pageSrc: pageSrc,
            pageTitle: pageTitle,
            duration: duration(from: body["duration"]),
            mimeType: mime,
            isLive: bool(body["live"]),
            thumbnail: posterURL(MediaReportBounds.string(body["poster"], limit: MediaReportBounds.url))
        )
    }

    /// Absolute http(s) only. Anything else is dropped.
    private static func posterURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), PlaylistPageKey.make(url) != nil else { return nil }
        return url
    }

    private static func playableSrc(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw) else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "blob" || scheme == "data" || scheme == "javascript" || scheme == "mediasource" {
            return nil
        }
        if raw.lowercased().hasPrefix("blob:") || raw.lowercased().hasPrefix("mediasource:") {
            return nil
        }
        guard scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private static func duration(from value: Any?) -> Double? {
        if value is NSNull { return nil }
        let number: Double?
        if let double = value as? Double {
            number = double
        } else if let int = value as? Int {
            number = Double(int)
        } else if let boxed = value as? NSNumber, CFGetTypeID(boxed) != CFBooleanGetTypeID() {
            number = boxed.doubleValue
        } else {
            number = nil
        }
        guard let number, number.isFinite, number >= 0, number <= MediaReportBounds.maxDuration else { return nil }
        return number
    }

    private static func bool(_ value: Any?) -> Bool {
        guard let boxed = value as? NSNumber, CFGetTypeID(boxed) == CFBooleanGetTypeID() else { return false }
        return boxed.boolValue
    }
}

enum MediaReportBounds {
    static let title = 300
    static let url = 2_048
    static let mime = 128
    static let detail = 240
    /// A year. Longer values are the live sentinel, not a duration.
    static let maxDuration = 365.0 * 24 * 60 * 60

    static func string(_ value: Any?, limit: Int) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= limit else { return nil }
        return trimmed
    }
}

/// Page identity for dedupe and frame checks. Fragment is ignored.
/// Default ports are folded. The path and query are exact.
struct PlaylistPageKey: Equatable, Sendable {
    var scheme: String
    var host: String
    var port: Int?
    var path: String
    var query: String?

    static func make(_ url: URL) -> PlaylistPageKey? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = (components.scheme ?? "").lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        let host = (components.host ?? "").lowercased()
        guard !host.isEmpty else { return nil }
        var port = components.port
        if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) {
            port = nil
        }
        return PlaylistPageKey(
            scheme: scheme,
            host: host,
            port: port,
            path: components.path,
            query: components.query
        )
    }

    static func matches(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = make(lhs), let right = make(rhs) else { return false }
        return left == right
    }
}
