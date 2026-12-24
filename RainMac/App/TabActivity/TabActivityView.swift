// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// Tab Activity's list (mac-tab-activity D2, D3, D9): a header with the counts and the note
/// about memory, then the table. The filter is in the Library's header. The action bar is AppKit, over it.
struct TabActivityView: View {
    @Bindable var model: TabActivityModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TabActivityHeader(model: model)
            TabActivityTable(model: model)
        }
    }
}

struct TabActivityHeader: View {
    @Bindable var model: TabActivityModel

    var body: some View {
        // The filter is in the Library's header, beside the search (`mac-sidebar-details`).
        VStack(alignment: .leading, spacing: 3) {
            Text(summary)
                .font(.system(size: ChromeTokens.Control.fontLabel, weight: .medium))
                .monospacedDigit()
                .accessibilityIdentifier("tabActivity.summary")
            Text("Rain can’t see how much memory a page uses. Sleeping a tab closes its page; it loads again when you go back to it.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ChromeTokens.Arc.libraryMargin)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var summary: String {
        let showing = model.showingCount
        let awake = "\(model.awakeCount) awake" + (showing > 0 ? " (\(showing) showing)" : "")
        return "\(awake) · \(model.asleepCount) asleep"
    }
}

struct TabActivityTable: View {
    @Bindable var model: TabActivityModel

    var body: some View {
        let now = model.now
        let timing = model.timing
        Table(model.shown, selection: $model.selection) {
            // The spare width of a wide window goes to the titles; the other columns keep a
            // reading width, so a row's facts stay beside its title.
            TableColumn("Tab") { row in TabActivityTitleCell(row: row) }
                .width(min: 160, ideal: 420)
            TableColumn("Session") { row in TabActivitySessionCell(row: row) }
                .width(min: 90, ideal: 150, max: 220)
            TableColumn("State") { row in TabActivityStateCell(row: row) }
                .width(min: 110, ideal: 120, max: 150)
            TableColumn("Auto-Sleep") { row in
                Text(row.autoSleepText(now: now, timing: timing))
                    .foregroundStyle(.secondary)
                    .help(row.autoSleepText(now: now, timing: timing))
            }
            .width(min: 150, ideal: 200, max: 280)
            TableColumn("Last Viewed") { row in Text(row.lastViewedText(now: now)).foregroundStyle(.secondary).monospacedDigit() }
                .width(min: 70, ideal: 100, max: 130)
        }
        .tableStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .contentMargins(.bottom, ChromeTokens.Control.bar + 24, for: .scrollContent)
        .contextMenu(forSelectionType: UUID.self) { ids in
            TabActivityRowMenu(model: model, ids: ids)
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first { model.goTo(id) }
        }
        .accessibilityIdentifier("tabActivity.table")
    }
}

struct TabActivityRowMenu: View {
    let model: TabActivityModel
    let ids: Set<UUID>

    var body: some View {
        if ids.count == 1, let id = ids.first {
            Button("Go to Tab") { model.goTo(id) }
        }
        Button("Sleep") {
            model.selection = ids
            model.sleepSelected()
        }
        .disabled(!model.rows.contains { ids.contains($0.id) && $0.canSleep })
    }
}

struct TabActivityTitleCell: View {
    let row: TabActivityRow

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(row.title).lineLimit(1).truncationMode(.tail)
                if let site = row.site, site != row.title {
                    Text(site).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if row.stops > 0 {
                Text("Stopped \(row.stops)×")
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(.quaternary))
                    .help("This tab’s page process ended \(row.stops == 1 ? "once" : "\(row.stops) times") since Rain opened. WebKit doesn’t say why.")
            }
        }
        // One height for every row: a row with a site under its title stood taller than one
        // without. 32 pt of content holds both lines; the table's own padding makes the pitch about 40.
        .frame(height: ChromeTokens.Control.listRow, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch row.kind {
        case .tile: "square.grid.2x2"
        case .pinned: "pin"
        case .tab: "doc"
        }
    }
}

struct TabActivitySessionCell: View {
    let row: TabActivityRow

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color(nsColor: SpaceTint.color(named: row.sessionColor)))
                .frame(width: 7, height: 7)
            Text(row.profileName.map { "\($0) · \(row.sessionName)" } ?? row.sessionName).lineLimit(1)
        }
    }
}

struct TabActivityStateCell: View {
    let row: TabActivityRow

    var body: some View {
        Label(row.state.title, systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(row.state == .asleep ? .secondary : .primary)
    }

    private var symbol: String {
        switch row.state {
        case .awake: "sun.max"
        case .stopped: "exclamationmark.triangle"
        case .loading: "arrow.triangle.2.circlepath"
        case .showing: "eye"
        case .asleep: "moon.zzz"
        }
    }
}
