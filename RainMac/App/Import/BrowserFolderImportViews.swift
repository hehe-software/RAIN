// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropImport
import RaindropModels
import SwiftUI

// MARK: - Chooser

struct BrowserImportChooserView: View {
    let sources: [BrowserImportSource]
    let records: [BrowserImportRecordRow]
    let onSource: (BrowserImportSource) -> Void
    let onFile: () -> Void
    let onRemove: (BrowserImportRecord) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Bring your sessions, pinned tabs, favorites, bookmarks and history into Rain. Nothing in the other browser changes.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                ForEach(sources, id: \.id) { source in
                    BrowserImportSourceRow(
                        title: source.name,
                        detail: source.kind == .arc ? "Spaces, pinned tabs, split views, favorites and history"
                            : source.folder.isEmpty ? "Bookmarks and history from a browser’s folder, even if the app is gone"
                            : "Bookmarks and history",
                        button: "Choose Folder…"
                    ) { onSource(source) }
                }
                BrowserImportSourceRow(
                    title: "Safari export or bookmarks file",
                    detail: "Safari’s Export Browsing Data .zip, or bookmarks .html from any browser",
                    button: "Choose File…",
                    action: onFile
                )
            }
            if !records.isEmpty {
                BrowserImportPastList(records: records, onRemove: onRemove)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

private struct BrowserImportSourceRow: View {
    let title: String
    let detail: String
    let button: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(button, action: action)
                .accessibilityIdentifier("browserImportSource.\(title)")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}

private struct BrowserImportPastList: View {
    let records: [BrowserImportRecordRow]
    let onRemove: (BrowserImportRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Past imports").font(.subheadline.weight(.semibold))
            ForEach(records) { row in
                HStack {
                    Text(Self.title(row)).font(.caption)
                    Spacer()
                    Button(row.record.state == .applying ? "Remove What It Added…" : "Remove…") { onRemove(row.record) }
                        .controlSize(.small)
                }
            }
        }
    }

    static func title(_ row: BrowserImportRecordRow) -> String {
        let date = row.record.started.formatted(date: .abbreviated, time: .shortened)
        let sessions = row.record.items[.session]?.count ?? 0
        let tabs = (row.record.items[.tab]?.count ?? 0) + (row.record.items[.tile]?.count ?? 0)
        let bookmarks = row.record.items[.bookmark]?.count ?? 0
        let unfinished = row.record.state == .applying ? " (didn’t finish)" : ""
        var parts: [String] = []
        if sessions > 0 || tabs > 0 || bookmarks == 0 {
            parts += [BrowserImportNoteText.count(sessions, "session"), BrowserImportNoteText.count(tabs, "tab")]
        }
        if bookmarks > 0 { parts.append(BrowserImportNoteText.count(bookmarks, "bookmark")) }
        return "\(BrowserImportSources.name(forID: row.record.browserID)) into \(row.profileName), \(date): \(parts.joined(separator: ", "))\(unfinished)"
    }
}

struct BrowserImportReadingView: View {
    let name: String
    /// What is read: "sidebar and history" for Arc, "bookmarks and history" for the others.
    let reads: String
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("Reading \(name)’s \(reads)…")
            Spacer()
            Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(width: 400)
    }
}

// MARK: - Review

struct BrowserImportReviewSheetView: View {
    typealias Choice = BrowserFolderImportController.ProfileChoice
    typealias Options = BrowserFolderImportController.Options

    let browserName: String
    let notes: [ImportNote]
    let arcIsRunning: Bool
    let profiles: [BrowserProfile]
    /// By source profile, then Rain profile: own history pages the import would push out.
    let pushedOut: [String: [UUID: Int]]
    let plan: ([Choice], Options) -> BrowserFolderImportController.Plans
    let onImport: ([Choice], Options) -> Void
    let onCancel: () -> Void
    /// What the source has, so only its toggles show (mac-browser-import design 8).
    let offers: Offers
    /// Opens the Passwords app, for a source whose passwords stay in it.
    let onOpenPasswords: (() -> Void)?

    struct Offers: Equatable {
        var todayTabs = false
        var bookmarks = false
        var history = false
        /// The browser keeps its passwords: they move to Apple Passwords, not Rain.
        var passwordsStay = false
    }

    @State private var choices: [Choice]
    @State private var options = Options()

    init(
        browserName: String,
        notes: [ImportNote],
        arcIsRunning: Bool,
        profiles: [BrowserProfile],
        initialChoices: [Choice],
        pushedOut: [String: [UUID: Int]],
        offers: Offers = Offers(todayTabs: true, history: true),
        plan: @escaping ([Choice], Options) -> BrowserFolderImportController.Plans,
        onImport: @escaping ([Choice], Options) -> Void,
        onOpenPasswords: (() -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.offers = offers
        self.onOpenPasswords = onOpenPasswords
        self.browserName = browserName
        self.notes = notes
        self.arcIsRunning = arcIsRunning
        self.profiles = profiles
        self.pushedOut = pushedOut
        self.plan = plan
        self.onImport = onImport
        self.onCancel = onCancel
        _choices = State(initialValue: initialChoices)
    }

    var body: some View {
        let planned = plan(choices, options)
        VStack(alignment: .leading, spacing: 12) {
            if arcIsRunning {
                BrowserImportBanner(text: "\(browserName) is open, so its newest changes may not be on disk yet. To bring them, cancel, quit \(browserName), then choose Import From Browser again.")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(choices.indices), id: \.self) { index in
                        BrowserImportProfileSection(
                            choice: $choices[index],
                            showsProfileName: choices.count > 1,
                            profiles: profiles,
                            plan: planned.plans.indices.contains(index) ? planned.plans[index] : nil,
                            pushedOut: Self.pushed(pushedOut, choice: choices[index], history: options.history)
                        )
                    }
                }
            }
            .frame(maxHeight: 340)
            if offers.todayTabs {
                Toggle("Bring Today’s tabs as tabs (otherwise they go to the Reading List)", isOn: $options.unpinnedAsTabs)
            }
            if offers.bookmarks {
                Toggle("Bring bookmarks", isOn: $options.bookmarks)
                    .accessibilityIdentifier("browserImportBookmarks")
            }
            if offers.history {
                Toggle("Bring history", isOn: $options.history)
            }
            if offers.passwordsStay {
                BrowserImportPasswordsRow(browserName: browserName, onOpenPasswords: onOpenPasswords)
            }
            BrowserImportNoteList(lines: BrowserImportNoteText.lines(planned.plans.compactMap { $0 }.flatMap(\.notes) + notes, browserName: browserName))
            HStack {
                Text("\(BrowserImportNoteText.count(planned.free, "tab")) stay free for your own browsing.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Import") { onImport(choices, options) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(planned.plans.allSatisfy { $0 == nil })
                    .accessibilityIdentifier("browserImportConfirm")
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    static func pushed(_ table: [String: [UUID: Int]], choice: Choice, history: Bool) -> Int? {
        guard history, case .existing(let id) = choice.destination, let count = table[choice.source.id]?[id], count > 0 else { return nil }
        return count
    }
}

private struct BrowserImportProfileSection: View {
    @Binding var choice: BrowserFolderImportController.ProfileChoice
    let showsProfileName: Bool
    let profiles: [BrowserProfile]
    let plan: ImportPlan?
    /// Own history pages this profile's history would push past the cap.
    let pushedOut: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(showsProfileName ? "\(choice.source.name) into" : "Into", selection: $choice.destination) {
                ForEach(profiles) { profile in
                    Text(profile.name).tag(BrowserFolderImportController.ProfileChoice.Destination.existing(profile.id))
                }
                if !choice.source.isDefault {
                    Text("A new profile, “\(choice.source.name)”").tag(BrowserFolderImportController.ProfileChoice.Destination.newProfile)
                }
                Text("Don’t import").tag(BrowserFolderImportController.ProfileChoice.Destination.skip)
            }
            .pickerStyle(.menu)
            if let plan {
                Text(BrowserImportNoteText.headline(plan)).font(.caption).foregroundStyle(.secondary)
                if let pushedOut {
                    Text(pushedOut == 1
                        ? "1 of your oldest history pages falls past Rain’s 10,000-page history limit and is removed. Turn off history to keep it."
                        : "\(pushedOut) of your oldest history pages fall past Rain’s 10,000-page history limit and are removed. Turn off history to keep them.")
                        .font(.caption).foregroundStyle(.orange)
                }
                ForEach(choice.source.spaces, id: \.id) { space in
                    BrowserImportSpaceRow(
                        space: space,
                        planned: plan.sessions.first { $0.sourceID == space.id },
                        leftOut: choice.leftOut.contains(space.id),
                        included: Binding(
                            get: { !choice.leftOut.contains(space.id) },
                            set: { on in if on { choice.leftOut.remove(space.id) } else { choice.leftOut.insert(space.id) } }
                        )
                    )
                }
            }
        }
    }
}

private struct BrowserImportSpaceRow: View {
    let space: ImportedSpace
    let planned: ImportPlan.Session?
    let leftOut: Bool
    @Binding var included: Bool

    /// Neither planned nor unchecked: a previous import brought it in.
    private var alreadyInRain: Bool { planned == nil && !leftOut }

    var body: some View {
        Toggle(isOn: alreadyInRain ? .constant(false) : $included) {
            HStack(spacing: 6) {
                Image(systemName: planned?.symbol ?? "square.grid.2x2")
                    .foregroundStyle(Color(nsColor: SpaceTint.color(named: planned?.color ?? "gray")))
                Text(planned?.name ?? (space.name.isEmpty ? "Untitled" : space.name))
                Spacer()
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(alreadyInRain)
    }

    private var detail: String {
        if alreadyInRain { return "already in Rain" }
        guard let planned else { return "left out" }
        let pinned = planned.pinnedRowIDs.count, tabs = planned.tabs.count - pinned, folders = planned.folders.count
        var parts: [String] = []
        if pinned > 0 { parts.append(BrowserImportNoteText.count(pinned, "pinned tab")) }
        if tabs > 0 { parts.append(BrowserImportNoteText.count(tabs, "tab")) }
        if folders > 0 { parts.append(BrowserImportNoteText.count(folders, "folder")) }
        return parts.isEmpty ? "empty" : parts.joined(separator: ", ")
    }
}

private struct BrowserImportBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.yellow.opacity(0.12)))
    }
}

private struct BrowserImportNoteList: View {
    let lines: [String]

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(lines, id: \.self) { line in
                    Text("• " + line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Summary

struct BrowserImportSummaryView: View {
    let browserName: String
    let rows: [BrowserImportResultRow]
    let readerNotes: [ImportNote]
    let onRemove: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Imported from \(browserName)").font(.headline)
            ForEach(rows) { row in
                Text(BrowserImportNoteText.summary(row)).fixedSize(horizontal: false, vertical: true)
            }
            BrowserImportNoteList(lines: BrowserImportNoteText.lines(rows.flatMap(\.notes) + readerNotes, browserName: browserName))
            Text(BrowserImportNoteText.afterImport(browserName: browserName))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Remove This Import…", action: onRemove)
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

// MARK: - Text

enum BrowserImportNoteText {
    /// "1 tab", "3 tabs".
    static func count(_ n: Int, _ noun: String, plural: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? noun : (plural ?? noun + "s"))"
    }

    static func headline(_ plan: ImportPlan) -> String {
        let tabs = plan.sessions.reduce(0) { $0 + $1.tabs.count }
        let pinned = plan.sessions.reduce(0) { $0 + $1.pinnedRowIDs.count }
        var parts = [count(plan.sessions.count, "session")]
        if pinned > 0 { parts.append(count(pinned, "pinned tab")) }
        parts.append(count(tabs - pinned, "tab"))
        let folders = plan.sessions.reduce(0) { $0 + $1.folders.count }
        if folders > 0 { parts.append(count(folders, "folder")) }
        if !plan.tiles.isEmpty { parts.append(count(plan.tiles.count, "tab pinned to all sessions", plural: "tabs pinned to all sessions")) }
        if !plan.readingList.isEmpty { parts.append("\(count(plan.readingList.count, "page")) to the Reading List") }
        // Any already in Rain are skipped when the import runs, so this is an upper bound.
        if let bookmarks = plan.library?.bookmarks.count, bookmarks > 0 { parts.append("up to \(count(bookmarks, "bookmark"))") }
        if let history = plan.library?.historyByProfile.values.reduce(0, { $0 + $1.count }), history > 0 {
            parts.append(count(history, "history page"))
        }
        // A library-only source (bookmarks and history) has no sessions or tabs to name.
        if plan.sessions.isEmpty && plan.tiles.isEmpty { parts.removeFirst(2) }
        return parts.isEmpty ? "Adds nothing." : "Adds " + parts.joined(separator: ", ") + "."
    }

    static func summary(_ row: BrowserImportResultRow) -> String {
        let outcome = row.outcome
        var parts = [count(outcome.sessions, "session")]
        if outcome.pinnedRows > 0 { parts.append(count(outcome.pinnedRows, "pinned tab")) }
        parts.append(count(outcome.tabs - outcome.pinnedRows, "tab"))
        if outcome.folders > 0 { parts.append(count(outcome.folders, "folder")) }
        if outcome.tiles > 0 { parts.append(count(outcome.tiles, "tab pinned to all sessions", plural: "tabs pinned to all sessions")) }
        if outcome.library.readingListAdded > 0 { parts.append(count(outcome.library.readingListAdded, "Reading List item")) }
        if outcome.library.bookmarksAdded > 0 { parts.append(count(outcome.library.bookmarksAdded, "bookmark")) }
        if outcome.library.history.imported > 0 { parts.append(count(outcome.library.history.imported, "history page")) }
        if outcome.sessions == 0 && outcome.tiles == 0 && outcome.tabs == 0 { parts.removeFirst(2) }
        var text = "\(row.profileName): " + (parts.isEmpty ? "nothing new" : parts.joined(separator: ", ")) + "."
        if outcome.library.bookmarksAlreadyThere > 0 {
            text += " \(count(outcome.library.bookmarksAlreadyThere, "bookmark")) \(outcome.library.bookmarksAlreadyThere == 1 ? "was a duplicate" : "were duplicates"), already in Rain or listed twice."
        }
        if outcome.library.readingListAlreadyThere > 0 {
            text += " \(count(outcome.library.readingListAlreadyThere, "page")) \(outcome.library.readingListAlreadyThere == 1 ? "was" : "were") already in your Reading List."
        }
        if outcome.library.readingListRefused > 0 {
            text += " \(count(outcome.library.readingListRefused, "page")) couldn’t go to the Reading List: \(outcome.library.readingListRefused == 1 ? "its address is" : "their addresses are") too long or not a web page."
        }
        return text
    }

    /// The summary's closing note. Passwords stay in the browser and move to Apple Passwords,
    /// never into Rain.
    static func afterImport(browserName: String) -> String {
        "Passwords stay in \(browserName): export them from its password settings, import the file in the Passwords app, then delete the file."
    }

    /// One line per kind of change, in a fixed order; counts merged across profiles.
    static func lines(_ notes: [ImportNote], browserName: String) -> [String] {
        var counts: [String: Int] = [:]
        var details: [String: [String]] = [:]
        for note in notes {
            let key = note.kind.rawValue + (note.kind == .movedToReadingList ? "/" + (note.detail ?? "") : "")
            counts[key, default: 0] += note.count
            if let detail = note.detail { details[key, default: []].append(detail) }
        }
        var out: [String] = []
        func add(_ key: String, _ text: (Int) -> String) { if let n = counts[key], n > 0 { out.append(text(n)) } }
        func be(_ n: Int) -> String { n == 1 ? "is" : "are" }
        /// The verb that agrees with a count: "1 tab goes", "2 tabs go".
        func agree(_ n: Int, _ one: String, _ many: String) -> String { n == 1 ? one : many }
        add("renamedSession") { "\(count($0, "session")) \(be($0)) renamed: the name was taken, missing or too long" }
        add("spaceAlreadyImported") { "\(count($0, "space")) \(be($0)) already in Rain and left out" }
        add("movedToReadingList/unpinned") { "\(count($0, "of Today’s tabs", plural: "of Today’s tabs")) \(agree($0, "goes", "go")) to the Reading List" }
        add("movedToReadingList/overflow") { "\(count($0, "tab")) \(agree($0, "doesn’t fit and goes", "don’t fit and go")) to the Reading List" }
        add("movedToReadingList/favorites") { "\(count($0, "favorite")) \(agree($0, "goes", "go")) to the Reading List: pinned tabs are full" }
        add("favoriteAlreadyTiled") { "\(count($0, "favorite")) \(be($0)) already pinned" }
        add("folderFlattened") { "\(count($0, "folder")) \(be($0)) flattened: the tabs stay in order" }
        add("splitTrimmed") { "\(count($0, "split view")) had more than 4 tabs: the rest follow as tabs" }
        add("splitDropped") { "\(count($0, "split view")) \(agree($0, "doesn’t fit and goes", "don’t fit and go")) to the Reading List" }
        add("customTitleDropped") { "\(count($0, "tab name")) you gave in \(browserName) \(agree($0, "isn’t", "aren’t")) kept" }
        add("symbolMapped") { "\(count($0, "emoji or icon", plural: "emoji or icons")) \(agree($0, "becomes a Rain symbol", "become Rain symbols"))" }
        add("colorAssigned") { "\(count($0, "session")) \(agree($0, "gets", "get")) a Rain colour" }
        add("unsupportedAddress") { "\(count($0, "address", plural: "addresses")) that \(agree($0, "isn’t a web page is", "aren’t web pages are")) left out" }
        add("unknownItem") { _ in "Some items of a kind Rain doesn’t know bring only their tabs" }
        add("overLimit") { _ in "Part of the sidebar is over Rain’s size limits and is left out" }
        add("unreadableFile") { _ in "History couldn’t be read" }
        if let backup = details["usedBackup"]?.first {
            out.append("The live sidebar file didn’t read, so its backup \(backup) is used")
        }
        out.append(browserName == "Arc"
            ? "Not imported: archived tabs, sign-ins, passwords, extensions, Little Arc and Boosts"
            : "Not imported: sign-ins, passwords and extensions")
        return out
    }
}

/// A browser's passwords stay in it: Rain reads no password file. They move to
/// Apple Passwords, which Rain fills from.
private struct BrowserImportPasswordsRow: View {
    let browserName: String
    let onOpenPasswords: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "key")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Passwords stay in \(browserName)")
                    .font(.body.weight(.medium))
                Text("Rain doesn’t read them. To move them to Apple Passwords, export them from \(browserName)’s password settings, import the file in the Passwords app from its File menu, then delete the file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if let onOpenPasswords {
                Button("Open Passwords", action: onOpenPasswords)
                    .accessibilityIdentifier("browserImportOpenPasswords")
            }
        }
    }
}
