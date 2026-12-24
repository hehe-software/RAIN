// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Right-aligned 13 pt label for the profile editor and the color sheet.
enum SpaceFormLabel {
    static func make(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.alignment = .right
        return label
    }
}

/// Small sheet for changing a space or profile's symbol and color.
/// Rename stays on the sidebar header. New Space is an inline sidebar page.
@MainActor
final class SpaceAppearanceWindowController: NSWindowController {
    var onApply: ((String, String) -> Void)?
    var onCancel: (() -> Void)?
    private let picker: SpaceMarkPicker

    init(symbol: String, colorName: String) {
        picker = SpaceMarkPicker(symbol: symbol, colorName: colorName)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Color and Symbol"
        super.init(window: window)
        let root = NSView()
        root.setAccessibilityIdentifier("spaceAppearanceSheet")
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.identifier = NSUserInterfaceItemIdentifier("spaceAppearance.cancel")
        cancel.setAccessibilityLabel("Cancel")
        let apply = NSButton(title: "OK", target: self, action: #selector(apply(_:)))
        apply.keyEquivalent = "\r"
        apply.identifier = NSUserInterfaceItemIdentifier("spaceAppearance.ok")
        apply.setAccessibilityLabel("OK")
        let buttons = NSStackView(views: [cancel, apply])
        buttons.orientation = .horizontal
        buttons.spacing = ChromeTokens.space8
        // The same 80 pt right-aligned label grid as the profile editor (spec 3.15),
        // not the picker's stacked labels.
        let gridRows: [[NSView]] = [
            [SpaceFormLabel.make("Color"), picker.colorControl],
            [SpaceFormLabel.make("Symbol"), picker.symbolControl],
        ]
        let grid = NSGridView(views: gridRows)
        grid.column(at: 0).width = ChromeTokens.formLabelColumn
        grid.column(at: 0).xPlacement = .trailing
        for row in 0..<gridRows.count {
            // The swatch and symbol rows are tall; filling the row centers the label text.
            grid.cell(atColumnIndex: 0, rowIndex: row).rowAlignment = .none
            grid.cell(atColumnIndex: 1, rowIndex: row).rowAlignment = .none
        }
        grid.columnSpacing = ChromeTokens.space8
        grid.rowSpacing = ChromeTokens.space8
        let column = NSStackView(views: [grid, buttons])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 12
        column.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            column.topAnchor.constraint(equalTo: root.topAnchor),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            buttons.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -ChromeTokens.space20),
        ])
        window.contentView = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SpaceAppearanceWindowController is created in code")
    }

    func beginSheet(on parent: NSWindow) {
        guard let window else { return }
        parent.beginSheet(window)
    }

    func endSheet() {
        guard let window, let parent = window.sheetParent else { return }
        parent.endSheet(window)
    }

    @objc private func cancel(_ sender: Any?) { onCancel?() }

    @objc private func apply(_ sender: Any?) { onApply?(picker.symbol, picker.colorName) }
}
