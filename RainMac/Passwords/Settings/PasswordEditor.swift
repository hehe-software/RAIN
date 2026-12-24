// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Native sheets keep editable secrets out of SwiftUI view state and clear on dismissal.
@MainActor
final class PasswordEditor {
    private let alert = NSAlert()
    private let website = NSTextField(string: "")
    private let username = NSTextField(string: "")
    private let password = NSSecureTextField(string: "")

    init(login: LoginSummary?) {
        alert.messageText = login == nil ? "Add Password" : "Edit Password"
        alert.informativeText = login == nil ? "Enter the website and login details." : "Leave the password blank to keep it."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: login == nil ? "Add Password" : "Update Password")
        website.stringValue = login?.origin.description ?? ""
        website.isEditable = login == nil
        username.stringValue = login?.username ?? ""
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        for (label, field) in [("Website", website), ("Username", username), ("Password", password)] {
            stack.addArrangedSubview(NSTextField(labelWithString: label))
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(field)
        }
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: 160)
        alert.accessoryView = stack
    }

    func present(on window: NSWindow, completion: @escaping (String, String, String) -> Void) {
        alert.beginSheetModal(for: window) { [self] response in
            MainActor.assumeIsolated {
                defer { cancel() }
                if response == .alertSecondButtonReturn {
                    completion(website.stringValue, username.stringValue, password.stringValue)
                }
            }
        }
    }

    #if DEBUG
    var secureFieldForTesting: NSSecureTextField { password }
    #endif

    func cancel() {
        // Clear the live field editor too: setting stringValue alone leaves the
        // in-progress edit (and its undo history) alive until focus moves.
        for field in [website, username, password] {
            if let editor = field.currentEditor() {
                editor.string = ""
                editor.undoManager?.removeAllActions()
                field.abortEditing()
            }
            field.stringValue = ""
        }
    }
}
