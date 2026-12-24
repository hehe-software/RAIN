// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI
import UniformTypeIdentifiers

/// The New Tab page of the Start Page style (`mac-new-tab-page`). The address field is not
/// part of this view: it docks over the page's top slot from the window's address overlay.
struct StartPageView: View {
    var model: StartPageModel
    /// The tab this page belongs to; nil for the overview's picture.
    var sessionID: UUID? = nil
    /// The overview's picture of a New Tab that isn't on screen: drawn as an inactive pane.
    var idle = false
    @State private var reducedMotion = Motion.reduceMotion

    /// In a split only the active pane's page is live: the others draw inert, with no player,
    /// dim, focus ring or gallery (D2, D7).
    private var active: Bool {
        guard !idle else { return false }
        guard let sessionID, let current = model.activeSessionID else { return true }
        return sessionID == current
    }

    var body: some View {
        Group {
            // A private window shows only the docked field and its note, both drawn by the overlay.
            if model.isPrivate {
                Color.clear
            } else if active, let item = model.playingItem, let service = PlaylistPlaybackCenter.service {
                StartPagePlayer(model: model, item: item, service: service)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            } else {
                StartPageCanvas(model: model)
            }
        }
        .environment(\.startPageReducedMotion, reducedMotion)
        .environment(\.startPageActive, active)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)) { _ in
            reducedMotion = Motion.reduceMotion
        }
        .onReceive(NotificationCenter.default.publisher(for: BrowserAppearanceSettings.didChange)) { _ in
            reducedMotion = Motion.reduceMotion
        }
        .animation(StartPageMotion.player(reducedMotion), value: model.playingItem?.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier(model.isPrivate ? "privateStartPage" : "startPage")
    }
}

/// Kept for the Address Field style's private window, which still draws its note itself.
struct PrivateStartNote: View {
    var body: some View {
        VStack(spacing: ChromeTokens.space16) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: ChromeTokens.startPrivateSymbol, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Private Browsing").font(.system(size: ChromeTokens.startTitle, weight: .semibold))
            Text("Tabs and browsing data aren't kept after all private windows close.")
                .font(.system(size: ChromeTokens.startBody)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
        }
        .padding(ChromeTokens.space40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct StartPageCanvas: View {
    var model: StartPageModel
    @Environment(\.startPageReducedMotion) private var reduceMotion
    @Environment(\.startPageIsPicture) private var isPicture
    @Environment(\.undoManager) private var undoManager
    @Environment(\.startPageActive) private var active
    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < NewTabTokens.narrowWidth
            ZStack(alignment: .bottom) {
                if let background = model.background {
                    Image(nsImage: background).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                        .id(model.settings.backgroundFileName ?? "")
                        .transition(.opacity)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        StartPageColumn(model: model, narrow: narrow, width: NewTabTokens.column(in: geometry.size.width))
                            .environment(\.startPageNarrow, narrow)
                            .padding(.horizontal, narrow ? NewTabTokens.narrowSide : NewTabTokens.side)
                            .padding(.top, NewTabTokens.contentTop - NewTabTokens.scrollTop)
                            .padding(.bottom, 48)
                            .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.automatic)
                    // A click on the page takes the keyboard's ring away (D4).
                    .simultaneousGesture(TapGesture().onEnded { if model.focused != nil { model.focused = nil } })
                    .overlay(alignment: .top) { StartPageEdgeFade(hasPicture: model.background != nil) }
                    .clipped()
                    .padding(.top, NewTabTokens.scrollTop)
                    .onChange(of: model.focused) { _, item in
                        guard let item else { return }
                        withAnimation(StartPageMotion.layout(reduceMotion)) { proxy.scrollTo(item, anchor: .center) }
                    }
                }
                // The field's slot: the live field docks over it from the window's overlay; an
                // inactive split pane and the overview's picture show it inert (D2).
                StartPageInertField(width: min(ChromeTokens.Arc.fieldWidth, max(0, geometry.size.width - 2 * ChromeTokens.Arc.fieldMargin)))
                    .padding(.top, NewTabTokens.fieldTop)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                if !isPicture, active {
                    StartPageEditButton(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .transition(.opacity)
                }
            }
            .animation(StartPageMotion.layout(reduceMotion), value: model.background != nil)
            .clipped()
            .onChange(of: narrow, initial: true) { _, narrow in
                // The keyboard's order follows the active pane only.
                if active, model.narrow != narrow { model.narrow = narrow }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, url.isFileURL else { return false }
                Task { await model.setBackground(url: url) }
                return true
            }
            .contextMenu {
                if !isPicture, active {
                    Button("Customize Page…") { model.editing = true }
                }
            }
            .onExitCommand { if model.editing { model.editing = false } }
            .task(id: model.profileID) {
                // Showing the page counts like Rain becoming active (D8): guarded, never a probe of its own.
                if !isPicture { LocalServersMonitor.shared.refreshForPage() }
            }
            .onChange(of: LocalServersMonitor.shared.servers.isEmpty, initial: true) { _, empty in
                if !empty, !isPicture { model.markServersSeen() }
            }
        }
        .alert("The New Tab page could not be updated", isPresented: Binding(get: { !isPicture && model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }
}

/// The address field's look with nothing in it, drawn where the live field docks.
struct StartPageInertField: View {
    var width: CGFloat
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ChromeTokens.Arc.fieldRadius, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: ChromeTokens.Arc.fieldGlyph)).foregroundStyle(.secondary)
            Text("Search or enter address").font(.system(size: ChromeTokens.Arc.fieldFont)).foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, ChromeTokens.Arc.fieldPadding)
        .frame(width: width, height: ChromeTokens.Arc.fieldHeight)
        .background(shape.fill(Color(nsColor: ChromeTokens.Arc.cardGround.color(dark: scheme == .dark))))
        .overlay(shape.strokeBorder(Color(nsColor: ChromeTokens.Arc.hairline.color(dark: scheme == .dark))))
        .shadow(color: .black.opacity(Double(ChromeTokens.Arc.fieldShadowOpacity)), radius: ChromeTokens.Arc.fieldShadowRadius / 2,
                y: ChromeTokens.Arc.fieldShadowY / 2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The sections scroll in a viewport that starts at the docked field's bottom edge, so they
/// pass under it clipped, never behind it (D2). Over the card ground a short fade softens the
/// edge; over a background picture the clip alone does it. No layer mask: the overview draws
/// the page offscreen, and masks don't survive that.
struct StartPageEdgeFade: View {
    var hasPicture: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if !hasPicture {
            let ground = Color(nsColor: ChromeTokens.Arc.cardGround.color(dark: scheme == .dark))
            LinearGradient(colors: [ground, ground.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: NewTabTokens.edgeFade)
                .allowsHitTesting(false)
        }
    }
}

struct StartPageColumn: View {
    var model: StartPageModel
    var narrow: Bool
    var width: CGFloat = NewTabTokens.column
    @Environment(\.startPageReducedMotion) private var reduceMotion

    /// A section with nothing in it takes no place on the page: no header, no line saying
    /// what would be there (`mac-start-page-look`; the page used to open on an empty
    /// Playlist's sentence). The customise panel lists every section, shown or not.
    private var sections: [StartPageSection] {
        model.settings.visibleSections.filter {
            StartPageSectionContent.shows($0, model: model) && !StartPageSectionContent.isEmpty($0, model: model)
        }
    }

    /// The chosen sections that could show something, for the one line an empty page says.
    private var waiting: [StartPageSection] {
        model.settings.visibleSections.filter { StartPageSectionContent.shows($0, model: model) || $0 == .localServers }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: narrow ? NewTabTokens.narrowSectionGap : NewTabTokens.sectionGap) {
            StartPageWelcome(model: model)
            // Not while Welcome still leads the page (dismissed, or its first step taken).
            if sections.isEmpty, model.loaded, !waiting.isEmpty,
               model.settings.getStartedDismissed || model.settings.getStartedImportOpened {
                StartPageQuietLine(model: model, sections: waiting)
            } else {
                StartPageSectionList(model: model, sections: sections, grid: !narrow && model.settings.layout == .grid)
            }
        }
        .frame(maxWidth: width, alignment: .leading)
        .animation(StartPageMotion.layout(reduceMotion), value: sections)
        .animation(StartPageMotion.layout(reduceMotion), value: model.settings.layout)
    }
}

/// Rows stack one section per row; Grid pairs Small and Medium cards two across and gives a
/// Large card the whole row (D7).
struct StartPageSectionList: View {
    var model: StartPageModel
    var sections: [StartPageSection]
    var grid: Bool
    @Environment(\.startPageNarrow) private var narrow

    private var gridRows: [[StartPageSection]] {
        var rows: [[StartPageSection]] = []
        var pending: [StartPageSection] = []
        for section in sections {
            if model.settings.size(of: section) == .large {
                if !pending.isEmpty { rows.append(pending); pending = [] }
                rows.append([section])
            } else {
                pending.append(section)
                if pending.count == 2 { rows.append(pending); pending = [] }
            }
        }
        if !pending.isEmpty { rows.append(pending) }
        return rows
    }

    var body: some View {
        if grid {
            VStack(alignment: .leading, spacing: NewTabTokens.gridGap) {
                ForEach(gridRows, id: \.self) { row in
                    // Cards in a row share its height, as desktop widgets do.
                    HStack(alignment: .top, spacing: NewTabTokens.gridGap) {
                        ForEach(row) { section in
                            StartPageSectionView(section: section, model: model, card: true)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                        if row.count == 1, model.settings.size(of: row[0]) != .large {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: narrow ? NewTabTokens.narrowSectionGap : NewTabTokens.sectionGap) {
                ForEach(sections) { section in
                    StartPageSectionView(section: section, model: model, card: false)
                }
            }
        }
    }
}

/// One section: its header, its content at its size, and in edit mode its remove badge, grip
/// and size control (D12). Right-click offers the same.
struct StartPageSectionView: View {
    var section: StartPageSection
    var model: StartPageModel
    var card: Bool
    @Environment(\.undoManager) private var undoManager
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.startPageIsPicture) private var isPicture
    @Environment(\.startPageActive) private var active
    @Environment(\.startPageNarrow) private var narrow

    var body: some View {
        VStack(alignment: .leading, spacing: NewTabTokens.headerGap) {
            StartPageSectionHeader(section: section, model: model)
            StartPageSectionContent(section: section, model: model, size: model.settings.size(of: section), compact: narrow)
                .environment(\.startPageGridCard, card)
        }
        .padding(card ? NewTabTokens.gridPadding : 0)
        .background {
            if card {
                RoundedRectangle(cornerRadius: NewTabTokens.gridRadius, style: .continuous)
                    .fill(Color(nsColor: NewTabTokens.cardGround.color(dark: scheme == .dark)))
                    .overlay(RoundedRectangle(cornerRadius: NewTabTokens.gridRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(contrast == .increased ? NewTabTokens.contrastOutline : NewTabTokens.gridHairline)))
            }
        }
        .contextMenu {
            if !isPicture {
                ForEach(StartPageSize.allCases, id: \.self) { option in
                    Toggle(option.title, isOn: Binding(get: { model.settings.size(of: section) == option },
                                                       set: { if $0 { model.setSize(section, size: option, undo: undoManager) } }))
                }
                Divider()
                Button("Move Up") { model.move(section, by: -1, undo: undoManager) }
                    .disabled(model.settings.visibleSections.first == section)
                Button("Move Down") { model.move(section, by: 1, undo: undoManager) }
                    .disabled(model.settings.visibleSections.last == section)
                Divider()
                Button("Remove Section") { model.setHidden(section, hidden: true, undo: undoManager) }
                if active {
                    Divider()
                    Button("Customize Page…") { model.editing = true }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(section.title)
        .accessibilityIdentifier("startPage.\(section.rawValue)")
        .accessibilityAction(named: "Move Up") { model.move(section, by: -1, undo: undoManager) }
        .accessibilityAction(named: "Move Down") { model.move(section, by: 1, undo: undoManager) }
        .accessibilityAction(named: "Remove") { model.setHidden(section, hidden: true, undo: undoManager) }
        .accessibilityAction(named: "Make Larger") {
            let next = StartPageSize.allCases.firstIndex(of: model.settings.size(of: section)).map { min($0 + 1, 2) } ?? 1
            model.setSize(section, size: StartPageSize.allCases[next], undo: undoManager)
        }
        .accessibilityAction(named: "Make Smaller") {
            let next = StartPageSize.allCases.firstIndex(of: model.settings.size(of: section)).map { max($0 - 1, 0) } ?? 1
            model.setSize(section, size: StartPageSize.allCases[next], undo: undoManager)
        }
    }
}

struct StartPageSectionHeader: View {
    var section: StartPageSection
    var model: StartPageModel
    @Environment(\.startPageIsPicture) private var isPicture
    @Environment(\.startPageNarrow) private var narrow
    @Environment(\.startPageGridCard) private var card

    /// A title with weight, as a shelf's is; a widget card and a narrow pane keep the smaller one.
    private var small: Bool { narrow || card }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Button(action: { StartPageSectionContent.showAll(section, model: model) }) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(section.title)
                        .font(.system(size: small ? NewTabTokens.narrowHeaderSize : NewTabTokens.headerSize, weight: small ? .semibold : .bold))
                    Image(systemName: "chevron.right").font(.system(size: small ? 11 : 14, weight: .semibold)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPicture)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint("Shows all")
            Spacer(minLength: 8)
        }
        .dimmed(model, lit: false)
    }
}

extension View {
    /// While the field holds text the page dims, except what matches (D3).
    func dimmed(_ model: StartPageModel, lit: Bool) -> some View {
        modifier(StartPageDim(model: model, lit: lit))
    }
}

private struct StartPageDim: ViewModifier {
    var model: StartPageModel
    var lit: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.startPageReducedMotion) private var reduceMotion
    @Environment(\.startPageActive) private var active
    func body(content: Content) -> some View {
        let dims = active && model.dimsPage && !lit
        content
            .opacity(dims ? (reduceTransparency ? NewTabTokens.dimReduced : NewTabTokens.dim) : 1)
            .animation(StartPageMotion.dim(reduceMotion, dimming: model.dimsPage), value: dims)
    }
}

// MARK: First run (D13)

struct StartPageWelcome: View {
    var model: StartPageModel
    var defaultBrowser = DefaultBrowserService.live
    @ObservedObject private var passwords = PasswordManagerStatus.shared
    @Environment(\.startPageReducedMotion) private var reduceMotion
    @Environment(\.startPageIsPicture) private var isPicture
    @State private var isDefault: Bool
    @State private var settingDefault = false
    @State private var defaultMessage: String?

    /// What the last read found: a New Tab's card starts from it, so a finished card doesn't
    /// flash on each one. (Asking the system here would run on every draw of the page.)
    @MainActor private static var lastKnownDefault = false

    @MainActor
    init(model: StartPageModel) {
        self.model = model
        _isDefault = State(initialValue: Self.lastKnownDefault)
    }

    private var isVisible: Bool {
        !isPicture && model.profileID != nil && !model.settings.getStartedDismissed &&
            !(model.settings.getStartedImportOpened && isDefault && (!passwords.isInstalled || passwords.isEnabled == true))
    }

    var body: some View {
        Group {
            if isVisible {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Welcome to Rain")
                        .font(.system(size: 20, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("A few things to set up. Each one is also in Settings.")
                        .font(.system(size: NewTabTokens.body)).foregroundStyle(.secondary)
                        .padding(.top, 2).padding(.bottom, 10)
                    StartPageWelcomeRow(title: "Import from another browser", detail: "Bookmarks, history, passwords and open tabs.",
                                        symbol: "square.and.arrow.down", button: "Import…", prominent: true,
                                        identifier: "startPageMoveToRain", action: model.openImport)
                    Divider()
                    StartPageWelcomeRow(title: "Make Rain your default browser", detail: "Links from other apps open here.",
                                        symbol: "globe", button: "Make Default",
                                        identifier: "startPage.getStarted.defaultBrowser", completed: isDefault,
                                        busy: settingDefault) {
                        Task { await makeDefault() }
                    }
                    if passwords.isInstalled {
                        Divider()
                        StartPageWelcomeRow(title: "Fill passwords from the Passwords app", detail: "Turn on AutoFill for Rain in System Settings.",
                                            symbol: "key", button: "Turn On…",
                                            identifier: "startPage.getStarted.autoFill", completed: passwords.isEnabled == true,
                                            action: passwords.openSystemSettings)
                    }
                    if let defaultMessage {
                        Text(defaultMessage).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary).padding(.top, 6)
                    }
                    HStack {
                        Spacer()
                        Button("Not Now", action: model.dismissGetStarted)
                            .buttonStyle(.plain).foregroundStyle(.secondary).font(.system(size: NewTabTokens.body))
                            .accessibilityIdentifier("startPage.getStarted.dismiss")
                    }
                    .padding(.top, 8)
                }
                .padding(20)
                .frame(maxWidth: 560, alignment: .leading)
                .modifier(StartPageSurface(image: model.background != nil, radius: 14))
                .frame(maxWidth: .infinity)
                .dimmed(model, lit: false)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("startPage.getStarted")
                .transition(.opacity)
            }
        }
        .animation(StartPageMotion.layout(reduceMotion), value: isVisible)
        .task(id: model.profileID) { if !isPicture { await refreshStatus() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !isPicture { Task { await refreshStatus() } }
        }
    }

    private func refreshStatus() async {
        isDefault = defaultBrowser.isDefault()
        Self.lastKnownDefault = isDefault
        await passwords.refresh()
    }

    private func makeDefault() async {
        guard !settingDefault else { return }
        settingDefault = true
        defaultMessage = nil
        defer {
            settingDefault = false
            isDefault = defaultBrowser.isDefault()
        }
        do {
            try await defaultBrowser.makeDefault()
            if !defaultBrowser.isDefault() { defaultMessage = "The default browser wasn't changed." }
        } catch {
            defaultMessage = "Choose Rain in System Settings ▸ Desktop & Dock."
        }
    }
}

private struct StartPageWelcomeRow: View {
    var title: String
    var detail: String
    var symbol: String
    var button: String
    var prominent = false
    var identifier: String
    var completed = false
    var busy = false
    var action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(Color.accentColor).frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: NewTabTokens.body, weight: .medium))
                Text(detail).font(.system(size: NewTabTokens.secondary)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if completed {
                Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityLabel("Done")
            } else if prominent {
                Button(button, action: action).buttonStyle(.borderedProminent).controlSize(.small).disabled(busy)
                    .accessibilityIdentifier(identifier)
            } else {
                Button(button, action: action).controlSize(.small).disabled(busy)
                    .accessibilityIdentifier(identifier)
            }
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
        .accessibilityValue(completed ? "Completed" : "")
    }
}

/// What a page with nothing on it yet says, once, naming the sections its owner chose
/// (`mac-start-page-look`). Not under Welcome, and not on a page with every section removed.
struct StartPageQuietLine: View {
    var model: StartPageModel
    var sections: [StartPageSection]
    var body: some View {
        Text("Nothing to show yet: " + ListFormatter.localizedString(byJoining: sections.prefix(4).map(\.title)) + ".")
            .font(.system(size: NewTabTokens.body)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 8)
            .dimmed(model, lit: false)
            .accessibilityIdentifier("startPage.empty")
    }
}

/// Customise, in the page's bottom corner where a desktop's customise control sits; it stays
/// put while the sections scroll, and opens the panel (`mac-start-page-customize`).
struct StartPageEditButton: View {
    var model: StartPageModel
    @State private var hovered = false
    var body: some View {
        Button { model.editing.toggle() } label: {
            Image(systemName: "slider.horizontal.3").font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: NewTabTokens.editButton, height: NewTabTokens.editButton)
                .modifier(StartPageSurface(image: model.background != nil, radius: NewTabTokens.editButton / 2, hovered: hovered))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Customize Page…")
        .accessibilityLabel("Customize Page")
        .accessibilityIdentifier("startPage.edit")
        .popover(isPresented: Binding(get: { model.editing }, set: { model.editing = $0 }), arrowEdge: .top) {
            StartPageCustomize(model: model)
        }
        .padding(NewTabTokens.editInset)
        .dimmed(model, lit: false)
    }
}

// MARK: Shared styles

struct StartPageSurface: ViewModifier {
    var image: Bool
    var radius: CGFloat = ChromeTokens.radiusPanel
    var hovered = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.background {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            Group {
                if image && !reduceTransparency {
                    shape.fill(.ultraThinMaterial).overlay(shape.fill(hovered ? wash(.hover) : .clear))
                } else if image {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(Color(nsColor: NewTabTokens.tileGround.color(dark: scheme == .dark)))
                        .overlay(shape.fill(hovered ? wash(.hover) : .clear))
                }
            }
            .overlay {
                if contrast == .increased { shape.strokeBorder(Color.primary.opacity(NewTabTokens.contrastOutline)) }
            }
        }
        .animation(hovered ? StartPageMotion.hover : StartPageMotion.hoverOut, value: hovered)
    }

    /// The controls' ink washes (`mac-controls` D6i).
    private func wash(_ step: ChromeTokens.Control.Wash) -> Color {
        Color(nsColor: ChromeTokens.Control.wash(step, dark: scheme == .dark))
    }
}

/// The start page's row buttons on the controls' washes (`mac-controls` D6i): clear at rest, the
/// hover wash under the pointer, the pressed wash while pressed, dimmed when disabled. Rows don't
/// give, like the address and sidebar rows.
struct StartPageWashStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StartPageWashLabel(configuration: configuration)
    }
}

private struct StartPageWashLabel: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let step: ChromeTokens.Control.Wash? = !enabled ? nil : configuration.isPressed ? .pressed : hovered ? .hover : nil
        configuration.label
            .opacity(enabled ? 1 : ChromeTokens.Control.disabledAlpha)
            .background(RoundedRectangle(cornerRadius: ChromeTokens.Control.radius, style: .continuous)
                .fill(step.map { Color(nsColor: ChromeTokens.Control.wash($0, dark: scheme == .dark)) } ?? .clear))
            .onHover { hovered = $0 }
            .animation(hovered ? StartPageMotion.hover : StartPageMotion.hoverOut, value: hovered)
    }
}

/// A quiet capsule: Edit Page…, Play Here, Switch to Tab.
struct StartPageCapsuleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StartPageCapsuleLabel(configuration: configuration)
    }
}

private struct StartPageCapsuleLabel: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let step: ChromeTokens.Control.Wash = configuration.isPressed ? .pressed : hovered ? .hover : .rest
        configuration.label
            .font(.system(size: NewTabTokens.body))
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(Capsule().fill(Color(nsColor: ChromeTokens.Control.wash(step, dark: scheme == .dark))))
            .onHover { hovered = $0 }
    }
}

/// Start-page timing. Movement is `Motion.chrome` and is absent under Reduce Motion.
/// Hover is a fade on `Motion.curve`, the same control points as the sidebar washes.
@MainActor
enum StartPageMotion {
    static func layout(_ reduceMotion: Bool) -> Animation? {
        suppressed ? nil : (reduceMotion ? .easeOut(duration: Motion.reduced) : Motion.chrome.animation)
    }

    /// The player and a board in place: `zoom`, a cross-fade under Reduce Motion (D16).
    static func player(_ reduceMotion: Bool) -> Animation? {
        suppressed ? nil : (reduceMotion ? .easeOut(duration: Motion.reduced) : Motion.zoom.animation)
    }

    /// The typing dim: in on `overlayIn`, out on `crossFade`; a cut under Reduce Motion (D3).
    static func dim(_ reduceMotion: Bool, dimming: Bool) -> Animation? {
        guard !suppressed, !reduceMotion else { return nil }
        return .easeOut(duration: dimming ? Motion.overlayIn : Motion.crossFade)
    }

    private static var suppressed: Bool {
        #if DEBUG
        TestHostIsolation.isXCTestHost && !Motion.playsInTestHost
        #else
        false
        #endif
    }

    static var hoverOut: Animation? {
        suppressed ? nil : .timingCurve(0.2, 0, 0, 1, duration: 0.15)
    }

    static var hover: Animation? {
        suppressed ? nil : .linear(duration: 0)
    }

}

private struct StartPageReducedMotionKey: EnvironmentKey {
    static let defaultValue = true
}

/// Set when the start page is drawn as a picture for the tab overview: no tasks, no alerts,
/// and no Welcome card, whose state is only known after its task runs.
private struct StartPageIsPictureKey: EnvironmentKey {
    static let defaultValue = false
}

private struct StartPageActiveKey: EnvironmentKey {
    static let defaultValue = true
}

private struct StartPageNarrowKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var startPageReducedMotion: Bool {
        get { self[StartPageReducedMotionKey.self] }
        set { self[StartPageReducedMotionKey.self] = newValue }
    }
    var startPageIsPicture: Bool {
        get { self[StartPageIsPictureKey.self] }
        set { self[StartPageIsPictureKey.self] = newValue }
    }
    /// This page is the window's active pane (D2).
    var startPageActive: Bool {
        get { self[StartPageActiveKey.self] }
        set { self[StartPageActiveKey.self] = newValue }
    }
    /// This pane is narrower than the full layout (D7).
    var startPageNarrow: Bool {
        get { self[StartPageNarrowKey.self] }
        set { self[StartPageNarrowKey.self] = newValue }
    }
}
