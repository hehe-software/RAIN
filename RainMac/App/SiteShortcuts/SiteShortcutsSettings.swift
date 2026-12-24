// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import SwiftUI

/// The Site Shortcuts group's rows (`mac-site-shortcuts` D6): the saved shortcuts and the
/// drafts being written. A row is saved once its address and its combination are both
/// valid; a draft lives only while Settings is open.
@MainActor
@Observable
final class SiteShortcutsEditor {
    struct Row: Identifiable, Equatable {
        let id: UUID
        var addressText: String
        var address: URL?
        var chord: KeyChord?
        /// Why the address or the last recorded combination wasn't kept.
        var notice: String?

        var title: String { address.map(SiteShortcut.title(of:)) ?? "" }
    }

    static let addressNotice = "Enter a website address, such as example.com."

    private(set) var rows: [Row] = []
    /// The draft whose address field takes the keyboard next.
    var focusedRow: UUID?
    @ObservationIgnored let store: SiteShortcutStore
    /// The menu bar the combinations are checked against.
    @ObservationIgnored var menu: () -> NSMenu? = { NSApp.mainMenu }

    init(store: SiteShortcutStore? = nil) {
        self.store = store ?? .shared
        reload()
    }

    /// The saved shortcuts again, with the drafts after them. A saved row being edited (an
    /// address or a combination not saved yet) stays as it is while Settings is open; every
    /// other saved row shows the shortcut, and says so if a menu command or macOS has taken
    /// its combination since (D4).
    func reload() {
        let saved = store.shortcuts.map { shortcut in
            if let editing = rows.first(where: { $0.id == shortcut.id }),
               editing.address != shortcut.address || editing.chord != shortcut.chord {
                return editing
            }
            var row = Row(id: shortcut.id, addressText: SiteShortcut.editableAddress(shortcut.address),
                          address: shortcut.address, chord: shortcut.chord)
            row.notice = restingNotice(for: row)
            return row
        }
        let drafts = rows.filter { row in store.shortcut(row.id) == nil }
        rows = saved + drafts
    }

    /// Settings closed: what wasn't saved goes, edits of saved rows included.
    func discardDrafts() {
        rows = []
        reload()
    }

    @discardableResult
    func addRow() -> UUID {
        let row = Row(id: UUID(), addressText: "", address: nil, chord: nil)
        rows.append(row)
        focusedRow = row.id
        return row.id
    }

    /// The address as typed, on Return or when the field lets go of the keyboard.
    func commitAddress(_ text: String, for id: UUID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].addressText = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = AddressResolver.location(trimmed), SessionTab.isCommittedWebURL(url) else {
            // Nothing is saved from an address that isn't the one shown; a saved shortcut stays
            // as it was until the field holds a website again. An empty draft is just a draft.
            rows[index].address = nil
            rows[index].notice = trimmed.isEmpty && store.shortcut(id) == nil ? nil : Self.addressNotice
            if let notice = rows[index].notice { announce(notice) }
            return
        }
        rows[index].address = url
        rows[index].addressText = SiteShortcut.editableAddress(url)
        rows[index].notice = nil
        save(rows[index])
    }

    /// True when `chord` is kept; otherwise the row says why (D4) and nothing is saved.
    @discardableResult
    func record(_ chord: KeyChord, for id: UUID) -> Bool {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return false }
        if let refusal = refusal(for: chord, row: id) {
            rows[index].notice = SiteShortcutRules.message(for: refusal, chord: chord)
            announce(rows[index].notice ?? "")
            return false
        }
        rows[index].chord = chord
        rows[index].notice = restingNotice(for: rows[index])
        save(rows[index])
        return true
    }

    /// Recording ended without a new combination: a refusal's notice goes, the address's stays.
    func endRecording(for id: UUID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].notice = restingNotice(for: rows[index])
    }

    /// The rules, with every other row's combination counted, saved or not, so two rows can
    /// never hold one combination.
    private func refusal(for chord: KeyChord, row id: UUID) -> SiteShortcutRules.Refusal? {
        if let refusal = SiteShortcutRules.refusal(for: chord, shortcutID: id, shortcuts: store.shortcuts, menu: menu()) {
            return refusal
        }
        guard let other = rows.first(where: { $0.id != id && $0.chord == chord }) else { return nil }
        return other.title.isEmpty ? .menu(title: "another site shortcut") : .site(title: other.title)
    }

    /// What a row says when nothing was just refused: its address isn't a website, or its
    /// saved combination is now a menu command's or macOS's.
    private func restingNotice(for row: Row) -> String? {
        if row.address == nil, !row.addressText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Self.addressNotice }
        guard let chord = row.chord,
              let refusal = SiteShortcutRules.refusal(for: chord, shortcutID: row.id, shortcuts: store.shortcuts, menu: menu()) else {
            return nil
        }
        return SiteShortcutRules.message(for: refusal, chord: chord)
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Delete while recording: the row goes back to a draft until a new combination.
    func clearChord(for id: UUID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].chord = nil
        rows[index].notice = nil
        store.remove(id)
    }

    func remove(_ id: UUID) {
        rows.removeAll { $0.id == id }
        store.remove(id)
    }

    private func save(_ row: Row) {
        guard let address = row.address, let chord = row.chord else { return }
        if let refusal = refusal(for: chord, row: row.id), let index = rows.firstIndex(where: { $0.id == row.id }) {
            rows[index].notice = SiteShortcutRules.message(for: refusal, chord: chord)
            return
        }
        store.save(SiteShortcut(id: row.id, address: address, chord: chord))
    }
}

/// The group at the top of Settings ▸ Shortcuts.
struct SiteShortcutsSection: View {
    @Bindable var editor: SiteShortcutsEditor

    var body: some View {
        Section {
            ForEach(editor.rows) { row in
                SiteShortcutRow(editor: editor, row: row)
            }
            Button("Add Site Shortcut") { editor.addRow() }
                .accessibilityIdentifier("siteShortcut.add")
                .settingsAnchor(.siteShortcuts)
        } footer: {
            Text("Opens the site beside the current tab in split view. Press it again to hide it. In a text field, an ⌥ shortcut types its character; add ⌘, as in ⌥⌘J, to use it there too.")
        }
    }
}

/// A shortcut's address, keycap and remove button, with its notice below.
private struct SiteShortcutRow: View {
    let editor: SiteShortcutsEditor
    let row: SiteShortcutsEditor.Row
    @State private var text = ""
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField("Website", text: $text, prompt: Text("example.com"))
                    .labelsHidden()
                    .focused($addressFocused)
                    .onSubmit { editor.commitAddress(text, for: row.id) }
                    .onChange(of: addressFocused) { _, focused in
                        // Leaving the field commits an edit; leaving it unchanged does nothing.
                        if !focused, text != row.addressText { editor.commitAddress(text, for: row.id) }
                    }
                    .accessibilityLabel("Website")
                    .accessibilityIdentifier("siteShortcut.address")
                ShortcutRecorder(chord: row.chord, siteTitle: row.title,
                                 onRecord: { editor.record($0, for: row.id) },
                                 onClear: { editor.clearChord(for: row.id) },
                                 onCancel: { editor.endRecording(for: row.id) })
                    .fixedSize()
                Button {
                    editor.remove(row.id)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Remove")
                .accessibilityLabel(row.title.isEmpty ? "Remove" : "Remove \(row.title)")
                .accessibilityIdentifier("siteShortcut.remove")
            }
            if let notice = row.notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("siteShortcut.notice")
            }
        }
        .onAppear {
            text = row.addressText
            if editor.focusedRow == row.id {
                addressFocused = true
                editor.focusedRow = nil
            }
        }
        // The model's address is what was last committed; the field shows it whenever it changes.
        .onChange(of: row.addressText) { _, value in text = value }
    }
}
