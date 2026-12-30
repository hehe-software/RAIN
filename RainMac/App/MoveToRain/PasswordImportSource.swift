// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

enum PasswordImportSource: String, CaseIterable {
    case apple = "Apple Passwords and Safari"
    case chrome = "Chrome", edge = "Edge", brave = "Brave", arc = "Arc", opera = "Opera", vivaldi = "Vivaldi"
    case firefox = "Firefox", onePassword = "1Password", bitwarden = "Bitwarden", dashlane = "Dashlane", lastPass = "LastPass", proton = "Proton Pass"
    case other = "Another app"

    static let systemTransferInstruction = "In Passwords, choose File ▸ Export All Items to App…, then choose Rain."
    static var supportsTransferOS: Bool { ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)) }

    @MainActor
    var instructions: String {
        let steps: String
        switch self {
        case .apple:
            steps = "In Passwords, choose File ▸ Export All Passwords to File…, then Export Passwords and Save.\nOr in Safari, choose File ▸ Export Browsing Data to File… and choose the ZIP here."
        case .chrome:
            steps = "Settings ▸ Passwords and autofill ▸ Google Password Manager ▸ Settings ▸ Export passwords ▸ Download file."
        case .edge:
            steps = "In Edge, choose Settings and more (…) ▸ Passwords ▸ More (…) ▸ Export passwords ▸ Export. In the newer Settings layout: Passwords and autofill ▸ Password Manager ▸ Settings ▸ Export passwords."
        case .brave:
            // https://support.brave.com/hc/en-us/articles/360018185951
            steps = "In Brave, open Password Manager ▸ Settings ▸ Export Passwords ▸ Download file."
        case .arc:
            steps = "In Arc, choose Arc ▸ Settings ▸ Profiles ▸ your profile ▸ Passwords. In the password manager, choose Settings ▸ Export passwords ▸ Download file."
        case .opera:
            steps = "In Opera, choose Opera ▸ Settings ▸ Advanced ▸ Privacy & security ▸ Autofill: Passwords ▸ Settings ▸ Export passwords ▸ Download file."
        case .vivaldi:
            // https://help.vivaldi.com/desktop/privacy/password-management/
            steps = "In Vivaldi, choose File ▸ Export ▸ Export Passwords."
        case .firefox:
            steps = "In Firefox, open Settings ▸ Passwords ▸ ⋯ ▸ Export Passwords."
        case .onePassword:
            // https://support.1password.com/export/
            steps = "In 1Password, choose File ▸ Export ▸ your account. Enter your password, choose CSV, then Export Data."
        case .bitwarden:
            steps = "In Bitwarden, choose File ▸ Export. Choose File Format .csv ▸ Export vault, then enter your master password."
        case .dashlane:
            // https://support.dashlane.com/hc/en-us/articles/32905278138002
            steps = "In the Dashlane web app, choose Vault ▸ Settings ▸ Export data ▸ Export to CSV. Open the ZIP and choose only credentials.csv here."
        case .lastPass:
            steps = "In the LastPass browser extension, choose Account ▸ Fix a problem yourself ▸ Export vault items ▸ Export data for use anywhere. Enter your master password and choose Continue. In Safari, use Save Page As… for the CSV tab."
        case .proton:
            // https://proton.me/support/pass-export
            steps = "In the Proton Pass web app, open Settings ▸ Export. Choose CSV and export."
        case .other:
            steps = "In your password app, export your passwords as a CSV file. Rain reads files with web address, username and password columns, such as those from NordPass, RoboForm and KeePassXC."
        }
        var result = steps
        if Self.supportsTransferOS && PasswordManagerStatus.shared.isEnabled == true && PasswordManagerStatus.shared.isInstalled {
            if self == .apple { result = Self.systemTransferInstruction + "\n\nOr export a file:\n" + steps }
        }
        return result
    }
}
