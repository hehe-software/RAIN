// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI
import UniformTypeIdentifiers

/// The page's customise panel (`mac-start-page-customize`): a popover from the corner button
/// with a checkbox per section, in the page's order. The page itself never changes into an
/// editing state: no outlines, badges or gallery.
struct StartPageCustomize: View {
    var model: StartPageModel
    @Environment(\.undoManager) private var undoManager

    /// The page's sections in order, then the ones not on it.
    private var sections: [StartPageSection] {
        let shown = model.settings.visibleSections
        return shown + StartPageSection.allCases.filter { $0.ships && !shown.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List {
                ForEach(sections, id: \.self) { section in
                    StartPageCustomizeRow(section: section, model: model)
                        .moveDisabled(model.settings.isHidden(section))
                }
                .onMove(perform: move)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 28)
            .frame(height: CGFloat(sections.count) * 28 + 8)
            Divider().padding(.vertical, 8)
            StartPageCustomizeOptions(model: model)
        }
        .padding(12)
        .frame(width: 320)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Customize New Tab Page")
        .accessibilityIdentifier("startPage.customize")
    }

    /// A drag reorders the sections on the page; the ones not on it stay below them.
    private func move(from source: IndexSet, to destination: Int) {
        let shown = model.settings.visibleSections
        guard let from = source.first, shown.indices.contains(from) else { return }
        let target = destination < shown.count ? shown[destination] : nil
        model.move(shown[from], before: target, undo: undoManager)
    }
}

private struct StartPageCustomizeRow: View {
    var section: StartPageSection
    var model: StartPageModel
    @Environment(\.undoManager) private var undoManager

    private var shown: Bool { !model.settings.isHidden(section) }

    var body: some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { shown }, set: { on in
                if on { model.add(section, undo: undoManager) } else { model.setHidden(section, hidden: true, undo: undoManager) }
            })) {
                // One column for the icons, so the names line up whatever a symbol's width.
                HStack(spacing: 6) {
                    Image(systemName: section.symbol).font(.system(size: 12)).foregroundStyle(.secondary)
                        .frame(width: 20).accessibilityHidden(true)
                    Text(section.title).font(.system(size: 13)).lineLimit(1).fixedSize()
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("startPage.customize.\(section.rawValue)")
            Spacer(minLength: 4)
            if shown {
                // Ticked, but the page has nothing of it to draw yet: say so, since the page won't.
                if !StartPageSectionContent.shows(section, model: model) || StartPageSectionContent.isEmpty(section, model: model) {
                    Text("Empty").font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                        .help("\(section.title) has nothing to show yet")
                }
                Picker("\(section.title) size", selection: Binding(get: { model.settings.size(of: section) },
                                                  set: { model.setSize(section, size: $0, undo: undoManager) })) {
                    ForEach(StartPageSize.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize()
                .help("How much of \(section.title) the page shows")
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
        .listRowSeparator(.hidden)
    }
}

/// Layout, the background picture and the way back to the defaults.
private struct StartPageCustomizeOptions: View {
    var model: StartPageModel
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Layout").font(.system(size: 13))
                Spacer()
                Picker("Layout", selection: Binding(get: { model.settings.layout }, set: { model.setLayout($0, undo: undoManager) })) {
                    Text("Rows").tag(StartPageLayout.rows)
                    Text("Grid").tag(StartPageLayout.grid)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                .accessibilityIdentifier("startPage.customize.layout")
            }
            HStack {
                Text("Background").font(.system(size: 13))
                Spacer()
                if model.background != nil {
                    Button("Remove") { model.removeBackground() }.controlSize(.small)
                }
                Button("Choose…", action: chooseImage).controlSize(.small)
            }
            HStack {
                Text("Sections").font(.system(size: 13))
                Spacer()
                Button("Restore Defaults") { model.reset(undo: undoManager) }.controlSize(.small)
                    .help("The default sections and layout")
                    .accessibilityIdentifier("startPage.customize.reset")
            }
            Text("New Tab style: Settings ▸ Appearance").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await model.setBackground(url: url) }
        }
    }
}
