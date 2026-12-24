// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import RaindropImport
import RaindropModels
import SwiftUI
import UniformTypeIdentifiers

enum BrowserImportParser {
    /// Rain validates the file, then Raindrop sees only the rebuilt archive.
    static func parse(_ url: URL) throws -> BrowserImportParse {
        switch url.pathExtension.lowercased() {
        case "zip":
            return try ImportSanitizer.importZIP(at: url)
        case "html", "htm":
            return try ImportSanitizer.importHTML(at: url)
        default:
            throw ImportError.unreadableFile
        }
    }
}

/// The browser window that owns `window`, walking `parent` and `sheetParent`.
@MainActor
enum BrowserImportPrivacy {
    static func owningController(from window: NSWindow?) -> BrowserWindowController? {
        guard var window else { return nil }
        // A floating video's panel can be key; menus that look up the key window's browser
        // window mean the window of the tab it floats from (mac-floating-videos).
        if let panel = window as? FloatingVideoPanel,
           let owner = FloatingVideos.shared.entries.first(where: { $0.panel === panel })?.session?.pageDialogWindow
                ?? NSApp.mainWindow, owner !== panel {
            window = owner
        }
        var seen = Set<ObjectIdentifier>()
        var pending = [window]
        var index = 0
        while index < pending.count {
            let candidate = pending[index]
            index += 1
            if !seen.insert(ObjectIdentifier(candidate)).inserted { continue }
            if let controller = candidate.windowController as? BrowserWindowController {
                return controller
            }
            if let parent = candidate.parent {
                pending.append(parent)
            }
            if let sheetParent = candidate.sheetParent, sheetParent !== candidate.parent {
                pending.append(sheetParent)
            }
        }
        return nil
    }

    static func blocksImport(from window: NSWindow?) -> Bool {
        owningController(from: window)?.session.isPrivate == true
    }
}

enum BrowserImportPanel {
    /// Safari's "Export Browsing Data" zip, and Netscape bookmarks HTML.
    static var readableTypes: [UTType] {
        var types: [UTType] = [.zip, .html]
        if let htm = UTType(filenameExtension: "htm"),
           !types.contains(where: { $0 == htm || htm.conforms(to: $0) }) {
            types.append(htm)
        }
        return types
    }

    static func allowsFileExtension(_ ext: String) -> Bool {
        guard let type = UTType(filenameExtension: ext.lowercased()) else { return false }
        return readableTypes.contains { type == $0 || type.conforms(to: $0) }
    }

    static func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Import From Browser"
        panel.prompt = "Import"
        panel.message = "Choose a Safari export (.zip) or a bookmarks file (.html)."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.allowedContentTypes = readableTypes
        panel.allowsOtherFileTypes = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

enum BrowserImportFormatting {
    static func sourceTitle(_ source: ImportSource) -> String {
        switch source {
        case let .safariArchive(name, version):
            let browser = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let shown = browser.isEmpty ? "Safari" : browser
            let trimmedVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedVersion.isEmpty else { return shown }
            return "\(shown) \(trimmedVersion)"
        case .bookmarksHTML:
            return "Bookmarks HTML"
        case let .browserFolder(browserID):
            return BrowserImportSources.name(forID: browserID)
        }
    }

    /// Key window's profile when it is in the list, otherwise Personal, otherwise the first profile.
    static func resolvedProfileID(in profiles: [BrowserProfile], preferred: UUID) -> UUID? {
        if profiles.contains(where: { $0.id == preferred }) { return preferred }
        if profiles.contains(where: { $0.id == BrowserProfile.personalID }) { return BrowserProfile.personalID }
        return profiles.first?.id
    }
}

struct BrowserImportPreview: Equatable, Sendable {
    var sourceTitle: String
    var bookmarkCount: Int
    var readingListCount: Int
    var historyCount: Int
    var rejectedLinks: Int
    var profiles: [BrowserProfile]
    var defaultProfileID: UUID
}

struct BrowserImportDecision: Equatable, Sendable {
    var profileID: UUID
    var kinds: BrowserImportKinds
}

struct BrowserImportSummary: Equatable, Sendable {
    static let unencryptedExportNote = "The export file isn't encrypted. Delete it if you no longer need it. Passwords belong in the Passwords app."

    var counts: BrowserImportCounts
    var unencryptedExportNote: String?

    static func make(counts: BrowserImportCounts, source: ImportSource) -> BrowserImportSummary {
        let note: String?
        if case .safariArchive = source {
            note = Self.unencryptedExportNote
        } else {
            note = nil
        }
        return BrowserImportSummary(counts: counts, unencryptedExportNote: note)
    }

    var text: String {
        var lines = [
            "Imported \(counts.imported).",
            skippedLine,
            "Rejected \(counts.rejected).",
        ]
        if counts.mergedRows > 0 {
            let noun = counts.mergedRows == 1 ? "row" : "rows"
            lines.append("Merged \(counts.mergedRows) \(noun).")
        }
        if counts.olderThanHistoryLimit == 1 {
            lines.append("1 row is older than the history limit.")
        } else if counts.olderThanHistoryLimit > 1 {
            lines.append("\(counts.olderThanHistoryLimit) rows are older than the history limit.")
        }
        if let unencryptedExportNote {
            lines.append("")
            lines.append(unencryptedExportNote)
        }
        return lines.joined(separator: "\n")
    }

    private var skippedLine: String {
        let noun = counts.skippedDuplicates == 1 ? "duplicate" : "duplicates"
        return "Skipped \(counts.skippedDuplicates) \(noun)."
    }
}

@MainActor
final class BrowserImportProgressToken {
    private var dismissHandler: () -> Void

    init(dismiss: @escaping () -> Void) {
        self.dismissHandler = dismiss
    }

    func dismiss() {
        let handler = dismissHandler
        dismissHandler = {}
        handler()
    }
}

/// File > Import From Browser. Private windows cannot start it. Parsing happens off the main thread.
@MainActor
final class BrowserImportCoordinator {
    static let largeFileByteCount = 1_048_576

    struct StartRequest: Equatable, Sendable {
        var privateWindowIsKey: Bool
        var libraryAvailable: Bool
        var defaultProfileID: UUID
    }

    var chooseFile: () -> URL? = { BrowserImportPanel.choose() }
    var fileByteCount: (URL) -> Int? = { url in
        try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }
    var parseFile: @Sendable (URL) throws -> BrowserImportParse = { url in
        try BrowserImportParser.parse(url)
    }
    var loadProfiles: () async throws -> [BrowserProfile] = { [] }
    var importBatch: (ImportBatch, UUID, BrowserImportKinds, [BrowserImportRejection]) async throws -> BrowserImportCounts = { _, _, _, _ in
        throw BrowserLibraryController.Failure.unavailable
    }
    var sheetParent: () -> NSWindow? = { NSApp.keyWindow }
    var presentProgress: (Int, NSWindow?, @escaping () -> Void) -> BrowserImportProgressToken = { byteCount, parent, onCancel in
        BrowserImportDialogs.presentProgress(byteCount: byteCount, onCancel: onCancel, parent: parent)
    }
    var presentReview: (BrowserImportPreview, NSWindow?) async -> BrowserImportDecision? = { preview, parent in
        await BrowserImportDialogs.review(preview, parent: parent)
    }
    var presentSummary: (BrowserImportSummary) -> Void = { summary in
        BrowserImportDialogs.summary(summary)
    }
    var presentFailure: (String) -> Void = { message in
        BrowserImportDialogs.failure(message)
    }

    private var work: Task<Void, Never>?
    private var parseTask: Task<BrowserImportParse, Error>?
    private var progressToken: BrowserImportProgressToken?

    func canStart(privateWindowIsKey: Bool, libraryAvailable: Bool) -> Bool {
        libraryAvailable && !privateWindowIsKey && work == nil
    }

    static func showsProgress(byteCount: Int?) -> Bool {
        guard let byteCount else { return false }
        return byteCount >= largeFileByteCount
    }

    static func makePreview(
        parsed: BrowserImportParse,
        profiles: [BrowserProfile],
        preferredProfileID: UUID
    ) -> BrowserImportPreview? {
        guard let profileID = BrowserImportFormatting.resolvedProfileID(in: profiles, preferred: preferredProfileID) else {
            return nil
        }
        let batch = parsed.batch
        let typed = parsed.rejections.reduce(0) { $0 + $1.count }
        let untyped = BrowserImportRules.rejectedRowCount(in: batch.skipped)
        return BrowserImportPreview(
            sourceTitle: BrowserImportFormatting.sourceTitle(batch.source),
            bookmarkCount: batch.bookmarks.count,
            readingListCount: batch.readingList.count,
            historyCount: BrowserImportRules.mergedHistory(batch.historyByProfile).count,
            rejectedLinks: max(typed, untyped),
            profiles: profiles,
            defaultProfileID: profileID
        )
    }

    func begin(_ request: StartRequest) {
        guard canStart(privateWindowIsKey: request.privateWindowIsKey, libraryAvailable: request.libraryAvailable) else {
            return
        }
        guard let url = chooseFile() else { return }
        let preferred = request.defaultProfileID
        work = Task { [weak self] in
            guard let self else { return }
            await self.consume(url, preferredProfileID: preferred)
            self.work = nil
        }
    }

    func finish() async {
        await work?.value
    }

    private func consume(_ url: URL, preferredProfileID: UUID) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let byteCount = fileByteCount(url)
        let parse = parseFile
        if Self.showsProgress(byteCount: byteCount), let byteCount {
            let token = presentProgress(byteCount, sheetParent()) { [weak self] in
                self?.parseTask?.cancel()
                self?.work?.cancel()
                self?.progressToken?.dismiss()
            }
            progressToken = token
        }
        let task = Task.detached(priority: .userInitiated) {
            try parse(url)
        }
        parseTask = task
        defer {
            parseTask = nil
            progressToken = nil
        }
        let parsed: BrowserImportParse
        do {
            parsed = try await task.value
        } catch {
            progressToken?.dismiss()
            if error is CancellationError || Task.isCancelled { return }
            presentFailure(Self.failureText(error))
            return
        }
        progressToken?.dismiss()
        guard !Task.isCancelled else { return }

        let profiles: [BrowserProfile]
        do {
            profiles = try await loadProfiles()
        } catch {
            presentFailure("Profiles couldn't be read.")
            return
        }
        guard let preview = Self.makePreview(parsed: parsed, profiles: profiles, preferredProfileID: preferredProfileID) else {
            presentFailure("No profile is available.")
            return
        }
        guard let decision = await presentReview(preview, sheetParent()) else { return }
        guard decision.kinds.importsAnything else { return }

        let counts: BrowserImportCounts
        do {
            counts = try await importBatch(parsed.batch, decision.profileID, decision.kinds, parsed.rejections)
        } catch {
            var message = Self.failureText(error)
            if case .safariArchive = parsed.batch.source {
                message += "\n\n\(BrowserImportSummary.unencryptedExportNote)"
            }
            presentFailure(message)
            return
        }
        presentSummary(.make(counts: counts, source: parsed.batch.source))
    }

    private static func failureText(_ error: Error) -> String {
        if let described = error as? LocalizedError, let text = described.errorDescription, !text.isEmpty {
            return text
        }
        return "The file couldn't be read."
    }
}

@MainActor
enum BrowserImportDialogs {
    static func presentProgress(
        byteCount: Int,
        onCancel: @escaping () -> Void,
        parent: NSWindow?
    ) -> BrowserImportProgressToken {
        let sheet = BrowserImportSheet()
        sheet.onClose = onCancel
        sheet.present(
            title: "Import From Browser",
            parent: parent,
            root: BrowserImportProgressView(byteCount: byteCount, onCancel: onCancel)
        )
        return BrowserImportProgressToken {
            sheet.onClose = nil
            sheet.dismiss()
        }
    }

    static func review(_ preview: BrowserImportPreview, parent: NSWindow?) async -> BrowserImportDecision? {
        let sheet = BrowserImportSheet()
        return await withCheckedContinuation { continuation in
            let once = OnceDecision(continuation)
            sheet.onClose = { once.resume(nil) }
            sheet.present(
                title: "Import From Browser",
                parent: parent,
                root: BrowserImportReviewView(preview: preview) { decision in
                    sheet.onClose = nil
                    once.resume(decision)
                    sheet.dismiss()
                }
            )
        }
    }

    static func summary(_ summary: BrowserImportSummary) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Import finished"
        alert.informativeText = summary.text
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    static func failure(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Import couldn't finish"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

@MainActor
private final class OnceDecision {
    private var continuation: CheckedContinuation<BrowserImportDecision?, Never>?

    init(_ continuation: CheckedContinuation<BrowserImportDecision?, Never>) {
        self.continuation = continuation
    }

    func resume(_ decision: BrowserImportDecision?) {
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: decision)
    }
}

@MainActor
final class BrowserImportSheet: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?
    private var window: NSWindow?
    private var parent: NSWindow?

    func present<Content: View>(title: String, parent: NSWindow?, root: Content) {
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        self.parent = parent
        if let parent {
            parent.beginSheet(window)
        } else {
            window.center()
            WindowOrdering.makeKeyAndOrderFront(window)
        }
    }

    func dismiss() {
        onClose = nil
        guard let window else { return }
        if let parent {
            parent.endSheet(window)
        }
        window.orderOut(nil)
        window.close()
        self.window = nil
        self.parent = nil
    }

    func windowWillClose(_ notification: Notification) {
        let onClose = self.onClose
        self.onClose = nil
        self.window = nil
        self.parent = nil
        onClose?()
    }
}

private struct BrowserImportProgressView: View {
    let byteCount: Int
    let onCancel: () -> Void
    @State private var cancelled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ProgressView()
                .progressViewStyle(.linear)
                .accessibilityIdentifier("browserImportProgress")
            Text(cancelled ? "Canceling…" : "Reading \(formattedSize)…")
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .disabled(cancelled)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    private func cancel() {
        cancelled = true
        onCancel()
    }
}

private struct BrowserImportReviewView: View {
    let preview: BrowserImportPreview
    let onDecide: (BrowserImportDecision?) -> Void

    @State private var profileID: UUID
    @State private var bookmarks: Bool
    @State private var readingList: Bool
    @State private var history: Bool

    init(preview: BrowserImportPreview, onDecide: @escaping (BrowserImportDecision?) -> Void) {
        self.preview = preview
        self.onDecide = onDecide
        _profileID = State(initialValue: preview.defaultProfileID)
        _bookmarks = State(initialValue: preview.bookmarkCount > 0)
        _readingList = State(initialValue: preview.readingListCount > 0)
        _history = State(initialValue: preview.historyCount > 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            BrowserImportSourceHeading(
                title: preview.sourceTitle,
                rejectedLinks: preview.rejectedLinks
            )
            BrowserImportKindToggles(
                bookmarkCount: preview.bookmarkCount,
                readingListCount: preview.readingListCount,
                historyCount: preview.historyCount,
                bookmarks: $bookmarks,
                readingList: $readingList,
                history: $history
            )
            Picker("Profile", selection: $profileID) {
                ForEach(preview.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("browserImportProfile")
            HStack {
                Spacer()
                Button("Cancel") { onDecide(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Import") { importSelected() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canImport)
                    .accessibilityIdentifier("browserImportConfirm")
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var canImport: Bool {
        (bookmarks && preview.bookmarkCount > 0)
            || (readingList && preview.readingListCount > 0)
            || (history && preview.historyCount > 0)
    }

    private func importSelected() {
        onDecide(BrowserImportDecision(
            profileID: profileID,
            kinds: BrowserImportKinds(bookmarks: bookmarks, readingList: readingList, history: history)
        ))
    }
}

private struct BrowserImportSourceHeading: View {
    let title: String
    let rejectedLinks: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.headline)
                .accessibilityIdentifier("browserImportSource")
            if rejectedLinks > 0 {
                Text("\(rejectedLinks) links were rejected.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct BrowserImportKindToggles: View {
    let bookmarkCount: Int
    let readingListCount: Int
    let historyCount: Int
    @Binding var bookmarks: Bool
    @Binding var readingList: Bool
    @Binding var history: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BrowserImportKindToggle(title: "Bookmarks", count: bookmarkCount, isOn: $bookmarks, identifier: "browserImportBookmarks")
            BrowserImportKindToggle(title: "Reading List", count: readingListCount, isOn: $readingList, identifier: "browserImportReadingList")
            BrowserImportKindToggle(title: "History", count: historyCount, isOn: $history, identifier: "browserImportHistory")
        }
    }
}

/// One count row: the checkbox and kind at the leading edge, the count trailing
/// in 12 pt secondary monospaced digits (spec 3.16).
private struct BrowserImportKindToggle: View {
    let title: String
    let count: Int
    @Binding var isOn: Bool
    let identifier: String

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack {
                Text(title)
                Spacer(minLength: ChromeTokens.space16)
                Text(count, format: .number)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .toggleStyle(.checkbox)
        .disabled(count == 0)
        .accessibilityIdentifier(identifier)
    }
}
