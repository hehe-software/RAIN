// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import UniformTypeIdentifiers

struct PasswordImportSummary: Sendable, Equatable {
    var added = 0
    var updated = 0
    var unchanged = 0
    var invalid = 0
    var duplicates = 0
    var notImported = PasswordImportSkipped()
    var remaining = 0
    var cancelled = false
    var failure: String?

    /// A short paragraph naming only what happened, such as "Added 109 passwords." It was a
    /// column of every count, zeros included.
    var text: String {
        func count(_ n: Int, _ noun: String, _ plural: String? = nil) -> String { "\(n.formatted()) \(n == 1 ? noun : plural ?? noun + "s")" }
        func were(_ n: Int) -> String { n == 1 ? "was" : "were" }
        var sentences: [String] = []
        switch (added, updated) {
        case (0, 0): break
        case (_, 0): sentences.append("Added \(count(added, "password")).")
        case (0, _): sentences.append("Updated \(count(updated, "password")).")
        default: sentences.append("Added \(count(added, "password")) and updated \(updated.formatted()).")
        }
        if unchanged > 0 { sentences.append("\(count(unchanged, "password")) \(were(unchanged)) already in Rain.") }
        if duplicates > 0 { sentences.append("\(count(duplicates, "duplicate row")) \(were(duplicates)) combined.") }
        if invalid > 0 { sentences.append("\(count(invalid, "row")) couldn't be used: no web address or password, or a broken line.") }
        let kinds = [count(notImported.cards, "card"), count(notImported.notes, "note"),
                     count(notImported.identities, "identity", "identities"), count(notImported.codes, "verification code"),
                     count(notImported.other, "other item")]
        let skipped = zip([notImported.cards, notImported.notes, notImported.identities, notImported.codes, notImported.other], kinds)
            .filter { $0.0 > 0 }.map(\.1)
        if !skipped.isEmpty { sentences.append("Not imported: " + skipped.joined(separator: ", ") + ".") }
        if remaining > 0 { sentences.append("\(count(remaining, "password")) \(were(remaining)) not processed.") }
        if cancelled { sentences.append(added + updated == 0 ? "Nothing was imported." : "Passwords already imported are kept.") }
        if let failure { sentences.append(failure) }
        return sentences.isEmpty ? "The file had no passwords to import." : sentences.joined(separator: " ")
    }
}

@MainActor
final class PasswordImportCoordinator {
    private let store: CredentialStore
    private(set) var lastSummary: PasswordImportSummary?
    private var work: Task<Void, Never>?
    private var progress: NSAlert?
    var onSummary: ((PasswordImportSummary) -> Void)?
    var log: PasswordImportLog?
    var isRunning: Bool { work != nil }

    init(store: CredentialStore) { self.store = store }

    /// Non-UI entry point. Caller supplies a synthetic URL in tests or a user-picked URL in UI.
    /// Store methods are @MainActor by contract; their implementation owns the
    /// off-main keychain I/O. Batches yield to keep chrome and cancellation responsive.
    func importFile(_ url: URL) async -> PasswordImportSummary {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let log = self.log
        let parse = Task.detached(priority: .userInitiated) {
            try PasswordImportPrepared(PasswordExportReader.read(url, log: log))
        }
        var summary = PasswordImportSummary()
        do {
            var parsed = try await withTaskCancellationHandler(operation: { try await parse.value }, onCancel: { parse.cancel() })
            summary.invalid = parsed.invalid
            summary.notImported = parsed.skipped
            summary.duplicates = parsed.duplicates
            var logins = parsed.logins
            parsed.logins.removeAll(keepingCapacity: false)
            defer { logins.removeAll(keepingCapacity: false) }
            summary.remaining = logins.count
            for index in logins.indices {
                try Task.checkCancellation()
                if try await store.containsIdentical(logins[index]) {
                    summary.unchanged += 1
                } else {
                    try Task.checkCancellation()
                    let result = try await store.save(logins[index])
                    switch result {
                    case .added: summary.added += 1
                    case .updated: summary.updated += 1
                    case .unchanged: summary.unchanged += 1
                    }
                }
                summary.remaining -= 1
                log?.record(.saved)
                if index % 32 == 31 { await Task.yield() }
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                summary.cancelled = true
                log?.record(.cancelled)
            } else {
                log?.record(.failed)
                if let error = error as? PasswordImportError { summary.failure = error.errorDescription }
                else if case let CredentialStoreError.keychain(status) = error { summary.failure = "Passwords couldn't be stored (status \(status))." }
                else { summary.failure = "Password import couldn't finish." }
            }
        }
        lastSummary = summary
        return summary
    }

    func cancel() { work?.cancel() }

    func chooseExportFile(parent: NSWindow) {
        guard work == nil, parent.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Passwords"
        panel.prompt = "Import"
        panel.allowedContentTypes = [.commaSeparatedText, .zip]
        panel.allowsOtherFileTypes = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: parent) { [weak self, weak parent] response in
            guard response == .OK, let url = panel.url, let self, let parent else { return }
            self.start(url, parent: parent)
        }
    }

    private func start(_ url: URL, parent: NSWindow) {
        guard work == nil else { return }
        let progress = NSAlert()
        progress.messageText = "Importing Passwords…"
        progress.informativeText = "Cancel stops the remaining passwords. Passwords already imported are kept."
        progress.addButton(withTitle: "Cancel")
        self.progress = progress
        progress.beginSheetModal(for: parent) { [weak self, weak progress] _ in
            guard let self, let progress, self.progress === progress else { return }
            self.cancel()
        }
        work = Task { [self] in
            let summary = await importFile(url)
            // End the progress sheet before presenting the summary. Its completion
            // may run later; clear work first so it cannot cancel another import.
            self.progress = nil
            work = nil
            if parent.attachedSheet === progress.window { parent.endSheet(progress.window) }
            progress.window.orderOut(nil)
            onSummary?(summary)
            showSummary(summary, url: url, parent: parent)
        }
    }

    private func showSummary(_ summary: PasswordImportSummary, url: URL, parent: NSWindow) {
        let alert = NSAlert()
        alert.messageText = summary.cancelled ? "Password import canceled" : (summary.failure == nil ? "Password import finished" : "Password import stopped")
        alert.informativeText = summary.text
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Move the File to the Trash")
        alert.beginSheetModal(for: parent) { response in
            guard response == .alertSecondButtonReturn else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            NSWorkspace.shared.recycle([url]) { _, error in
                if scoped { url.stopAccessingSecurityScopedResource() }
                if error != nil {
                    DispatchQueue.main.async {
                        let failure = NSAlert()
                        failure.messageText = "The export file couldn't be moved to the Trash."
                        failure.addButton(withTitle: "OK")
                        failure.beginSheetModal(for: parent)
                    }
                }
            }
        }
    }
}

/// Deduplication stays with parsing on the worker, rather than blocking chrome
/// while hashing a large export. Preserve last-row order as well as last value.
private struct PasswordImportPrepared: Sendable {
    var logins: [NewLogin]
    let invalid: Int
    let skipped: PasswordImportSkipped
    let duplicates: Int

    init(_ parsed: PasswordCSVResult) throws {
        struct Key: Hashable { let origin: LoginOrigin; let username: String }
        var last: [Key: Int] = [:]
        for (index, login) in parsed.logins.enumerated() {
            if index % 32 == 0 { try Task.checkCancellation() }
            last[Key(origin: login.origin, username: login.username)] = index
        }
        logins = parsed.logins.enumerated().filter {
            last[Key(origin: $0.element.origin, username: $0.element.username)] == $0.offset
        }.map(\.element)
        invalid = parsed.invalid
        skipped = parsed.skipped
        duplicates = parsed.valid - logins.count
    }
}
