// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

@MainActor
final class DownloadsSource: LibrarySectionSource {
    let section = LibrarySection.downloads
    let list: DownloadList
    private let refreshFolderNotice: () -> Void
    private let cancelDownload: (UUID) -> Void
    private let retryDownload: (UUID) -> Void
    private let removeDownload: (UUID) -> Void
    var folderNotice: String? { list.folderNotice }

    init(list: DownloadList, cancel: @escaping (UUID) -> Void,
         retry: @escaping (UUID) -> Void, remove: @escaping (UUID) -> Void,
         refreshFolderNotice: @escaping () -> Void = {}) {
        self.list = list
        self.refreshFolderNotice = refreshFolderNotice
        cancelDownload = cancel
        retryDownload = retry
        removeDownload = remove
    }

    convenience init(coordinator: DownloadCoordinator) {
        self.init(list: coordinator.list, cancel: { coordinator.cancel(id: $0) },
                  retry: { coordinator.retry(id: $0) }, remove: { coordinator.remove(id: $0) },
                  refreshFolderNotice: { coordinator.refreshFolderNotice() })
    }

    func activate() { refreshFolderNotice() }

    func load(_ request: LibraryRequest) async throws -> [LibraryGroup] {
        try request.check()
        let items = list.items.map { item in
            let active = item.phase == .inProgress
            let expected = item.expectedBytes ?? 0
            let progress = active && expected > 0 ? min(1, max(0, Double(item.receivedBytes) / Double(expected))) : nil
            let bytes = ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file)
            let remaining = ByteCountFormatter.string(fromByteCount: max(0, expected - item.receivedBytes), countStyle: .file)
            let fileMissing = item.phase != .completed || (item.destination.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true)
            let status = active ? (expected > 0 ? "\(remaining) remaining" : "\(bytes) received") : "\(item.phase.label) · \(bytes)"
            return LibraryItem(id: item.id, section: section, title: item.name,
                               secondary: status + (item.isPrivate ? " · Private" : ""),
                               url: item.sourceURL, date: item.date, size: item.receivedBytes,
                               progress: progress, isDownloading: active, downloadPhase: item.phase,
                               file: item.phase == .completed ? LibraryFileReference(destination: item.destination, bookmark: item.bookmark) : nil,
                               fileMissing: fileMissing)
        }
        return [LibraryGroup(id: "downloads", title: "", items: matching(items, request: request))]
    }

    func perform(_ action: LibraryAction, items: [LibraryItem], request: LibraryRequest) async throws -> LibraryEffect {
        try request.check()
        let ids = Set(items.map(\.id))
        for item in list.items.filter({ ids.contains($0.id) }) {
            try request.check()
            switch action {
            case .cancel: cancelDownload(item.id)
            case .retry: retryDownload(item.id)
            case .remove: removeDownload(item.id)
            case .open, .openInNewTab, .reveal:
                guard item.phase == .completed,
                      let access = LibraryFileAccess(LibraryFileReference(destination: item.destination, bookmark: item.bookmark)) else { continue }
                if action == .reveal {
                    NSWorkspace.shared.activateFileViewerSelecting([access.url])
                    access.close()
                } else {
                    NSWorkspace.shared.open(access.url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                        Task { @MainActor in access.close() }
                    }
                }
            default: break
            }
        }
        return .none
    }

    func observe(_ changed: @escaping () -> Void) -> LibrarySourceObservation {
        LibrarySourceObservation(delay: .milliseconds(250), read: {
            _ = self.list.revision
            _ = self.list.folderNotice
            for item in self.list.items {
                _ = item.receivedBytes; _ = item.expectedBytes; _ = item.phase
                _ = item.name; _ = item.destination; _ = item.bookmark
            }
        }, changed: changed)
    }
}
