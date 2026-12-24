// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The Settings sidebar (`mac-settings-redesign` D4, D5): Search Settings, then the pages in
/// three groups, or the search results while the field has text. A stock search field and a
/// table, so the arrow keys, type-select, VoiceOver and Full Keyboard Access are AppKit's own.
@MainActor
final class SettingsSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum Row: Equatable {
        case page(SettingsPage)
        case result(SettingsSearchResult)
        case empty
    }

    /// System Settings' sidebar on macOS 26, measured beside Rain's at one scale: 32 pt rows, 13 pt more above a
    /// group, the field 9 pt under the titlebar's safe area and 11 pt in from the sides.
    static let rowHeight: CGFloat = 32
    static let resultHeight: CGFloat = 40
    /// The space above a group's first page: part of that row, so the arrow keys and VoiceOver
    /// never stop on a blank row.
    static let groupGap: CGFloat = 13
    static let sideInset: CGFloat = 11

    private let navigation: SettingsNavigation
    private let isAvailable: (SettingsEntry) -> Bool
    /// Opens a result; the controller clears the Shortcuts filter first for a shortcut.
    private let openResult: (SettingsSearchResult) -> Void
    let searchField = NSSearchField()
    let table = SettingsSidebarTable()
    private(set) var rows: [Row] = []
    /// The menus' shortcuts, read once when a search starts (reading asks lazy menus to fill).
    private var searchShortcuts: ShortcutCatalog?
    /// Selection set by Rain, not by the person: it must not open anything.
    private var syncing = false
    /// The query the list shows; the field's action and its text-change both report a keystroke.
    private var shownQuery = ""
    /// The chosen result's row while searching.
    private var lastChoice: Int?
    private var contrastObserver: NSObjectProtocol?

    init(navigation: SettingsNavigation, isAvailable: @escaping (SettingsEntry) -> Bool,
         openResult: @escaping (SettingsSearchResult) -> Void) {
        self.navigation = navigation
        self.isAvailable = isAvailable
        self.openResult = openResult
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SettingsSidebarController is created in code") }

    var isSearching: Bool { !SettingsSearch.words(in: searchField.stringValue).isEmpty }

    var results: [SettingsSearchResult] {
        rows.compactMap { if case .result(let result) = $0 { result } else { nil } }
    }

    override func loadView() {
        let root = NSView()
        searchField.controlSize = .large
        searchField.placeholderString = "Search Settings"
        searchField.setAccessibilityLabel("Search Settings")
        searchField.setAccessibilityIdentifier("settings.search")
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("settings.sidebar"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked(_:))
        table.onReturn = { [weak self] in self?.openSelected() }
        table.setAccessibilityLabel("Settings pages")
        table.setAccessibilityIdentifier("settings.sidebar")
        scroll.documentView = table

        for view in [searchField, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            // Under the traffic lights on macOS 26's floating sidebar and on 15's full-height one.
            searchField.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 9),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.sideInset),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.sideInset),
            // The first page sits a group's gap under the field.
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: Self.groupGap - 0.5),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        showPages()
        // Increase Contrast swaps the neutral wash for the system's selection.
        contrastObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let selected = self.table.selectedRow
                self.table.reloadData()
                self.select(selected >= 0 ? selected : nil)
            }
        }
    }

    deinit {
        if let contrastObserver { NSWorkspace.shared.notificationCenter.removeObserver(contrastObserver) }
    }

    // MARK: Rows

    private func showPages() {
        rows = navigation.pages.map(Row.page)
        table.reloadData()
        syncSelection()
    }

    /// Selects the current page's row (pages) or keeps the chosen result (search).
    func syncSelection() {
        guard !isSearching else { return }
        guard let index = rows.firstIndex(of: .page(navigation.page)) else { return }
        select(index)
    }

    private func select(_ index: Int?) {
        syncing = true
        defer { syncing = false }
        if isSearching { lastChoice = index }
        if let index {
            table.selectRowIndexes([index], byExtendingSelection: false)
            table.scrollRowToVisible(index)
        } else {
            table.deselectAll(nil)
        }
    }

    // MARK: Search

    @objc private func searchChanged(_ sender: NSSearchField) {
        if sender.stringValue != shownQuery { updateSearch() }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSSearchField) === searchField, searchField.stringValue != shownQuery else { return }
        updateSearch()
    }

    /// Typing lists matching settings, then shortcuts; an empty field brings the pages back.
    func updateSearch() {
        shownQuery = searchField.stringValue
        guard isSearching else {
            searchShortcuts = nil
            if rows.contains(where: { if case .page = $0 { true } else { false } }) { return syncSelection() }
            return showPages()
        }
        if searchShortcuts == nil { searchShortcuts = ShortcutCatalog.forSettings(from: NSApp.mainMenu) }
        let found = SettingsSearch.results(
            for: searchField.stringValue,
            pages: Set(navigation.pages),
            isAvailable: isAvailable,
            shortcuts: searchShortcuts ?? ShortcutCatalog(sections: [])
        )
        rows = found.isEmpty ? [.empty] : found.map(Row.result)
        table.reloadData()
        // The first result is chosen, so ↩ opens the best match.
        select(found.isEmpty ? nil : 0)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === searchField else { return false }
        // During an input method's composition, its keys are its own.
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            guard isSearching else { return false }
            moveChoice(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            guard isSearching else { return false }
            moveChoice(by: -1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            guard isSearching else { return false }
            openSelected()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            guard !searchField.stringValue.isEmpty else { return false }
            clearSearch()
            return true
        default:
            return false
        }
    }

    func clearSearch() {
        searchField.stringValue = ""
        updateSearch()
    }

    private func moveChoice(by step: Int) {
        let count = results.count
        guard count > 0 else { return }
        let current = table.selectedRow
        let next = current < 0 ? (step > 0 ? 0 : count - 1) : min(max(current + step, 0), count - 1)
        select(next)
        let result = results[next]
        NSAccessibility.post(element: table, notification: .announcementRequested, userInfo: [
            .announcement: "\(result.title), \(result.detail)",
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }

    /// Opens the chosen result (↩ in the field or the list).
    func openSelected() {
        guard isSearching, table.selectedRow >= 0, table.selectedRow < rows.count,
              case .result(let result) = rows[table.selectedRow] else { return }
        openResult(result)
    }

    @objc private func clicked(_ sender: Any?) {
        let row = table.clickedRow
        guard row >= 0, row < rows.count, case .result(let result) = rows[row] else { return }
        openResult(result)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    /// Whether this row starts a group after the first, and so carries the group's gap.
    private func startsGroup(_ row: Int) -> Bool {
        guard row > 0, case .page(let page) = rows[row], case .page(let previous) = rows[row - 1] else { return false }
        return page.group != previous.group
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .page: startsGroup(row) ? Self.rowHeight + Self.groupGap : Self.rowHeight
        case .result(let result): result.detail == result.title ? Self.rowHeight : Self.resultHeight
        case .empty: Self.rowHeight
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        switch rows[row] {
        case .page, .result: true
        case .empty: false
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = SettingsSidebarRowView()
        view.gapAbove = startsGroup(row) ? Self.groupGap : 0
        return view
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        if case .page(let page) = rows[row] { return page.title }
        return nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .page(let page):
            return SettingsSidebarCell(icon: page, title: page.title, detail: nil, gapAbove: startsGroup(row) ? Self.groupGap : 0)
        case .result(let result):
            // A page's own entry ("Appearance") doesn't repeat its page name under it.
            let detail = result.detail == result.title ? nil : result.detail
            return SettingsSidebarCell(icon: result.page, title: result.title, detail: detail, gapAbove: 0)
        case .empty:
            let label = NSTextField(labelWithString: "No Results")
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize: ChromeTokens.Control.fontLabel)
            let cell = NSView()
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 18),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
    }

    /// A page chosen by click, arrow or type-select shows at once; a result opens only by
    /// click or ↩, so ↑ ↓ can look through them.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing else { return }
        if isSearching {
            // A click below the results keeps the choice, so ↩ still opens it.
            if table.selectedRow < 0, let chosen = lastChoice, chosen < rows.count { select(chosen) }
            else if table.selectedRow >= 0 { lastChoice = table.selectedRow }
            return
        }
        let row = table.selectedRow
        // A click below the pages or a ⌘-click clears the selection: the page stays, so does its row.
        guard row >= 0, row < rows.count, case .page(let page) = rows[row] else { return syncSelection() }
        if !navigation.show(page) { syncSelection() }
    }
}

/// Return opens the chosen result while the list has the keyboard.
final class SettingsSidebarTable: NSTableView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            onReturn?()
            return
        }
        super.keyDown(with: event)
    }
}

/// The selected row takes Rain's neutral wash at radius 9 (D5, `mac-controls` D2), never the
/// accent; under Increase Contrast, the system's selection.
final class SettingsSidebarRowView: NSTableRowView {
    private static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    /// The group's gap at the top of the row stays clear of the selection.
    var gapAbove: CGFloat = 0

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        Self.increaseContrast ? super.interiorBackgroundStyle : .normal
    }

    override func drawSelection(in dirtyRect: NSRect) {
        var rect = bounds
        if isFlipped { rect.origin.y += gapAbove }
        rect.size.height -= gapAbove
        // The search field's inset, so the selection lines up under it; it all but fills the row.
        rect = rect.insetBy(dx: SettingsSidebarController.sideInset, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: ChromeTokens.Control.radius, yRadius: ChromeTokens.Control.radius)
        if Self.increaseContrast {
            (isEmphasized ? NSColor.selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor).setFill()
        } else {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ChromeTokens.Control.wash(.pressed, dark: dark).setFill()
        }
        path.fill()
    }
}

/// A page's coloured icon and title, or a result's title with its page (and keys) under it.
/// A table cell view, so its labels follow the row's background style under Increase Contrast.
final class SettingsSidebarCell: NSTableCellView {
    private var detailLabel: NSTextField?

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { detailLabel?.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor }
    }

    init(icon page: SettingsPage, title: String, detail: String?, gapAbove: CGFloat) {
        super.init(frame: .zero)
        let tile = NSImageView(image: Self.icon(for: page))
        tile.setAccessibilityElement(false)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: ChromeTokens.Control.fontLabel)
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = label
        var views: [NSView] = [tile, label]
        if let detail {
            let line = NSTextField(labelWithString: detail)
            line.font = .systemFont(ofSize: ChromeTokens.Control.fontCaption)
            line.textColor = .secondaryLabelColor
            line.lineBreakMode = .byTruncatingTail
            line.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            views.append(line)
            detailLabel = line
        }
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // The row's content sits below the group's gap.
        let centre = NSLayoutGuide()
        addLayoutGuide(centre)
        var constraints = [
            centre.topAnchor.constraint(equalTo: topAnchor, constant: gapAbove),
            centre.bottomAnchor.constraint(equalTo: bottomAnchor),
            tile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            tile.centerYAnchor.constraint(equalTo: centre.centerYAnchor),
            tile.widthAnchor.constraint(equalToConstant: 20),
            tile.heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: 6.5),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ]
        if let detailLabel {
            constraints += [
                label.bottomAnchor.constraint(equalTo: centre.centerYAnchor, constant: 1),
                detailLabel.topAnchor.constraint(equalTo: centre.centerYAnchor, constant: 1),
                detailLabel.leadingAnchor.constraint(equalTo: label.leadingAnchor),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            ]
            setAccessibilityLabel("\(title), \(detail ?? "")")
        } else {
            constraints.append(label.centerYAnchor.constraint(equalTo: centre.centerYAnchor))
            setAccessibilityLabel(title)
        }
        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SettingsSidebarCell is created in code") }

    /// A system-coloured rounded square with a white symbol (D5), drawn per appearance.
    static func icon(for page: SettingsPage) -> NSImage {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            page.tint.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let symbol = NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let glyph = symbol.size
                symbol.draw(in: NSRect(x: rect.midX - glyph.width / 2, y: rect.midY - glyph.height / 2,
                                       width: glyph.width, height: glyph.height))
            }
            return true
        }
        image.accessibilityDescription = nil
        return image
    }
}
