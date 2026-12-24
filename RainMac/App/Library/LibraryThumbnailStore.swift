// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuickLookThumbnailing

@MainActor
final class LibraryThumbnailStore {
    private struct Work {
        let reference: LibraryFileReference
        let key: NSString
        let completion: (NSImage?) -> Void
        var request: QLThumbnailGenerator.Request?
        var access: LibraryFileAccess?
    }
    private let generator = QLThumbnailGenerator()
    private let cache = NSCache<NSString, NSImage>()
    private var work: [UUID: Work] = [:]
    private var queue: [UUID] = []

    init() { cache.totalCostLimit = 12 * 1024 * 1024; cache.countLimit = 300 }

    @discardableResult
    func request(id: UUID, file: LibraryFileReference, completion: @escaping (NSImage?) -> Void) -> UUID {
        let token = UUID()
        let size = NSSize(width: ChromeTokens.Arc.libraryCard.width, height: ChromeTokens.Arc.libraryPreviewHeight)
        let key = "\(id):\(file.destination?.absoluteString ?? ""):\(size)" as NSString
        if let image = cache.object(forKey: key) {
            completion(image); return token
        }
        work[token] = Work(reference: file, key: key, completion: completion)
        queue.append(token)
        pump()
        return token
    }

    func cancel(_ token: UUID) {
        guard let item = work.removeValue(forKey: token) else { return }
        if let request = item.request { generator.cancel(request) }
        item.access?.close()
        queue.removeAll { $0 == token }
        pump()
    }

    func cancelAll(clearCache: Bool = false) {
        let pending = work
        work.removeAll(); queue.removeAll()
        for item in pending.values {
            if let request = item.request { generator.cancel(request) }
            item.access?.close()
        }
        if clearCache { cache.removeAllObjects() }
    }

    deinit {
        for item in work.values {
            if let request = item.request { generator.cancel(request) }
            item.access?.close()
        }
    }

    private func pump() {
        while work.values.filter({ $0.request != nil }).count < 2, !queue.isEmpty {
            let token = queue.removeFirst()
            guard var item = work[token] else { continue }
            guard let access = LibraryFileAccess(item.reference) else {
                work[token] = nil; item.completion(nil); continue
            }
            let request = QLThumbnailGenerator.Request(fileAt: access.url, size: NSSize(width: ChromeTokens.Arc.libraryCard.width, height: ChromeTokens.Arc.libraryPreviewHeight), scale: 2, representationTypes: .thumbnail)
            item.access = access; item.request = request; work[token] = item
            generator.generateBestRepresentation(for: request) { [weak self] representation, _ in
                let image = representation?.nsImage
                Task { @MainActor [weak self] in
                    guard let self, let finished = self.work.removeValue(forKey: token) else { return }
                    finished.access?.close()
                    if let image {
                        let cost = image.representations.map { $0.pixelsWide * $0.pixelsHigh * 4 }.max() ?? 0
                        self.cache.setObject(image, forKey: finished.key, cost: cost)
                    }
                    finished.completion(image)
                    self.pump()
                }
            }
        }
    }
}
