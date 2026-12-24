// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Rain's own network requests: no cookies in, none kept.
///
/// Rain never empties `HTTPCookieStorage.shared` and never changes its accept policy.
/// - On the Mac, Personal's website data store is `WKWebsiteDataStore.default()`, which
///   keeps its cookies in the same file as `HTTPCookieStorage.shared`
///   (`Library/Cookies/Cookies.binarycookies` in the container). Emptying the shared jar
///   at launch deleted, once Rain quit, every Personal cookie that was on disk when it started
///   and wasn't set again during that run.
/// - WebKit's private stores copy `cookieAcceptPolicy`, and that value is persisted in the
///   app container.
///
/// So nothing Rain loads for itself may use the shared jar, or it sends Personal's cookies and
/// keeps the replies' cookies there. Playlist assets stay off it through
/// `PlaylistCookieJar.isolatedAssetCookies`, and Rain's own requests use an ephemeral session:
/// `ephemeralConfiguration()`, or `image(at:)` for pictures in Rain's views.
enum RainNetwork {
    static func ephemeralConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return configuration
    }

    /// A picture from the web for Rain's own views, such as a Playlist thumbnail, with no
    /// cookies sent or kept. SwiftUI's `AsyncImage` loads through the shared session, and so
    /// through Personal's cookie jar. Pictures are scaled down off the main thread to
    /// `maxPixels` on their longer side, as the Start page's files are.
    @MainActor static func image(at url: URL, maxPixels: Int = 640) async -> NSImage? {
        if let image = cachedImage(at: url, maxPixels: maxPixels) { return image }
        guard let (data, response) = try? await pictureSession.data(from: url),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let image = await StartPageImages.thumbnail(data: data, maxPixels: maxPixels) else { return nil }
        let cost = Int(image.size.width * image.size.height) * 4
        pictures.setObject(image, forKey: key(url, maxPixels), cost: cost)
        return image
    }

    @MainActor static func cachedImage(at url: URL, maxPixels: Int = 640) -> NSImage? {
        pictures.object(forKey: key(url, maxPixels))
    }

    private static func key(_ url: URL, _ maxPixels: Int) -> NSString {
        "\(url.absoluteString)#\(maxPixels)" as NSString
    }

    /// Decoded pictures, about 64 MB at most. The system empties it under memory pressure.
    @MainActor private static let pictures: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 64 << 20
        return cache
    }()

    private static let pictureSession: URLSession = {
        let configuration = ephemeralConfiguration()
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()
}
