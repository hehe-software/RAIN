// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Local servers' icons: the one the page declares, else `/favicon.ico`. Each is fetched
/// once per launch, without cookies, and kept in memory only; a missing one isn't retried.
@MainActor
final class LocalServerIcons {
    static let shared = LocalServerIcons()
    private var images: [URL: NSImage] = [:]
    private var failed: Set<URL> = []
    private var loading: Set<URL> = []
    private var listeners: [UUID: () -> Void] = [:]
    private let session = URLSession(configuration: .ephemeral)

    func image(for server: LocalServer) -> NSImage? {
        guard let url = server.iconURL ?? URL(string: "/favicon.ico", relativeTo: server.url)?.absoluteURL else { return nil }
        if let image = images[url] { return image }
        load(url)
        return nil
    }

    func addListener(_ body: @escaping () -> Void) -> UUID {
        let id = UUID()
        listeners[id] = body
        return id
    }

    func removeListener(_ id: UUID) { listeners[id] = nil }

    private func load(_ url: URL) {
        guard !failed.contains(url), loading.insert(url).inserted else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        let session = session
        Task { @MainActor in
            var image: NSImage?
            if let (data, response) = try? await session.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1_000_000,
               let decoded = NSImage(data: data), decoded.isValid, decoded.size.width > 1 {
                image = decoded
            }
            self.loading.remove(url)
            guard let image else { self.failed.insert(url); return }
            self.images[url] = image
            self.listeners.values.forEach { $0() }
        }
    }
}
