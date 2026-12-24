// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// The Keyboard Shortcuts panel's list of the menus' shortcuts, under the AppKit header that
/// `ShortcutsPanelController` builds. Each part is its own view (the SwiftUI structure rule).
struct ShortcutsPanelView: View {
    @Bindable var model: ShortcutsPanelModel

    var body: some View {
        ShortcutsListView(catalog: model.shown)
    }
}

private struct ShortcutsListView: View {
    var catalog: ShortcutCatalog

    var body: some View {
        if catalog.sections.isEmpty {
            Text("No Shortcuts")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: []) {
                    ForEach(catalog.sections) { section in
                        ShortcutSectionView(section: section)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
    }
}

private struct ShortcutSectionView: View {
    var section: ShortcutCatalog.Section

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(section.title)
                .font(.system(size: ChromeTokens.Control.fontCaption, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            ForEach(section.rows) { row in
                ShortcutRowView(row: row)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(section.title)
    }
}

/// A command and its shortcut in one keycap ("⇧⌘K").
private struct ShortcutRowView: View {
    var row: ShortcutCatalog.Row

    var body: some View {
        HStack(spacing: 8) {
            Text(row.title)
                .font(.system(size: ChromeTokens.Control.fontLabel))
                .lineLimit(1)
            Spacer(minLength: 12)
            KeycapLabel(keys: row.keys.joined())
        }
        .frame(height: ChromeTokens.Control.listRow)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.title), \(row.keys.joined())")
        .accessibilityIdentifier("keyboardShortcuts.row")
    }
}
