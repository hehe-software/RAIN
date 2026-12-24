// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

@MainActor
protocol LibraryHost: AnyObject {
    /// Creates and selects a new tab in this window's captured origin space, for both Open commands.
    /// Never navigates the previously selected tab in place.
    func open(_ url: URL)
    func open(_ urls: [URL])
    func close()
}

extension LibraryHost {
    func open(_ urls: [URL]) { for url in urls { open(url) } }
}

@MainActor
@Observable
final class LibraryState {
    let windowID: UUID
    private(set) var originSpace: SpaceKey?
    private(set) var scope: LibraryPanelScope = .privateWindow
    private(set) var generation: UInt64 = 0
    private(set) var isOpen = false
    var section: LibrarySection
    var query = ""
    var unreadOnly = false
    var sort: LibrarySort = .original
    var selection: Set<UUID> = []
    var profileName: String?
    @ObservationIgnored private let defaults: UserDefaults

    init(windowID: UUID = UUID(), defaults: UserDefaults = TestHostIsolation.defaults) {
        self.windowID = windowID
        self.defaults = defaults
        section = .downloads
    }

    var layout: LibraryLayout {
        get { defaults.string(forKey: "library.layout.\(section.rawValue)").flatMap(LibraryLayout.init(rawValue:)) ?? section.defaultLayout }
        set { defaults.set(newValue.rawValue, forKey: "library.layout.\(section.rawValue)") }
    }

    func open(section: LibrarySection, originSpace: SpaceKey?, scope: LibraryPanelScope) {
        self.originSpace = originSpace
        self.scope = scope
        isOpen = true
        select(section)
    }

    func select(_ section: LibrarySection) {
        invalidate()
        self.section = section
        query = ""
        selection = []
        unreadOnly = false
        sort = .original
    }

    func invalidate() { generation &+= 1 }
    func close() { invalidate(); isOpen = false; selection = [] }
}

@MainActor
struct LibraryRequest {
    let windowID: UUID
    let originSpace: SpaceKey?
    let scope: LibraryPanelScope
    let generation: UInt64
    let query: String
    let unreadOnly: Bool
    let sort: LibrarySort
    let isCurrent: () -> Bool

    func check() throws {
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
    }

    func profile() throws -> UUID {
        try check()
        guard case .profile(let id) = scope else {
            throw BrowserLibraryStore.LibraryError.privateBrowsingRejected
        }
        return id
    }
}
