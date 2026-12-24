// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Space > Profiles…. Personal cannot be deleted. Delete confirms with each space's tab count.
@MainActor
final class ProfilesWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSUserInterfaceValidations {
    var onCreate: ((String, String, String) -> Void)?
    var onRename: ((UUID, String) -> Void)?
    var onAppearance: ((UUID, String, String) -> Void)?
    var onDelete: ((UUID) -> Void)?
    /// Lines naming the profile's spaces and how many tabs each one has.
    var deletionSummary: ((UUID) -> String)?

    private var profiles: [BrowserProfile]
    private let table = ProfilesTableView()
    private let renameButton = NSButton()
    private let appearanceButton = NSButton()
    private let deleteButton = NSButton()
    private let progress = NSProgressIndicator()
    private var deletionRunning = false
    private var editor: ProfileEditorWindowController?

    init(profiles: [BrowserProfile]) {
        self.profiles = profiles
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Profiles"
        window.minSize = NSSize(width: 420, height: 280)
        super.init(window: window)
        window.contentView = build()
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ProfilesWindowController is created in code")
    }

    func replace(_ profiles: [BrowserProfile]) {
        let selected = selectedID
        self.profiles = profiles
        reload()
        if let selected, let row = profiles.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    private var selectedID: UUID? {
        let row = table.selectedRow
        guard profiles.indices.contains(row) else { return nil }
        return profiles[row].id
    }

    private func build() -> NSView {
        let root = NSView()
        root.setAccessibilityIdentifier("profilesWindow")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.title = "Name"
        column.width = 280
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = ChromeTokens.profileRow
        table.dataSource = self
        table.delegate = self
        table.allowsEmptySelection = false
        table.identifier = NSUserInterfaceItemIdentifier("profiles.table")
        table.setAccessibilityLabel("Profiles")
        table.target = self
        table.action = #selector(selectionChanged(_:))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // No in-content title: the title bar already says "Profiles" (spec 3.15).
        let create = button("Create", #selector(create(_:)), "profiles.create", "Create Profile")
        configure(renameButton, title: "Rename", action: #selector(rename(_:)), identifier: "profiles.rename", label: "Rename Profile")
        configure(appearanceButton, title: "Symbol and Color", action: #selector(appearance(_:)), identifier: "profiles.appearance", label: "Symbol and Color")
        configure(deleteButton, title: "Delete", action: #selector(delete(_:)), identifier: "profiles.delete", label: "Delete Profile")
        let buttons = NSStackView(views: [create, renameButton, appearanceButton, deleteButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.isHidden = true
        progress.identifier = NSUserInterfaceItemIdentifier("profiles.progress")
        progress.setAccessibilityLabel("Deleting Profile")
        progress.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        root.addSubview(buttons)
        root.addSubview(progress)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            progress.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            progress.leadingAnchor.constraint(equalTo: buttons.trailingAnchor, constant: 8),
            progress.widthAnchor.constraint(equalToConstant: 16),
            progress.heightAnchor.constraint(equalToConstant: 16),
        ])
        return root
    }

    /// Disables Delete and shows the spinner for the one deletion in flight.
    /// A progress sheet covers this window as well as the key browser window.
    func setDeletionRunning(_ running: Bool) {
        if deletionRunning != running, let root = progress.superview {
            Motion.crossFadeContents(of: root, duration: Motion.crossFades(root) ? Motion.reduced : Motion.crossFade)
        }
        deletionRunning = running
        if running {
            progress.isHidden = false
            progress.startAnimation(nil)
            if let window {
                ProfileDeletionSheet.present(on: window)
            }
        } else {
            progress.stopAnimation(nil)
            progress.isHidden = true
            if let window {
                ProfileDeletionSheet.dismiss(from: window)
            }
        }
        updateButtons()
    }

    private func button(_ title: String, _ action: Selector, _ identifier: String, _ label: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.setAccessibilityLabel(label)
        button.toolTip = label
        return button
    }

    private func configure(_ button: NSButton, title: String, action: Selector, identifier: String, label: String) {
        button.title = title
        button.target = self
        button.action = action
        button.bezelStyle = .rounded
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    private func reload() {
        table.reloadData()
        if table.selectedRow < 0, !profiles.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        updateButtons()
    }

    private func updateButtons() {
        let hasRow = selectedID != nil
        renameButton.isEnabled = hasRow
        appearanceButton.isEnabled = hasRow
        deleteButton.isEnabled = hasRow && selectedID != BrowserProfile.personalID && !deletionRunning
    }

    func numberOfRows(in tableView: NSTableView) -> Int { profiles.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let profile = profiles[row]
        let cell = tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("profileCell"), owner: self) as? NSTableCellView
            ?? NSTableCellView()
        cell.identifier = NSUserInterfaceItemIdentifier("profileCell")
        if cell.textField == nil {
            let field = NSTextField(labelWithString: "")
            field.font = .systemFont(ofSize: 13)
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: ChromeTokens.textX),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        if cell.imageView == nil {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: ChromeTokens.gutter),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: ChromeTokens.iconColumn),
                image.heightAnchor.constraint(equalToConstant: ChromeTokens.iconColumn),
            ])
        }
        cell.textField?.stringValue = profile.name
        cell.imageView?.image = SidebarSymbol.image(profile.symbol, pointSize: 13, description: profile.name)
        cell.imageView?.contentTintColor = SpaceTint.color(named: profile.color)
        cell.setAccessibilityLabel("\(profile.name), \(SpacePalette.title(forColor: profile.color))")
        cell.identifier = NSUserInterfaceItemIdentifier("profile.\(profile.id.uuidString)")
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
    }

    @objc private func selectionChanged(_ sender: Any?) { updateButtons() }

    @objc private func create(_ sender: Any?) {
        presentEditor(.create)
    }

    @objc private func rename(_ sender: Any?) {
        guard let profile = selectedProfile() else { return }
        presentEditor(.rename(profile))
    }

    @objc private func appearance(_ sender: Any?) {
        guard let profile = selectedProfile() else { return }
        presentEditor(.appearance(profile))
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(delete(_:)) && deleteButton.isEnabled && window?.attachedSheet == nil
    }

    @objc private func delete(_ sender: Any?) {
        guard !deletionRunning, let profile = selectedProfile(), profile.id != BrowserProfile.personalID, let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(profile.name)”?"
        let summary = deletionSummary?(profile.id) ?? ""
        alert.informativeText = summary.isEmpty
            ? "Its sessions and their tabs will close."
            : summary
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.onDelete?(profile.id)
        }
    }

    private func selectedProfile() -> BrowserProfile? {
        let row = table.selectedRow
        guard profiles.indices.contains(row) else { return nil }
        return profiles[row]
    }

    private func presentEditor(_ mode: ProfileEditorWindowController.Mode) {
        guard let window else { return }
        let editor = ProfileEditorWindowController(mode: mode)
        editor.onCancel = { [weak self] in
            self?.editor?.endSheet()
            self?.editor = nil
        }
        editor.onSave = { [weak self] name, symbol, color in
            guard let self else { return }
            self.editor?.endSheet()
            self.editor = nil
            switch mode {
            case .create:
                self.onCreate?(name, symbol, color)
            case let .rename(profile):
                self.onRename?(profile.id, name)
            case let .appearance(profile):
                self.onAppearance?(profile.id, symbol, color)
            }
        }
        self.editor = editor
        editor.beginSheet(on: window)
    }
}

/// Create, rename, or recolor a profile. Native fields so keyboard and VoiceOver work.
@MainActor
final class ProfileEditorWindowController: NSWindowController, NSTextFieldDelegate {
    enum Mode {
        case create
        case rename(BrowserProfile)
        case appearance(BrowserProfile)

        /// True when the sheet edits the profile's name.
        var isNaming: Bool {
            switch self {
            case .create, .rename:
                return true
            case .appearance:
                return false
            }
        }
    }

    var onSave: ((String, String, String) -> Void)?
    var onCancel: (() -> Void)?

    private let mode: Mode
    private let nameField = NSTextField()
    private let picker: SpaceMarkPicker

    init(mode: Mode) {
        self.mode = mode
        let symbol: String
        let color: String
        let name: String
        switch mode {
        case .create:
            symbol = SpacePalette.defaultSymbol
            color = SpacePalette.defaultColor
            name = ""
        case let .rename(profile), let .appearance(profile):
            symbol = profile.symbol
            color = profile.color
            name = profile.name
        }
        picker = SpaceMarkPicker(symbol: symbol, colorName: color)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: modeHeight(mode)),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        switch mode {
        case .create: window.title = "New Profile"
        case .rename: window.title = "Rename Profile"
        case .appearance: window.title = "Symbol and Color"
        }
        super.init(window: window)
        nameField.stringValue = name
        nameField.delegate = self
        nameField.identifier = NSUserInterfaceItemIdentifier("profileEditor.name")
        nameField.setAccessibilityLabel("Profile name")
        window.contentView = build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ProfileEditorWindowController is created in code")
    }

    func beginSheet(on parent: NSWindow) {
        guard let window else { return }
        parent.beginSheet(window)
    }

    func endSheet() {
        guard let window, let parent = window.sheetParent else { return }
        parent.endSheet(window)
    }

    private func build() -> NSView {
        let root = NSView()
        root.setAccessibilityIdentifier("profileEditor")
        let pickerRows: [[NSView]] = [
            [SpaceFormLabel.make("Color"), picker.colorControl],
            [SpaceFormLabel.make("Symbol"), picker.symbolControl],
        ]
        let gridRows: [[NSView]]
        switch mode {
        case .appearance:
            gridRows = pickerRows
        case .rename:
            gridRows = [[SpaceFormLabel.make("Name"), nameField]]
        case .create:
            gridRows = [[SpaceFormLabel.make("Name"), nameField]] + pickerRows
        }
        let grid = NSGridView(views: gridRows)
        grid.column(at: 0).width = ChromeTokens.formLabelColumn
        grid.column(at: 0).xPlacement = .trailing
        if !mode.isNaming {
            // The swatch and symbol rows are tall; filling the row centers the label text.
            for row in 0..<gridRows.count {
                grid.cell(atColumnIndex: 0, rowIndex: row).rowAlignment = .none
                grid.cell(atColumnIndex: 1, rowIndex: row).rowAlignment = .none
            }
        } else if gridRows.count > 1 {
            // The remaining rows are the picker's controls; the same fill keeps their
            // labels centered.
            for row in 1..<gridRows.count {
                grid.cell(atColumnIndex: 0, rowIndex: row).rowAlignment = .none
                grid.cell(atColumnIndex: 1, rowIndex: row).rowAlignment = .none
            }
        }
        grid.columnSpacing = ChromeTokens.space8
        grid.rowSpacing = ChromeTokens.space8
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.identifier = NSUserInterfaceItemIdentifier("profileEditor.grid")
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.identifier = NSUserInterfaceItemIdentifier("profileEditor.cancel")
        cancel.setAccessibilityLabel("Cancel")
        let save = NSButton(title: "OK", target: self, action: #selector(save(_:)))
        save.keyEquivalent = "\r"
        save.identifier = NSUserInterfaceItemIdentifier("profileEditor.ok")
        save.setAccessibilityLabel("OK")
        let buttons = NSStackView(views: [cancel, save])
        buttons.orientation = .horizontal
        buttons.spacing = ChromeTokens.space8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(grid)
        root.addSubview(buttons)
        var constraints = [
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: ChromeTokens.space20),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -ChromeTokens.space20),
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: ChromeTokens.space16),
            buttons.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: ChromeTokens.space16),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -ChromeTokens.space20),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -ChromeTokens.space16),
        ]
        if mode.isNaming {
            constraints.append(nameField.widthAnchor.constraint(equalToConstant: 220))
        }
        NSLayoutConstraint.activate(constraints)
        return root
    }

    @objc private func cancel(_ sender: Any?) { onCancel?() }

    @objc private func save(_ sender: Any?) {
        onSave?(nameField.stringValue, picker.symbol, picker.colorName)
    }
}

private func modeHeight(_ mode: ProfileEditorWindowController.Mode) -> CGFloat {
    switch mode {
    case .rename: return 120
    case .appearance: return 210
    case .create: return 250
    }
}




private final class ProfilesTableView: NSTableView {
    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 51 || event.keyCode == 117),
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            NSApp.sendAction(#selector(NSText.delete(_:)), to: nil, from: self)
            return
        }
        super.keyDown(with: event)
    }
}
