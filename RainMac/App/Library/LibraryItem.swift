// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

struct LibraryItem: Identifiable, Equatable {
    let id: UUID
    let section: LibrarySection
    var title: String
    var secondary: String
    var url: URL
    var date: Date
    var size: Int64? = nil
    var progress: Double? = nil
    var isDownloading = false
    var isRead = false
    var downloadPhase: DownloadPhase? = nil
    var file: LibraryFileReference? = nil
    var fileMissing = true
    var server: LocalServer? = nil
}

struct LibraryGroup: Equatable {
    let id: String
    let title: String
    var items: [LibraryItem]
}

enum LibraryAction: Equatable {
    case open, openInNewTab, copyAddress, remove
    case add(URL, String), rename(String), reorder([UUID]), moveUp, moveDown
    case markRead(Bool), clearHistory(BrowserLibraryStore.HistoryClearRange)
    case cancel, retry, reveal, preview
}

enum LibraryEffect {
    case none
    case open([URL])
    case copy(String)
}

struct LibraryFileReference: Equatable {
    let destination: URL?
    let bookmark: Data?
}
