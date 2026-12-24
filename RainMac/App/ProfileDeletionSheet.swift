// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Small progress sheet shown while a profile deletion is in flight.
/// Mouse events stay with this window; nothing is set to ignore them.
@MainActor
enum ProfileDeletionSheet {
    static let identifier = NSUserInterfaceItemIdentifier("profileDeletion.sheet")

    static func present(on window: NSWindow) {
        if window.attachedSheet?.identifier == identifier { return }
        guard window.attachedSheet == nil else { return }
        window.beginSheet(makeSheet())
    }

    static func dismiss(from window: NSWindow) {
        guard let sheet = window.attachedSheet, sheet.identifier == identifier else { return }
        window.endSheet(sheet)
    }

    private static func makeSheet() -> NSWindow {
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 84),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.identifier = identifier
        sheet.title = "Deleting profile…"
        sheet.isReleasedWhenClosed = false
        guard let root = sheet.contentView else { return sheet }
        let label = NSTextField(labelWithString: "Deleting profile…")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.identifier = NSUserInterfaceItemIdentifier("profileDeletion.label")
        label.setAccessibilityLabel("Deleting profile…")
        label.translatesAutoresizingMaskIntoConstraints = false
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.identifier = NSUserInterfaceItemIdentifier("profileDeletion.progress")
        spinner.setAccessibilityLabel("Deleting profile…")
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimation(nil)
        root.addSubview(spinner)
        root.addSubview(label)
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            spinner.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
        ])
        return sheet
    }
}
