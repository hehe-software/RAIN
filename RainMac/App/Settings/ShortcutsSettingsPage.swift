// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import SwiftUI

/// The Shortcuts page's list: the menus' shortcuts, read again each time the page shows
/// (`mac-settings-redesign` D7), the filter typed above them, and the site shortcuts' editor
/// (`mac-site-shortcuts` D6).
@MainActor
@Observable
final class SettingsShortcutsModel {
    var catalog = ShortcutCatalog(sections: [])
    var filter = ""
    /// Changes with every read of the menus: the page's form starts fresh, so a list whose
    /// sections changed (the Develop menu, a reopen) is never scrolled through a stale diff.
    private(set) var revision = 0
    var shown: ShortcutCatalog { catalog.filtered(by: filter) }
    let sites: SiteShortcutsEditor
    /// The site shortcuts show while nothing is filtered: the filter searches the menus.
    var showsSites: Bool { filter.trimmingCharacters(in: .whitespaces).isEmpty }

    init(sites: SiteShortcutsEditor? = nil) {
        self.sites = sites ?? SiteShortcutsEditor()
    }

    func reload(from menu: NSMenu? = NSApp.mainMenu) {
        catalog = ShortcutCatalog.forSettings(from: menu)
        sites.reload()
        revision += 1
    }
}

/// The menus' shortcuts are read-only: one keycap per
/// command, as in the ⌘/ panel, whose own list this shares. The site shortcuts above them are
/// the owner's own and editable.
struct ShortcutsSettingsPage: View {
    @Bindable var model: SettingsShortcutsModel
    let callbacks: SettingsCallbacks

    var body: some View {
        SettingsPane(.shortcuts, heading: model.showsSites ? "Site Shortcuts" : model.shown.sections.first?.title, accessory: {
            SettingsFilterField(text: $model.filter, placeholder: "Filter Shortcuts", identifier: "settings.shortcuts.filter")
                .frame(maxWidth: .infinity)
                // As wide as the groups below it: a header's content sits 10 pt inside them.
                .padding(.horizontal, -10)
        }) {
            if model.showsSites {
                SiteShortcutsSection(editor: model.sites)
            }
            ShortcutsSettingsSections(catalog: model.shown, headsPage: !model.showsSites)

            Section {
                Button(SettingsEntry.keyboardSettings.title, action: callbacks.onOpenShortcutSettings)
                    .accessibilityIdentifier("openShortcutSettingsButton")
                    .accessibilityLabel("Open Keyboard Settings")
                    .settingsAnchor(.keyboardSettings)
            } header: {
                Text("Sessions")
            } footer: {
                Text("⌃1–⌃0 switch sessions. If Mission Control uses those shortcuts, change them in System Settings > Keyboard > Keyboard Shortcuts > Mission Control.")
            }
        }
        .id(model.revision)
    }
}

private struct ShortcutsSettingsSections: View {
    var catalog: ShortcutCatalog
    /// Whether the first group's title is the page's heading: not under the site shortcuts.
    var headsPage = true

    var body: some View {
        if catalog.sections.isEmpty {
            Section {
                Text("No Shortcuts")
                    .foregroundStyle(.secondary)
            }
        }
        ForEach(catalog.sections) { section in
            // The first group's title is the page header's last line (`SettingsPane.heading`).
            if headsPage, section.id == catalog.sections.first?.id {
                Section { ShortcutSettingsRows(rows: section.rows) }
            } else {
                Section(section.title) { ShortcutSettingsRows(rows: section.rows) }
            }
        }
    }
}

/// Keyed by the anchor: the form builds rows lazily, and it can scroll to a row it hasn't built
/// only by the row's identity in the `ForEach` (D4).
private struct ShortcutSettingsRows: View {
    var rows: [ShortcutCatalog.Row]

    var body: some View {
        ForEach(rows, id: \.settingsAnchor) { row in
            ShortcutSettingsRow(row: row)
        }
    }
}

/// A command and its shortcut in one keycap ("⇧⌘K").
private struct ShortcutSettingsRow: View {
    var row: ShortcutCatalog.Row

    var body: some View {
        LabeledContent(row.title) {
            KeycapLabel(keys: row.keys.joined())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.title), \(row.keys.joined())")
        .accessibilityIdentifier("settings.shortcuts.row")
        .settingsAnchor(id: row.settingsAnchor)
    }
}

extension ShortcutCatalog.Row {
    /// The row's scroll anchor on the Shortcuts page, and its search result's id.
    var settingsAnchor: String { SettingsEntry.shortcutAnchor(self) }
}
