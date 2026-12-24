// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import XCTest
@testable import RainMac

@MainActor
final class StartPageContentTests: XCTestCase {
    func testFavoritesReadingAndPlaylistShelves() {
        let bookmarks = (0..<14).map { index in
            BrowserLibraryStore.Bookmark(
                id: UUID(),
                url: URL(string: "https://fav\(index).example/")!,
                title: index == 0 ? "   " : "Favorite \(index)",
                sortOrder: index,
                created: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }
        let favorites = StartPageContent.favorites(from: bookmarks)
        XCTAssertEqual(favorites.count, 14)
        XCTAssertEqual(favorites.map(\.title), ["fav0.example"] + (1..<14).map { "Favorite \($0)" })
        XCTAssertEqual(favorites.first?.monogram, "F")

        let now = Date(timeIntervalSince1970: 10_000)
        let entries = [
            reading(title: "Read already", created: now, isRead: true),
            reading(title: "Newest", created: now, isRead: false),
            reading(title: "Older", created: now.addingTimeInterval(-10), isRead: false),
            reading(title: "Third", created: now.addingTimeInterval(-20), isRead: false),
            reading(title: "Fourth", created: now.addingTimeInterval(-30), isRead: false),
            reading(title: "Fifth", created: now.addingTimeInterval(-40), isRead: false),
            reading(title: "Sixth", created: now.addingTimeInterval(-50), isRead: false),
        ]
        let unread = StartPageContent.unread(from: entries, limit: 5)
        XCTAssertEqual(unread.map(\.title), ["Newest", "Older", "Third", "Fourth", "Fifth"])

        let today = Date(timeIntervalSince1970: 20_000)
        let yesterday = today.addingTimeInterval(-86_400)
        let addedToday = item(title: "Added", dateAdded: today, lastPlayed: nil)
        let playedYesterday = item(title: "Played", dateAdded: yesterday.addingTimeInterval(-100), lastPlayed: yesterday)
        let playedLater = item(title: "Again", dateAdded: yesterday, lastPlayed: today.addingTimeInterval(30))
        let shelf = StartPageContent.playlist(
            recentlyPlayed: [playedYesterday, playedLater],
            added: [addedToday, playedLater],
            profileID: BrowserProfile.personalID,
            profilePresence: { _ in .exists },
            limit: 6
        )
        XCTAssertEqual(shelf.map(\.title), ["Again", "Added", "Played"])

        let many = (0..<10).map { index in
            item(title: "Item \(index)", dateAdded: today.addingTimeInterval(TimeInterval(index)), lastPlayed: nil)
        }
        XCTAssertEqual(
            StartPageContent.playlist(
                recentlyPlayed: [],
                added: many,
                profileID: BrowserProfile.personalID,
                profilePresence: { _ in .exists },
                limit: 8
            ).count,
            8
        )
    }

    func testPlaylistShelfKeepsOnlyTheCurrentProfilesItemsBeforeTheCap() {
        let profileA = UUID()
        let profileB = UUID()
        let deleted = UUID()
        let living: Set<UUID> = [profileA, profileB, BrowserProfile.personalID]
        let presence: (UUID) throws -> PlaylistProfilePresence = { id in
            living.contains(id) ? .exists : .confirmedAbsent
        }
        let now = Date(timeIntervalSince1970: 50_000)
        let fromA = item(title: "From A", dateAdded: now, lastPlayed: nil, profileID: profileA)
        let fromB = (0..<8).map { index in
            item(
                title: "From B \(index)",
                dateAdded: now.addingTimeInterval(TimeInterval(index + 1)),
                lastPlayed: nil,
                profileID: profileB
            )
        }
        let nullOrigin = item(title: "Legacy", dateAdded: now.addingTimeInterval(-10), lastPlayed: nil, profileID: nil)
        let deletedOrigin = item(title: "Gone", dateAdded: now.addingTimeInterval(-5), lastPlayed: nil, profileID: deleted)
        let recently = fromB + [fromA]
        let added = [nullOrigin, deletedOrigin]

        let shelfA = StartPageContent.playlist(
            recentlyPlayed: recently,
            added: added,
            profileID: profileA,
            profilePresence: presence
        )
        XCTAssertEqual(shelfA.map(\.id), [fromA.id])

        let shelfB = StartPageContent.playlist(
            recentlyPlayed: recently,
            added: added,
            profileID: profileB,
            profilePresence: presence,
            limit: 6
        )
        XCTAssertEqual(shelfB.count, 6)
        XCTAssertTrue(shelfB.allSatisfy { $0.browserProfileID == profileB })
        XCTAssertFalse(shelfB.contains { $0.id == fromA.id })
        XCTAssertEqual(shelfB.map(\.title), (2...7).reversed().map { "From B \($0)" })

        let personal = StartPageContent.playlist(
            recentlyPlayed: recently,
            added: added,
            profileID: BrowserProfile.personalID,
            profilePresence: presence
        )
        XCTAssertEqual(personal.map(\.title), ["Gone", "Legacy"])

        struct ProfileLookupError: Error {}
        let failed: (UUID) throws -> PlaylistProfilePresence = { _ in throw ProfileLookupError() }
        let personalWhenUnknown = StartPageContent.playlist(
            recentlyPlayed: recently,
            added: added,
            profileID: BrowserProfile.personalID,
            profilePresence: failed
        )
        XCTAssertFalse(personalWhenUnknown.contains { $0.browserProfileID == profileB })
        XCTAssertEqual(personalWhenUnknown.map(\.title), ["Legacy"])
        let shelfBWhenUnknown = StartPageContent.playlist(
            recentlyPlayed: recently,
            added: added,
            profileID: profileB,
            profilePresence: failed,
            limit: 6
        )
        XCTAssertTrue(shelfBWhenUnknown.isEmpty)
        let sample = fromB[0]
        XCTAssertFalse(StartPageContent.owns(sample, profileID: BrowserProfile.personalID, profilePresence: failed))
        XCTAssertFalse(StartPageContent.owns(sample, profileID: profileB, profilePresence: failed))
        XCTAssertFalse(StartPageContent.owns(sample, profileID: profileA, profilePresence: failed))

        let crowded = StartPageContent(
            favorites: [],
            reading: [],
            playlist: fromB + [fromA, nullOrigin]
        )
        XCTAssertTrue(StartPageContent.visible(isPrivate: true, content: crowded).playlist.isEmpty)
    }

    func testPrivateStartPageKeepsNoPersonalRows() {
        let content = StartPageContent(
            favorites: [StartPageFavorite(id: UUID(), url: URL(string: "https://a.example/")!, title: "A", host: "a.example", monogram: "A")],
            reading: [StartPageReadingItem(id: UUID(), url: URL(string: "https://b.example/")!, title: "B", host: "b.example")],
            playlist: [item(title: "Song", dateAdded: Date(), lastPlayed: Date())]
        )
        XCTAssertEqual(StartPageContent.visible(isPrivate: true, content: content), .empty)

        let model = StartPageModel()
        model.note(isPrivate: false, profileID: UUID())
        model.show(content)
        XCTAssertEqual(model.favorites.count, 1)
        let other = UUID()
        model.note(isPrivate: false, profileID: other)
        XCTAssertTrue(model.favorites.isEmpty)
        XCTAssertEqual(model.profileID, other)
        model.show(content)
        model.note(isPrivate: true, profileID: nil)
        model.show(content)
        XCTAssertTrue(model.isPrivate)
        XCTAssertTrue(model.favorites.isEmpty)
        XCTAssertTrue(model.reading.isEmpty)
        XCTAssertTrue(model.playlist.isEmpty)
    }

    func testStartPageProfileSettingsImageAndFrequentHistoryFlow() async throws {
        let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let root = try delegate.supportDirectory().get().appendingPathComponent("start-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = BrowserProfile.personalID
        let settingsStore = StartPageSettingsStore(root: root)
        let model = StartPageModel()
        model.configure(store: settingsStore)
        model.note(isPrivate: false, profileID: profile)
        model.move(.playlist, before: .localServers)
        model.setHidden(.readingList, hidden: true)
        model.setSize(.favorites, size: .large)
        model.setLayout(.grid)
        XCTAssertEqual(settingsStore.load(profileID: profile), model.settings)
        let reopened = StartPageModel()
        reopened.configure(store: settingsStore)
        reopened.note(isPrivate: false, profileID: profile)
        XCTAssertEqual(reopened.settings.visibleSections.prefix(3), [.favorites, .playlist, .localServers])
        XCTAssertTrue(reopened.settings.isHidden(.readingList))
        XCTAssertEqual(reopened.settings.size(of: .favorites), .large)
        XCTAssertEqual(reopened.settings.layout, .grid)

        // Regression: a second window must mutate the shared profile, not its stale snapshot.
        model.setHidden(.recentlyClosed, hidden: false)
        reopened.setSize(.favorites, size: .small)
        XCTAssertFalse(reopened.settings.isHidden(.recentlyClosed))
        XCTAssertEqual(model.settings.size(of: .favorites), .small)
        XCTAssertEqual(settingsStore.load(profileID: profile), model.settings)
        let separate = StartPageModel()
        separate.configure(store: settingsStore)
        separate.note(isPrivate: false, profileID: UUID())
        XCTAssertTrue(separate.settings.isHidden(.recentlyClosed))

        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 5000, pixelsHigh: 10, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let source = root.appendingPathComponent("source.tiff")
        try XCTUnwrap(rep.representation(using: .tiff, properties: [:])).write(to: source)
        await model.setBackground(url: source)
        let imageURL = settingsStore.imageURL(profileID: profile)
        let imported = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: imageURL)))
        XCTAssertLessThanOrEqual(max(imported.pixelsWide, imported.pixelsHigh), 4096)
        XCTAssertEqual(settingsStore.load(profileID: profile).backgroundFileName, imageURL.lastPathComponent)
        let decoded = try XCTUnwrap(model.background)
        XCTAssertTrue(reopened.background === decoded)
        XCTAssertNil(separate.background)
        // Drop both profile consumers, then exercise the persisted image's worker decode.
        model.note(isPrivate: false, profileID: UUID())
        reopened.note(isPrivate: false, profileID: UUID())
        model.note(isPrivate: false, profileID: profile)
        for _ in 0..<100 {
            if model.background != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(model.background)
        reopened.note(isPrivate: false, profileID: profile)
        XCTAssertTrue(model.background === reopened.background)
        // Removing in either window invalidates the same decoded cache.
        reopened.removeBackground()
        XCTAssertNil(model.background)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageURL.path))
        XCTAssertNil(settingsStore.load(profileID: profile).backgroundFileName)
        let beforePrivate = try Data(contentsOf: root.appendingPathComponent("StartPage/\(profile.uuidString)-page.json"))
        model.note(isPrivate: true, profileID: profile)
        model.setHidden(.favorites, hidden: true)
        await model.setBackground(url: source)
        model.removeBackground()
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageURL.path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("StartPage/\(profile.uuidString)-page.json")), beforePrivate)
        XCTAssertNil(model.background)

        let library = try await BrowserLibraryStore.open(at: root.appendingPathComponent("library.sqlite"))
        let favorite = URL(string: "https://favorite.example/")!
        let frequent = URL(string: "https://frequent.example/path")!
        let newer = URL(string: "https://newer.example/")!
        let older = URL(string: "https://older.example/")!
        let once = URL(string: "https://once.example/")!
        for (url, count, stamp) in [(favorite, 5, 10.0), (frequent, 3, 20.0), (older, 2, 30.0), (newer, 2, 40.0), (once, 1, 50.0)] {
            for _ in 0..<count {
                try await library.recordVisit(url: url, title: "", date: Date(timeIntervalSince1970: stamp), privacy: .normal, profileID: profile)
            }
        }
        _ = try await library.addBookmark(url: favorite, title: "Favorite", privacy: .normal, profileID: profile)
        let history = try await library.frequentHistory(limit: 48, profileID: profile)
        XCTAssertEqual(history.map(\.url), [favorite, frequent, newer, older])
        let otherProfile = try await library.frequentHistory(limit: 48, profileID: UUID())
        XCTAssertTrue(otherProfile.isEmpty)
        let bookmarks = try await library.bookmarks(profileID: profile)
        model.note(isPrivate: false, profileID: profile)
        model.show(StartPageContent(favorites: StartPageContent.favorites(from: bookmarks), reading: [], playlist: []))
        model.onLoadExtras = { _ in (history, [ClosedTabEntry(id: UUID(), url: frequent)]) }
        await model.refreshExtras()
        XCTAssertEqual(model.suggestions.map(\.url), [frequent, newer, older])
        XCTAssertEqual(model.recentlyClosed.first?.path, "/path")
        var opened: URL?
        model.onOpenInNewTab = { opened = $0 }
        model.openInNewTab(frequent)
        XCTAssertEqual(opened, frequent)
        model.note(isPrivate: true, profileID: nil)
        XCTAssertTrue(model.suggestions.isEmpty && model.recentlyClosed.isEmpty)
    }

    private func reading(title: String, created: Date, isRead: Bool) -> BrowserReadingListEntry {
        BrowserReadingListEntry(
            id: UUID(),
            url: URL(string: "https://\(title.filter(\.isLetter).lowercased()).example/")!,
            title: title,
            summary: "",
            thumbnail: nil,
            created: created,
            isRead: isRead
        )
    }

    private func item(title: String, dateAdded: Date, lastPlayed: Date?, profileID: UUID? = nil) -> PlaylistItem {
        PlaylistItem(
            id: UUID(),
            title: title,
            subtitle: "example",
            pageURL: nil,
            streamURL: nil,
            streamKind: nil,
            thumbnailURL: nil,
            duration: nil,
            dateAdded: dateAdded,
            order: 0,
            folderID: PlaylistFolder.defaultID,
            lastPosition: 0,
            lastPlayed: lastPlayed,
            storageState: .none,
            storageBookmark: nil,
            storageBytes: 0,
            browserProfileID: profileID
        )
    }
}
