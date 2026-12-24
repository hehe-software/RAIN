// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import RaindropImport
import RaindropModels
import SwiftUI

/// File ▸ Import From Browser: choose a browser (or a file), choose its folder, review what
/// will change, import, and keep the way back. The readers and the planner are Raindrop's;
/// this drives them against the live workspace.
@MainActor
final class BrowserFolderImportController {
    struct Context {
        let workspace: BrowserWorkspace
        let library: BrowserLibraryController
        /// The profile the key window shows: where the browser's default profile goes unless changed.
        let profileID: UUID
        let parent: NSWindow?
        /// Safari's export or a bookmarks file: the older file route.
        let importFile: () -> Void
    }

    /// One source profile in the review, and where it goes.
    struct ProfileChoice: Identifiable, Equatable {
        enum Destination: Hashable {
            case existing(UUID)
            case newProfile
            case skip
        }

        let source: ImportedProfile
        var destination: Destination
        var leftOut: Set<String> = []
        var id: String { source.id }
    }

    /// The review's options, applied to every profile.
    struct Options: Equatable {
        var unpinnedAsTabs = false
        var bookmarks = true
        var history = true
    }

    /// Plans for every choice, in order, sharing one tab allowance, and how many tabs stay free.
    struct Plans {
        let plans: [ImportPlan?]
        let free: Int
    }

    /// Scratch copies of other browsers' files live here while an import reads them.
    static let scratchPrefix = "rain-import-"

    private var context: Context?
    private var sheet: BrowserImportSheet?
    private var busy = false
    /// Told what an import added, in the summary's words (Move to Rain's Done step).
    var onImported: ((String) -> Void)?
    private let cancel = CancelFlag()

    var isBusy: Bool { busy }

    func begin(_ context: Context) {
        guard !busy else { return }
        self.context = context
        Task { await showChooser() }
    }

    // MARK: - Chooser

    private func showChooser() async {
        guard let context else { return }
        let records = (try? await context.library.browserImportRecords()) ?? []
        let profiles = context.workspace.profileList()
        present(BrowserImportChooserView(
            sources: BrowserImportSources.available(),
            records: records.filter { $0.state != .removed }.map { record in
                BrowserImportRecordRow(record: record, profileName: profiles.first { $0.id == record.profileID }?.name ?? "")
            },
            onSource: { [weak self] source in self?.closeSheet(); self?.chooseFolder(for: source) },
            onFile: { [weak self] in self?.closeSheet(); context.importFile() },
            onRemove: { [weak self] record in self?.closeSheet(); Task { await self?.confirmRemoval(record) } },
            onCancel: { [weak self] in self?.closeSheet() }
        ))
    }

    // MARK: - Folder

    private func chooseFolder(for source: BrowserImportSource) {
        guard let context else { return }
        let expected = BrowserImportSources.expectedFolder(for: source)
        let shownPath = expected.path.replacingOccurrences(of: BrowserImportSources.realHome().path, with: "~")
        let panel = NSOpenPanel()
        panel.title = "Import From \(source.name)"
        panel.prompt = "Choose"
        let reads = source.kind == .arc ? "its sidebar, which sidebar folders are open, its profile names and history" : "its profile names, bookmarks and history"
        panel.message = source.folder.isEmpty
            ? "Choose the browser’s folder in \(shownPath): the one that holds “Local State”. Rain reads copies of \(reads), and nothing else."
            : "Choose \(source.name)’s folder, \(shownPath). Press ⇧⌘G to type the path. Rain reads copies of \(reads), and nothing else."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = expected
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { await self?.read(source: source, folder: url) }
        }
        if let parent = context.parent { panel.beginSheetModal(for: parent, completionHandler: handle) } else { handle(panel.runModal()) }
    }

    private func read(source: BrowserImportSource, folder: URL) async {
        guard let context else { return }
        busy = true
        defer { busy = false }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(Self.scratchPrefix + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let running = source.bundleIDs.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        cancel.reset()
        let flag = cancel
        present(BrowserImportReadingView(name: source.name, reads: source.kind == .arc ? "sidebar and history" : "bookmarks and history") { flag.set() })
        let kind = source.kind
        let named = BrowserImportSources.browser(for: source, folder: folder)
        let browser = ImportedBrowser(id: named.id, name: named.name)
        let result: Result<ImportedBrowserData, Error> = await Task.detached(priority: .userInitiated) {
            Result {
                switch kind {
                case .arc:
                    return try ArcBrowserReader.read(ImportFolder(root: folder, scratch: scratch), isCancelled: { flag.isSet })
                case .chromium:
                    return try ChromiumBrowserReader.read(ImportFolder(root: folder, scratch: scratch), browser: browser, isCancelled: { flag.isSet })
                }
            }
        }.value
        closeSheet()
        switch result {
        case .failure(BrowserFolderError.cancelled):
            return
        case .failure(let error):
            let folderName = (source.folder as NSString).lastPathComponent
            let parent = (source.folder as NSString).deletingLastPathComponent
            let message: String
            if (error as? BrowserFolderError) != .wrongFolder {
                message = error.localizedDescription
            } else if source.folder.isEmpty {
                message = "That isn’t a Chromium browser’s folder. Choose the browser’s folder inside Library/Application Support: the one that holds a file named “Local State”."
            } else {
                message = "That isn’t \(source.name)’s folder. Choose the folder named “\(folderName)” inside Library/Application Support\(parent.isEmpty ? "" : "/" + parent)."
            }
            Self.alert("Import couldn’t read \(source.name)", message)
        case .success(let data):
            if flag.isSet { return }
            guard data.profiles.contains(where: { !$0.spaces.isEmpty || !$0.favorites.isEmpty || $0.library != nil }) else {
                Self.alert("Nothing to import", source.kind == .arc
                    ? "\(source.name)’s folder has no spaces, favorites or history."
                    : "\(source.name)’s folder has no bookmarks or history.")
                return
            }
            await review(data, source: source, arcIsRunning: running, context: context)
        }
    }

    // MARK: - Review

    /// The toggles the source needs: only what it has (mac-browser-import design 8).
    static func offers(_ data: ImportedBrowserData, source: BrowserImportSource) -> BrowserImportReviewSheetView.Offers {
        BrowserImportReviewSheetView.Offers(
            todayTabs: data.profiles.contains { $0.spaces.contains { !$0.unpinned.isEmpty } },
            bookmarks: data.profiles.contains { !($0.library?.bookmarks.isEmpty ?? true) },
            history: data.profiles.contains { !($0.library?.historyByProfile.isEmpty ?? true) },
            // Arc is a Chromium browser too, with its own password store.
            passwordsStay: true
        )
    }

    /// Opens Apple's Passwords app, where the browser's exported passwords are imported.
    static func openPasswordsApp() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Passwords") else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Where each source profile goes when the review opens: the browser's default profile
    /// into the key window's profile; another one back into the profile an earlier import of
    /// it went to, if that is still here, so nothing doubles; else into a new profile.
    static func initialChoices(_ data: ImportedBrowserData, records: [BrowserImportRecord], profiles: [BrowserProfile], into profileID: UUID) -> [ProfileChoice] {
        data.profiles.map { profile -> ProfileChoice in
            if profile.isDefault { return ProfileChoice(source: profile, destination: .existing(profileID)) }
            let earlier = records.first { $0.browserID == data.browser.id && $0.sourceProfile == profile.id && $0.state != .removed }
            if let earlier, profiles.contains(where: { $0.id == earlier.profileID }) {
                return ProfileChoice(source: profile, destination: .existing(earlier.profileID))
            }
            return ProfileChoice(source: profile, destination: .newProfile)
        }
    }

    private func review(_ data: ImportedBrowserData, source: BrowserImportSource, arcIsRunning: Bool, context: Context) async {
        let records = (try? await context.library.browserImportRecords()) ?? []
        let profiles = context.workspace.profileList()
        let choices = Self.initialChoices(data, records: records, profiles: profiles, into: context.profileID)
        // How many of each Rain profile's own history pages each source's history would push out.
        var pushedOut: [String: [UUID: Int]] = [:]
        for profile in data.profiles {
            let visits = profile.library?.historyByProfile.values.flatMap { $0 } ?? []
            guard !visits.isEmpty else { continue }
            for destination in profiles {
                pushedOut[profile.id, default: [:]][destination.id] = await context.library.historyPushedOut(by: visits, profileID: destination.id)
            }
        }
        let planner: ([ProfileChoice], Options) -> Plans = { [weak self] choices, options in
            self?.plans(choices, data: data, records: records, options: options, context: context) ?? Plans(plans: [], free: 0)
        }
        present(BrowserImportReviewSheetView(
            browserName: data.browser.name,
            notes: data.notes,
            arcIsRunning: arcIsRunning,
            profiles: profiles,
            initialChoices: choices,
            pushedOut: pushedOut,
            offers: Self.offers(data, source: source),
            plan: planner,
            onImport: { [weak self] decided, options in
                self?.closeSheet()
                Task { await self?.apply(decided, data: data, records: records, options: options, context: context) }
            },
            onOpenPasswords: { Self.openPasswordsApp() },
            onCancel: { [weak self] in self?.closeSheet() }
        ))
    }

    /// Plans every choice in order against what Rain holds now: each one takes from the same
    /// tab allowance, and two choices into one profile share its tiles and names.
    func plans(_ choices: [ProfileChoice], data: ImportedBrowserData, records: [BrowserImportRecord], options: Options, context: Context, shrink: Int = 0) -> Plans {
        let workspace = context.workspace
        let total = workspace.importRoom(profileID: BrowserProfile.personalID)
        var allowance = max(0, total.tabs - BrowserImportPalette.reserve - shrink)
        // Folders, like tabs, count across every session (mac-sidebar-folders F2).
        var folderRoom = total.folders
        var tilesUsed: [UUID: Int] = [:]
        var namesAdded: [UUID: [String]] = [:]
        var out: [ImportPlan?] = []
        for choice in choices {
            let profileID: UUID?
            switch choice.destination {
            case .skip:
                out.append(nil)
                continue
            case .existing(let id): profileID = id
            case .newProfile: profileID = nil
            }
            let room = profileID.map { workspace.importRoom(profileID: $0) }
            var already: Set<String> = []
            if let profileID {
                // A recorded session that still exists is already in Rain, whatever became of its record.
                for record in records where record.browserID == data.browser.id && record.sourceProfile == choice.source.id {
                    for (groupID, sourceID) in record.items[.session] ?? [:] where workspace.importedSessionExists(groupID: groupID, profileID: profileID) {
                        already.insert(sourceID)
                    }
                }
            }
            let key = profileID ?? UUID()
            let target = ImportTarget(
                tabAllowance: allowance,
                tileRoom: max(0, (room?.tiles ?? SessionSnapshot2.maximumEssentialsPerProfile) - tilesUsed[key, default: 0]),
                existingTileURLs: room?.tileURLs ?? [],
                existingSessionNames: (room?.sessionNames ?? []) + namesAdded[key, default: []],
                alreadyImportedSpaceIDs: already,
                leftOutSpaceIDs: choice.leftOut,
                unpinnedAsTabs: options.unpinnedAsTabs,
                untitledName: BrowserImportPalette.untitledName,
                folderRoom: folderRoom,
                folderDepth: TabOutline.maxDepth,
                foldersPerSession: TabOutline.maxFolders,
                palette: BrowserImportPalette.rain
            )
            // What's turned off isn't there for the planner: the source without it.
            var source = choice.source
            if let library = source.library, !options.history || !options.bookmarks {
                let bookmarks = options.bookmarks ? library.bookmarks : []
                let history = options.history ? library.historyByProfile : [:]
                let kept = bookmarks.isEmpty && history.isEmpty && library.readingList.isEmpty ? nil
                    : ImportBatch(source: library.source, bookmarks: bookmarks, readingList: library.readingList, historyByProfile: history, skipped: library.skipped)
                source = ImportedProfile(id: source.id, name: source.name, isDefault: source.isDefault, spaces: source.spaces, favorites: source.favorites, library: kept)
            }
            // Nothing left to bring (bookmarks and history both off): no plan, so no import
            // and no empty profile.
            if source.spaces.isEmpty && source.favorites.isEmpty && source.library == nil {
                out.append(nil)
                continue
            }
            let plan = ImportPlanner.plan(source, target: target)
            allowance -= plan.addedCount
            folderRoom -= plan.sessions.reduce(0) { $0 + $1.folders.count }
            tilesUsed[key, default: 0] += plan.tiles.count
            namesAdded[key, default: []] += plan.sessions.map(\.name)
            out.append(plan)
        }
        return Plans(plans: out, free: max(0, allowance) + BrowserImportPalette.reserve)
    }

    // MARK: - Apply

    private func apply(_ choices: [ProfileChoice], data: ImportedBrowserData, records: [BrowserImportRecord], options: Options, context: Context) async {
        busy = true
        defer { busy = false }
        let (results, failures) = await importChoices(choices, data: data, records: records, options: options, context: context)
        for failure in failures {
            Self.alert("Import couldn’t finish", "\(failure.profile): \(failure.error.localizedDescription) Its sessions, tabs, bookmarks and Reading List items weren’t added. History it merged stays.")
        }
        guard !results.isEmpty else { return }
        onImported?((["Imported from \(data.browser.name)."] + results.map(BrowserImportNoteText.summary)).joined(separator: " "))
        present(BrowserImportSummaryView(
            browserName: data.browser.name,
            rows: results,
            readerNotes: data.notes,
            onRemove: { [weak self] in
                self?.closeSheet()
                Task {
                    guard let self else { return }
                    let all = (try? await context.library.browserImportRecords()) ?? []
                    for row in results {
                        if let record = all.first(where: { $0.id == row.outcome.recordID }) { await self.confirmRemoval(record) }
                    }
                }
            },
            onDone: { [weak self] in self?.closeSheet() }
        ))
    }

    /// What Import does, without the sheets: each chosen profile in order, into a new Rain
    /// profile where chosen, re-planned against what the earlier ones added. Returns the
    /// summary's rows, and each source profile that failed (nothing of it stays).
    func importChoices(_ choices: [ProfileChoice], data: ImportedBrowserData, records: [BrowserImportRecord], options: Options, context: Context) async
        -> (rows: [BrowserImportResultRow], failures: [(profile: String, error: Error)]) {
        var results: [BrowserImportResultRow] = []
        var failures: [(profile: String, error: Error)] = []
        var resolved = choices
        for index in resolved.indices where resolved[index].destination != .skip {
            let choice = resolved[index]
            var createdProfile: UUID?
            do {
                if choice.destination == .newProfile {
                    let created = try await context.workspace.createProfile(name: choice.source.name, symbol: "person.fill", color: "blue")
                    createdProfile = created.id
                    resolved[index].destination = .existing(created.id)
                }
                guard case .existing(let profileID) = resolved[index].destination else { continue }
                // Re-planned now, against what the earlier profiles of this import added. A
                // plan too large to save is tried again with fewer tabs.
                var outcome: BrowserWorkspace.BrowserImportOutcome?
                var plan: ImportPlan?
                for shrink in [0, 32, 96] where outcome == nil {
                    let current = plans(Array(resolved[index...index]), data: data, records: records, options: options, context: context, shrink: shrink).plans.first ?? nil
                    guard let current else { break }
                    do {
                        outcome = try await context.workspace.applyImport(current, browserID: data.browser.id, sourceProfile: choice.source.id, profileID: profileID, createdProfile: createdProfile != nil)
                        plan = current
                    } catch SpaceCatalogError.sessionTooLarge where shrink < 96 {
                        continue
                    }
                }
                guard let outcome, let plan else {
                    // Nothing to bring after all: a profile made for it goes again.
                    if let createdProfile { try? await context.workspace.deleteProfile(id: createdProfile) }
                    continue
                }
                results.append(BrowserImportResultRow(profileName: context.workspace.profileList().first { $0.id == profileID }?.name ?? choice.source.name, outcome: outcome, notes: plan.notes))
            } catch {
                if let createdProfile { try? await context.workspace.deleteProfile(id: createdProfile) }
                failures.append((choice.source.name, error))
            }
        }
        return (results, failures)
    }

    // MARK: - Remove

    func confirmRemoval(_ record: BrowserImportRecord) async {
        guard let context else { return }
        let sessions = record.items[.session]?.count ?? 0
        let tabs = (record.items[.tab]?.count ?? 0) + (record.items[.tile]?.count ?? 0)
        let reading = record.items[.readingList]?.count ?? 0
        let bookmarks = record.items[.bookmark]?.count ?? 0
        let alert = NSAlert()
        alert.messageText = record.state == .applying ? "Remove what the unfinished import added?" : "Remove This Import?"
        var removes = ["removes the \(BrowserImportNoteText.count(tabs, "tab")) this import added, pinned ones too, wherever they are now",
                       "removes its \(BrowserImportNoteText.count(reading, "Reading List item"))"]
        if bookmarks > 0 { removes.append("removes the \(BrowserImportNoteText.count(bookmarks, "bookmark")) it added") }
        if let folders = record.items[.folder]?.count, folders > 0 {
            removes.append("deletes its \(BrowserImportNoteText.count(folders, "folder")), keeping anything of your own in them")
        }
        removes.append("deletes its \(BrowserImportNoteText.count(sessions, "session")) once they are empty")
        alert.informativeText = "Rain " + ListFormatter.localizedString(byJoining: removes)
            + ". Tabs, sessions and bookmarks of your own stay. History stays."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove")
        alert.buttons.last?.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            let removal = try await context.workspace.removeImport(record)
            var text = "Closed \(BrowserImportNoteText.count(removal.tabsClosed, "tab")), removed \(BrowserImportNoteText.count(removal.sessionsRemoved, "session")), \(BrowserImportNoteText.count(removal.readingListRemoved, "Reading List item")) and \(BrowserImportNoteText.count(removal.bookmarksRemoved, "bookmark"))."
            if removal.foldersRemoved > 0 {
                text += " Deleted \(BrowserImportNoteText.count(removal.foldersRemoved, "folder"))."
            }
            if !removal.sessionsKept.isEmpty {
                text += " Kept, because they hold tabs or folders of your own or are open: \(removal.sessionsKept.joined(separator: ", "))."
            }
            Self.alert("Import removed", text, style: .informational)
            if let profileID = removal.emptyCreatedProfile,
               let profile = context.workspace.profileList().first(where: { $0.id == profileID }) {
                await offerProfileDeletion(profile, context: context)
            }
        } catch {
            Self.alert("Couldn’t remove the import", error.localizedDescription)
        }
    }

    private func offerProfileDeletion(_ profile: BrowserProfile, context: Context) async {
        let alert = NSAlert()
        alert.messageText = "Also delete the profile “\(profile.name)”?"
        alert.informativeText = "The import created it, and it’s empty now. Its website data, cookies and history are deleted with it."
        alert.addButton(withTitle: "Keep Profile")
        alert.addButton(withTitle: "Delete Profile")
        alert.buttons.last?.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try await context.workspace.deleteProfile(id: profile.id)
        } catch {
            Self.alert("Couldn’t delete the profile", error.localizedDescription)
        }
    }

    /// At launch: scratch copies left by a crash are removed, and each import that stopped
    /// part-way offers to take back what it added, or keep it.
    func offerInterruptedRemoval(_ context: Context) async {
        self.context = context
        Self.sweepScratch()
        guard let records = try? await context.library.browserImportRecords() else { return }
        for record in records where record.state == .applying {
            let alert = NSAlert()
            alert.messageText = "An import from \(BrowserImportSources.name(forID: record.browserID)) didn’t finish"
            alert.informativeText = "Rain stopped while it was adding sessions, so some of them may be missing tabs. Keep what it added, or remove it and import again."
            alert.addButton(withTitle: "Keep")
            alert.addButton(withTitle: "Remove…")
            alert.addButton(withTitle: "Not Now")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                try? await context.library.setBrowserImportState(record.id, .done)
            case .alertSecondButtonReturn:
                await confirmRemoval(record)
            default:
                return
            }
        }
    }

    static func sweepScratch() {
        let tmp = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix(scratchPrefix) {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name, isDirectory: true))
        }
    }

    // MARK: - Sheets

    private func present<Content: View>(_ root: Content) {
        closeSheet()
        let sheet = BrowserImportSheet()
        sheet.present(title: "Import From Browser", parent: context?.parent, root: root)
        self.sheet = sheet
    }

    private func closeSheet() {
        sheet?.dismiss()
        sheet = nil
    }

    static func alert(_ title: String, _ message: String, style: NSAlert.Style = .warning) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

extension ImportPlan.Session {
    /// The tabs that become the session's pinned rows (mac-session-pins): the source's pinned
    /// tabs, except a pinned split's, which stay a split because a pinned row never is one,
    /// and a folder's, which stay in their folder because a folder never holds a pinned row
    /// (mac-sidebar-folders F13). Clear keeps both.
    var pinnedRowIDs: Set<UUID> {
        let inSplits = Set(splits.flatMap(\.tabIDs))
        let loose = Set(nodes.compactMap { node -> UUID? in
            if case let .tab(id) = node { return id }
            return nil
        })
        return Set(tabs.filter { $0.wasPinned && !inSplits.contains($0.id) && loose.contains($0.id) }.map(\.id))
    }

    /// The session's tab list for its outline (mac-sidebar-folders): the folders and the tabs
    /// that aren't pinned rows, in the source's order. Empty when the session has no folder.
    var outlineNodes: [OutlineNode] {
        guard !folders.isEmpty else { return [] }
        let pinned = pinnedRowIDs
        func convert(_ nodes: [ImportPlan.Node]) -> [OutlineNode] {
            nodes.compactMap { node in
                switch node {
                case let .tab(id):
                    return pinned.contains(id) ? nil : .tab(id)
                case let .folder(folder):
                    return .folder(TabFolder(id: folder.id, title: TabOutline.title(folder.title), isFolded: folder.isFolded),
                                   convert(folder.children))
                }
            }
        }
        return convert(nodes)
    }
}

/// Set from the main thread when the user cancels, read by the reader off it.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
    func reset() { lock.withLock { value = false } }
}

/// A past import, for the chooser's list.
struct BrowserImportRecordRow: Identifiable, Equatable {
    let record: BrowserImportRecord
    let profileName: String
    var id: UUID { record.id }
}

/// One applied profile, for the summary.
struct BrowserImportResultRow: Identifiable, Equatable {
    let profileName: String
    let outcome: BrowserWorkspace.BrowserImportOutcome
    let notes: [ImportNote]
    var id: UUID { outcome.recordID }
}
