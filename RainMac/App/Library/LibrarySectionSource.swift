// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

@MainActor
protocol LibrarySectionSource: AnyObject {
    var section: LibrarySection { get }
    func load(_ request: LibraryRequest) async throws -> [LibraryGroup]
    func perform(_ action: LibraryAction, items: [LibraryItem], request: LibraryRequest) async throws -> LibraryEffect
    func observe(_ changed: @escaping () -> Void) -> LibrarySourceObservation
}

@MainActor
final class LibrarySourceObservation {
    private let read: () -> Void
    private let changed: () -> Void
    private let delay: Duration
    private var pending: Task<Void, Never>?
    private var active = true

    init(delay: Duration = .zero, read: @escaping () -> Void, changed: @escaping () -> Void) {
        self.delay = delay
        self.read = read
        self.changed = changed
        arm()
    }

    private func arm() {
        guard active else { return }
        withObservationTracking(read, onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.active else { return }
                self.arm()
                guard self.pending == nil else { return }
                let delay = self.delay
                self.pending = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: delay)
                    guard let self, self.active, !Task.isCancelled else { return }
                    self.pending = nil
                    self.changed()
                }
            }
        })
    }

    func cancel() { active = false; pending?.cancel(); pending = nil }
    var isActive: Bool { active }
    deinit { pending?.cancel() }
}

extension LibrarySectionSource {
    func matching(_ items: [LibraryItem], request: LibraryRequest) -> [LibraryItem] {
        var result = items.filter {
            request.query.isEmpty || ($0.title + " " + $0.url.absoluteString).localizedCaseInsensitiveContains(request.query)
        }
        switch request.sort {
        case .original: break
        case .title: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .newest: result.sort { $0.date > $1.date }
        }
        return result
    }

    func linkEffect(_ action: LibraryAction, items: [LibraryItem]) -> LibraryEffect {
        switch action {
        case .open, .openInNewTab: .open(items.map(\.url))
        case .copyAddress: .copy(items.map { $0.url.absoluteString }.joined(separator: "\n"))
        default: .none
        }
    }
}

@MainActor
final class HistorySource: LibrarySectionSource {
    let section = LibrarySection.history
    private let library: BrowserLibraryController
    init(library: BrowserLibraryController) { self.library = library }

    func load(_ request: LibraryRequest) async throws -> [LibraryGroup] {
        try request.check()
        guard case .profile(let profile) = request.scope else { return [] }
        let rows = try await library.history(matching: request.query, limit: 500, profileID: profile)
        try request.check()
        let calendar = Calendar.current
        var groups: [LibraryGroup] = []
        for row in rows {
            let day = calendar.startOfDay(for: row.lastVisit)
            let key = String(day.timeIntervalSince1970)
            let title = calendar.isDateInToday(day) ? "Today" : calendar.isDateInYesterday(day) ? "Yesterday" : day.formatted(date: .abbreviated, time: .omitted)
            let item = LibraryItem(id: row.id, section: section, title: row.title, secondary: row.lastVisit.formatted(date: .omitted, time: .shortened), url: row.url, date: row.lastVisit)
            if groups.last?.id == key { groups[groups.count - 1].items.append(item) }
            else { groups.append(LibraryGroup(id: key, title: title, items: [item])) }
        }
        return groups
    }

    func perform(_ action: LibraryAction, items: [LibraryItem], request: LibraryRequest) async throws -> LibraryEffect {
        let profile = try request.profile()
        if case .clearHistory(let range) = action {
            try await library.clearHistory(profileID: profile, range: range)
            try request.check()
            return .none
        }
        return linkEffect(action, items: items)
    }

    func observe(_ changed: @escaping () -> Void) -> LibrarySourceObservation {
        LibrarySourceObservation(read: { _ = self.library.revision; _ = self.library.isAvailable; _ = self.library.spaceLibrary }, changed: changed)
    }
}

@MainActor
final class BookmarksSource: LibrarySectionSource {
    let section = LibrarySection.bookmarks
    private let library: BrowserLibraryController
    init(library: BrowserLibraryController) { self.library = library }

    func load(_ request: LibraryRequest) async throws -> [LibraryGroup] {
        try request.check()
        guard case .profile(let profile) = request.scope else { return [] }
        let rows = try await library.bookmarks(profileID: profile)
        try request.check()
        let items = rows.map { LibraryItem(id: $0.id, section: section, title: $0.title, secondary: $0.url.host ?? "", url: $0.url, date: $0.created) }
        return [LibraryGroup(id: "bookmarks", title: "", items: matching(items, request: request))]
    }

    func perform(_ action: LibraryAction, items: [LibraryItem], request: LibraryRequest) async throws -> LibraryEffect {
        let profile = try request.profile()
        let ids = items.map(\.id)
        switch action {
        case .add(let url, let title):
            _ = try await library.addBookmark(url: url, title: title, privacy: .normal, profileID: profile)
            try request.check()
        case .rename(let title):
            guard ids.count == 1, let id = ids.first else { return .none }
            _ = try await library.renameBookmark(id: id, title: title, privacy: .normal, profileID: profile)
            try request.check()
        case .remove:
            for id in ids {
                try request.check()
                try await library.removeBookmark(id: id, privacy: .normal, profileID: profile)
                try request.check()
            }
        case .reorder(let order):
            guard request.query.isEmpty, request.sort == .original else { return .none }
            try await library.reorderBookmarks(ids: order, privacy: .normal, profileID: profile)
            try request.check()
        case .moveUp, .moveDown:
            guard request.query.isEmpty, request.sort == .original, ids.count == 1 else { return .none }
            var order = try await library.bookmarks(profileID: profile).map(\.id)
            try request.check()
            guard let index = order.firstIndex(of: ids[0]) else { return .none }
            let other = index + (action == .moveUp ? -1 : 1)
            guard order.indices.contains(other) else { return .none }
            order.swapAt(index, other)
            try await library.reorderBookmarks(ids: order, privacy: .normal, profileID: profile)
            try request.check()
        default:
            return linkEffect(action, items: items)
        }
        return .none
    }

    func observe(_ changed: @escaping () -> Void) -> LibrarySourceObservation {
        LibrarySourceObservation(read: { _ = self.library.bookmarkRevision; _ = self.library.isAvailable; _ = self.library.spaceLibrary }, changed: changed)
    }
}

@MainActor
final class ReadingListSource: LibrarySectionSource {
    let section = LibrarySection.readingList
    private let library: BrowserLibraryController
    init(library: BrowserLibraryController) { self.library = library }

    func load(_ request: LibraryRequest) async throws -> [LibraryGroup] {
        try request.check()
        guard case .profile(let profile) = request.scope else { return [] }
        let rows = try await library.readingList(profileID: profile)
        try request.check()
        let items = rows.filter { !request.unreadOnly || !$0.isRead }.map {
            LibraryItem(id: $0.id, section: section, title: $0.title, secondary: $0.url.host ?? "", url: $0.url, date: $0.created, isRead: $0.isRead)
        }
        return [LibraryGroup(id: "readingList", title: "", items: matching(items, request: request))]
    }

    func perform(_ action: LibraryAction, items: [LibraryItem], request: LibraryRequest) async throws -> LibraryEffect {
        let profile = try request.profile()
        for item in items {
            switch action {
            case .open, .openInNewTab, .markRead:
                let read: Bool
                if case .markRead(let value) = action { read = value } else { read = true }
                try await library.setReadingListRead(id: item.id, isRead: read, privacy: .normal, profileID: profile)
            case .remove:
                try await library.removeReadingList(id: item.id, privacy: .normal, profileID: profile)
            default: break
            }
            try request.check()
        }
        return linkEffect(action, items: items)
    }

    func observe(_ changed: @escaping () -> Void) -> LibrarySourceObservation {
        LibrarySourceObservation(read: { _ = self.library.readingListRevision; _ = self.library.isAvailable; _ = self.library.spaceLibrary }, changed: changed)
    }
}
