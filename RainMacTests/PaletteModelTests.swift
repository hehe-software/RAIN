// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

/// The palettes' listing rule (mac-sessions D2): sessions grouped with their tabs at rest,
/// matching across session names, tab titles and hosts with every word required, word-start
/// ranking, scopes, the "more" row, and commands first in the Command Palette.
final class PaletteModelTests: XCTestCase {
    private func session(_ name: String, current: Bool = false, tabs: [(String, String)]) -> PaletteSession {
        let profile = UUID()
        return PaletteSession(
            space: CommandBarSpace(key: .persisted(.named(profileID: profile, groupID: UUID())), name: name,
                                   profileID: profile, profileName: "Personal"),
            isCurrent: current,
            tabs: tabs.map { CommandBarTab(id: UUID(), windowID: UUID(), title: $0.0, host: $0.1, url: URL(string: "https://\($0.1)/")) })
    }

    func testListingMatchingScopesAndCommands() {
        let reading = session("Reading", tabs: [("Long read", "news.example")])
        let work = session("Work", current: false, tabs: (1...10).map { ("Ticket \($0)", "tracker.example") }
            + [("Inbox", "mail.example"), ("Design review", "docs.example")])
        let home = session("Home", current: true, tabs: [("Recipes", "food.example"), ("Workbench plans", "wood.example")])
        let sessions = [reading, work, home]

        // At rest: the current session first, then sidebar order; eight tabs and a "more" row.
        let rest = PaletteModel.sections(kind: .sessionsAndTabs, scope: .all, query: "", sessions: sessions, commands: [])
        XCTAssertEqual(rest.map(\.title), ["Home", "Reading", "Work"])
        let workItems = rest[2].items
        XCTAssertEqual(workItems.first, .session(work))
        XCTAssertEqual(workItems.count, 1 + PaletteModel.tabsPerSessionAtRest + 1)
        XCTAssertEqual(workItems.last, .more(work, count: 12 - PaletteModel.tabsPerSessionAtRest))

        // "work": the session first; tabs match by title or by their session's name; the
        // word-start match ("Workbench") outranks nothing here but every word must appear.
        let found = PaletteModel.sections(kind: .sessionsAndTabs, scope: .all, query: "work", sessions: sessions, commands: [])
        XCTAssertEqual(found.first?.title, "Sessions")
        XCTAssertEqual(found.first?.items, [.session(work)])
        XCTAssertEqual(found.first(where: { $0.title == "Home" })?.items.count, 1, "Workbench plans")
        XCTAssertEqual(found.first(where: { $0.title == "Work" })?.items.count, 12, "every tab of Work")
        let both = PaletteModel.sections(kind: .sessionsAndTabs, scope: .all, query: "work inbox", sessions: sessions, commands: [])
        XCTAssertEqual(both.flatMap(\.items).count, 1, "every word must appear")
        XCTAssertEqual(PaletteModel.sections(kind: .sessionsAndTabs, scope: .all, query: "RÉCIPES", sessions: sessions, commands: [])
            .flatMap(\.items).count, 1, "case and accents don't matter")

        // Scopes.
        XCTAssertEqual(PaletteModel.sections(kind: .sessionsAndTabs, scope: .sessions, query: "", sessions: sessions, commands: [])
            .flatMap(\.items).count, 3)
        XCTAssertTrue(PaletteModel.sections(kind: .sessionsAndTabs, scope: .tabs, query: "work", sessions: sessions, commands: [])
            .flatMap(\.items).allSatisfy { if case .tab = $0 { return true }; return false })

        // Ranking: a match at the start beats one inside a word.
        XCTAssertGreaterThan(PaletteModel.score("Zoom Pane", words: ["zoom"])!, PaletteModel.score("Unzoom", words: ["zoom"])!)

        // Command Palette: commands by menu at rest, no sessions; a search adds sessions and tabs.
        let commands = [PaletteCommand(id: "1", title: "Zoom Pane", menu: "View", keys: ["⇧", "⌘", "↩"]),
                        PaletteCommand(id: "2", title: "New Tab", menu: "File", keys: ["⌘", "T"]),
                        PaletteCommand(id: "3", title: "New Window", menu: "File", keys: ["⌘", "N"])]
        let atRest = PaletteModel.sections(kind: .commands, scope: .all, query: "", sessions: sessions, commands: commands)
        XCTAssertEqual(atRest.map(\.title), ["View", "File"])
        let new = PaletteModel.sections(kind: .commands, scope: .all, query: "new", sessions: sessions, commands: commands)
        XCTAssertEqual(new.first?.title, "Commands")
        XCTAssertEqual(new.first?.items.count, 2)
        let home2 = PaletteModel.sections(kind: .commands, scope: .all, query: "home", sessions: sessions, commands: commands)
        XCTAssertEqual(home2.first?.items, [.session(home)], "a matching session comes first")
        let move = PaletteCommand(id: "4", title: "Move to Session ▸ Home", menu: "Tab", keys: [])
        let homeFirst = PaletteModel.sections(kind: .commands, scope: .all, query: "home", sessions: sessions, commands: commands + [move])
        XCTAssertEqual(Array(homeFirst.map { $0.title }.prefix(2)), ["Sessions", "Commands"], "Home opens before Move to Session ▸ Home runs")
    }
}
