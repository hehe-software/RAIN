// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

final class CommandBarModelTests: XCTestCase {
    private let engine = SearchEngine.duckDuckGo
    private let windowID = UUID()
    private let otherWindowID = UUID()
    private let profileID = UUID()

    func testAddressOrSearchRowIsFirst() {
        let search = CommandBarModel.rank(input(query: "hello"))
        guard case let .address(address) = search.first else {
            XCTFail("search row missing")
            return
        }
        XCTAssertTrue(address.isSearch)
        XCTAssertEqual(address.url, engine.queryURL("hello"))
        XCTAssertEqual(address.title, "Search with DuckDuckGo")

        let direct = CommandBarModel.rank(input(query: "https://rain.example/docs"))
        guard case let .address(open) = direct.first else {
            XCTFail("address row missing")
            return
        }
        XCTAssertFalse(open.isSearch)
        XCTAssertEqual(open.url, URL(string: "https://rain.example/docs"))
        XCTAssertEqual(direct.first?.kindHint, "Open")
    }

    func testHostPrefixTabBeatsHistoryTitleSubstring() {
        let tab = CommandBarTab(
            id: UUID(),
            windowID: windowID,
            title: "Notes",
            host: "www.rain.example",
            url: URL(string: "https://www.rain.example/")!
        )
        let history = location(
            title: "Rain notes",
            host: "other.example",
            visitCount: 40,
            recency: Date(timeIntervalSince1970: 2_000)
        )
        let rows = CommandBarModel.rank(input(query: "rain", tabs: [tab], history: [history]))
        XCTAssertEqual(rows.map(\.id), [
            "commandBar.address",
            "commandBar.tab.\(tab.id.uuidString)",
            "commandBar.history.\(history.id.uuidString)",
        ])
    }

    /// `mac-address-suggestions` D4: a host prefix beats a title prefix, the visit score
    /// orders rows of one match class, and what the typed text led to before comes first.
    func testHistoryRanksByMatchThenVisitScoreThenPicks() {
        let now = Date()
        func place(_ title: String, _ host: String, score: Double, pick: Double = 0) -> CommandBarLocation {
            CommandBarLocation(id: UUID(), url: URL(string: "https://\(host)/\(UUID().uuidString)")!, title: title, visitCount: 1,
                               recency: now, score: score, scoreAt: now, pickExact: pick)
        }
        let hostMatch = place("Other", "docs.example", score: 0)
        let titleMatch = place("Docs guide", "other.example", score: 3)
        let lowScore = place("Docs", "docs.example", score: 2)
        let highScore = place("Docs", "docs.example", score: 8)
        func order(_ history: [CommandBarLocation]) -> [UUID] {
            CommandBarModel.rank(input(query: "docs", history: history)).compactMap { row -> UUID? in
                if case let .history(location) = row { return location.id }
                return nil
            }
        }
        XCTAssertEqual(order([titleMatch, lowScore, hostMatch, highScore]),
                       [highScore.id, lowScore.id, hostMatch.id, titleMatch.id])
        // Picked before for this text, a title match leads.
        let picked = place("Docs guide", "picked.example", score: 3, pick: 1)
        XCTAssertEqual(order([titleMatch, lowScore, hostMatch, highScore, picked]).first, picked.id)
        // Every word must match the title or the address.
        XCTAssertNil(CommandBarModel.matchClass(url: URL(string: "https://docs.example/")!, title: "Docs", query: "docs zebra"))
        XCTAssertEqual(CommandBarModel.matchClass(url: URL(string: "https://www.docs.example/")!, title: "X", query: "docs.example"), 1000)
        XCTAssertEqual(CommandBarModel.matchClass(url: URL(string: "https://docs.example/deep/page")!, title: "X", query: "docs.example"), 850,
                       "Only the host's front page is an exact match for a typed host")
        // A page this exact text led to stays listed even when it doesn't contain the text.
        XCTAssertNotNil(CommandBarModel.placeTotal(place("Elsewhere", "elsewhere.example", score: 1, pick: 1), query: "docs", bonus: 0))
        // A search chosen in the field learns nothing; rows and addresses learn.
        let search = CommandBarAddress(url: URL(string: "https://search.example/?q=docs")!, title: "Search", subtitle: "docs", isSearch: true)
        let address = CommandBarAddress(url: URL(string: "https://docs.example/")!, title: "docs.example", subtitle: "", isSearch: false)
        XCTAssertEqual(CommandBarModel.visitContext(for: .address(search), typed: "docs"), .init(kind: .link))
        XCTAssertEqual(CommandBarModel.visitContext(for: .address(address), typed: "docs"), .init(kind: .typed, pick: "docs"))
        XCTAssertEqual(CommandBarModel.visitContext(for: .history(highScore), typed: "do"), .init(kind: .typed, pick: "do"))
    }

    /// `mac-address-suggestions` D7: the host completes while it's being typed (with its
    /// port), the row's address past it; nothing for spaces, a typed scheme or non-places.
    func testInlineCompletionCompletesTheHostThenTheAddress() throws {
        let page = CommandBarLocation(id: UUID(), url: URL(string: "https://www.github.com/rom/rain#top")!, title: "Rain",
                                      visitCount: 1, recency: Date())
        let local = CommandBarLocation(id: UUID(), url: URL(string: "http://127.0.0.1:8085/app")!, title: "Local",
                                       visitCount: 1, recency: Date())
        let rows: [CommandBarRow] = [.history(page), .history(local)]
        let host = try XCTUnwrap(CommandBarModel.inlineCompletion(typed: "Gi", rows: rows))
        XCTAssertEqual(host.text, "Github.com")
        XCTAssertEqual(host.url.absoluteString, "https://www.github.com/", "Shown without www., opened on the host the site uses")
        let path = try XCTUnwrap(CommandBarModel.inlineCompletion(typed: "github.com/r", rows: rows))
        XCTAssertEqual(path.text, "github.com/rom/rain")
        XCTAssertEqual(path.url, page.url)
        XCTAssertEqual(CommandBarModel.inlineCompletion(typed: "127.0", rows: rows)?.text, "127.0.0.1:8085")
        XCTAssertNil(CommandBarModel.inlineCompletion(typed: "github.com", rows: rows), "Nothing left to add")
        XCTAssertNil(CommandBarModel.inlineCompletion(typed: "gi hub", rows: rows))
        XCTAssertNil(CommandBarModel.inlineCompletion(typed: "https://gi", rows: rows))
        XCTAssertNil(CommandBarModel.inlineCompletion(typed: "gi", rows: [.command(CommandBarCommandOffer(kind: .copyAddress, title: "Copy", enabled: true, tabID: nil))]))
    }

    /// The same page appeared as History twice, and the
    /// window's own tab was offered as "Switch to Tab".
    func testOneRowPerAddressAndNoSwitchToTheCurrentTab() {
        let page = URL(string: "https://Notes.example/day#top")!
        func at(_ url: URL, _ title: String) -> CommandBarLocation {
            CommandBarLocation(id: UUID(), url: url, title: title, visitCount: 1, recency: Date(timeIntervalSince1970: 1))
        }
        let current = CommandBarTab(id: UUID(), windowID: windowID, title: "Notes today", host: "notes.example",
                                    url: URL(string: "https://notes.example/current")!)
        let open = CommandBarTab(id: UUID(), windowID: windowID, title: "Notes day", host: "notes.example",
                                 url: URL(string: "https://notes.example/day")!)
        let favoriteOfOpen = at(page, "Notes day")
        let favorite = at(URL(string: "https://notes.example/archive")!, "Notes archive")
        let historyOfFavorite = at(URL(string: "https://notes.example/archive#a")!, "Notes archive")
        let history = at(URL(string: "https://notes.example/week")!, "Notes week")
        let historyOfCurrent = at(URL(string: "https://notes.example/current")!, "Notes today")
        var request = input(query: "notes", tabs: [current, open], favorites: [favoriteOfOpen, favorite],
                            history: [historyOfFavorite, history, at(URL(string: "https://notes.example/week")!, "Notes week"),
                                      historyOfCurrent])
        request.currentTabID = current.id
        let ids = CommandBarModel.rank(request).map(\.id)
        XCTAssertEqual(ids.filter { !$0.hasPrefix("commandBar.address") }, [
            "commandBar.tab.\(open.id.uuidString)",
            "commandBar.favorite.\(favorite.id.uuidString)",
            "commandBar.history.\(history.id.uuidString)",
        ])
    }

    func testSpaceNameAndCommandWordPrefixes() {
        let space = CommandBarSpace(
            key: .persisted(.named(profileID: profileID, groupID: UUID())),
            name: "Reading",
            profileID: profileID,
            profileName: "Personal"
        )
        let reading = CommandBarModel.rank(input(query: "read", spaces: [space], commands: offers))
        XCTAssertTrue(reading.contains { $0.id == "commandBar.space.\(profileID.uuidString).Reading" })

        XCTAssertEqual(commandKinds(in: CommandBarModel.rank(input(query: "new", commands: offers))), [.newSpace, .newPrivateWindow])
        XCTAssertEqual(commandKinds(in: CommandBarModel.rank(input(query: "new se", commands: offers))), [.newSpace])
        XCTAssertEqual(commandKinds(in: CommandBarModel.rank(input(query: "pin", commands: offers))), [.pin, .resetPinned])
        XCTAssertEqual(commandKinds(in: CommandBarModel.rank(input(query: "unsplit", commands: offers))), [.unsplit])
        XCTAssertEqual(commandKinds(in: CommandBarModel.rank(input(query: "add re", commands: offers))), [.readingList])
        XCTAssertEqual(commandKinds(in: CommandBarModel.rank(input(query: "to", commands: offers))), [.readingList])
    }

    func testDisabledCommandsStayInTheListAndTheRowCapKeepsTheAddressFirst() {
        let flagged = CommandBarModel.rank(input(query: "shield", commands: offers))
        guard case let .command(shields) = flagged.last else {
            XCTFail("shields row missing")
            return
        }
        XCTAssertEqual(shields.kind, .shields)
        XCTAssertFalse(shields.enabled)

        var enabledOffers = offers
        enabledOffers[5].enabled = true
        enabledOffers[9].enabled = true
        enabledOffers[10].enabled = true
        let turnedOn = CommandBarModel.rank(input(query: "split", commands: enabledOffers))
        let split = turnedOn.compactMap { row -> CommandBarCommandOffer? in
            if case let .command(offer) = row, offer.kind == .split { return offer }
            return nil
        }
        XCTAssertEqual(split.first?.enabled, true)

        let tabs = (0..<20).map { index in
            CommandBarTab(
                id: UUID(),
                windowID: windowID,
                title: "Tab \(index)",
                host: "rain\(index).example",
                url: URL(string: "https://rain\(index).example/")!
            )
        }
        let capped = CommandBarModel.rank(input(query: "rain", tabs: tabs, spaces: [
            CommandBarSpace(
                key: .persisted(.default(profileID: profileID)),
                name: "Reading",
                profileID: profileID,
                profileName: "Personal"
            ),
        ], commands: offers))
        XCTAssertEqual(capped.count, 12)
        guard case .address = capped[0] else {
            XCTFail("address row was capped off")
            return
        }
        XCTAssertEqual(capped.dropFirst().count, 11)
    }

    func testPrivateWindowsDropLibraryRowsAndOtherWindowsTabs() {
        let mine = CommandBarTab(
            id: UUID(),
            windowID: windowID,
            title: "Mine",
            host: "mine.example",
            url: URL(string: "https://mine.example/")!
        )
        let other = CommandBarTab(
            id: UUID(),
            windowID: otherWindowID,
            title: "Other",
            host: "mine.other.example",
            url: URL(string: "https://mine.other.example/")!
        )
        let favorite = location(title: "Mine notes", host: "notes.example", visitCount: 0, recency: Date())
        let history = location(title: "Mine log", host: "log.example", visitCount: 3, recency: Date())
        var privateInput = input(
            query: "mine",
            tabs: [other, mine],
            favorites: [favorite],
            history: [history],
            commands: offers
        )
        privateInput.isPrivate = true
        let rows = CommandBarModel.rank(privateInput)
        XCTAssertEqual(rows.map(\.id), [
            "commandBar.address",
            "commandBar.tab.\(mine.id.uuidString)",
        ])
    }

    func testEmptyQueryHasNoRows() {
        XCTAssertTrue(CommandBarModel.rank(input(query: "   ")).isEmpty)
    }

    func testDisabledCommandsAppearOnlyOnAPrefixMatch() {
        let unmatched = CommandBarModel.rank(input(query: "rain", commands: offers))
        XCTAssertFalse(unmatched.contains { $0.id == "commandBar.command.shields" })
        XCTAssertFalse(unmatched.contains { $0.id == "commandBar.command.split" })
        XCTAssertFalse(unmatched.contains { $0.id == "commandBar.command.compact" })
        XCTAssertEqual(unmatched.count, 1)

        let shields = CommandBarModel.rank(input(query: "shield", commands: offers))
        XCTAssertEqual(shields.last?.id, "commandBar.command.shields")
        XCTAssertEqual(shields.last?.isEnabled, false)
        XCTAssertFalse(shields.contains { $0.id == "commandBar.command.split" })

        let split = CommandBarModel.rank(input(query: "split", commands: offers))
        XCTAssertTrue(split.contains { $0.id == "commandBar.command.split" && !$0.isEnabled })
        XCTAssertFalse(split.contains { $0.id == "commandBar.command.shields" })
    }

    func testRowsCarryKindHints() {
        let tab = CommandBarTab(
            id: UUID(),
            windowID: windowID,
            title: "Notes",
            host: "notes.example",
            url: URL(string: "https://notes.example/")!
        )
        let space = CommandBarSpace(
            key: .persisted(.default(profileID: profileID)),
            name: "Reading",
            profileID: profileID,
            profileName: "Personal",
            symbol: "book.closed"
        )
        let place = location(title: "Shore", host: "shore.example", visitCount: 1, recency: Date())
        XCTAssertEqual(CommandBarRow.tab(tab).kindHint, "Switch to Tab")
        XCTAssertEqual(CommandBarRow.space(space).kindHint, "Session")
        XCTAssertEqual(CommandBarRow.history(place).kindHint, "History")
        XCTAssertEqual(CommandBarRow.favorite(place).kindHint, "Favorite")
        XCTAssertEqual(CommandBarRow.command(offers[0]).kindHint, "Command")
        guard case .symbol("magnifyingglass") = CommandBarModel.rank(input(query: "hello")).first?.glyph else {
            XCTFail("search row has no magnifying glass")
            return
        }
        guard case .symbol("book.closed") = CommandBarRow.space(space).glyph else {
            XCTFail("space row lost its symbol")
            return
        }
    }

    private var offers: [CommandBarCommandOffer] {
        [
            CommandBarCommandOffer(kind: .newSpace, title: "New Session", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .copyAddress, title: "Copy Address", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .pin, title: "Pin Tab", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .unpin, title: "Unpin Tab", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .resetPinned, title: "Reset Pinned Tab", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .reader, title: "Reader", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .shields, title: "Shields", enabled: false, tabID: nil),
            CommandBarCommandOffer(kind: .readingList, title: "Add to Reading List", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .newPrivateWindow, title: "New Private Window", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .split, title: "Split", enabled: false, tabID: nil),
            CommandBarCommandOffer(kind: .unsplit, title: "Unsplit", enabled: false, tabID: nil),
            CommandBarCommandOffer(kind: .compact, title: "Compact Mode", enabled: false, tabID: nil),
        ]
    }

    private func commandKinds(in rows: [CommandBarRow]) -> [CommandBarCommand] {
        rows.compactMap { row in
            if case let .command(offer) = row { return offer.kind }
            return nil
        }
    }

    private func location(title: String, host: String, visitCount: Int, recency: Date) -> CommandBarLocation {
        CommandBarLocation(
            id: UUID(),
            // One history row per address, as the store keeps it.
            url: URL(string: "https://\(host)/\(UUID().uuidString)")!,
            title: title,
            visitCount: visitCount,
            recency: recency
        )
    }

    private func input(
        query: String,
        tabs: [CommandBarTab] = [],
        spaces: [CommandBarSpace] = [],
        favorites: [CommandBarLocation] = [],
        history: [CommandBarLocation] = [],
        commands: [CommandBarCommandOffer] = []
    ) -> CommandBarInput {
        CommandBarInput(
            query: query,
            engine: engine,
            isPrivate: false,
            windowID: windowID,
            tabs: tabs,
            spaces: spaces,
            favorites: favorites,
            history: history,
            commands: commands
        )
    }
}
