// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AuthenticationServices
import Combine

@MainActor
final class PasswordManagerStatus: ObservableObject {
    static let shared = PasswordManagerStatus()
    /// Bundle presence gates all identity-store access in the unprovisioned app.
    var isInstalled: Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("RainCredentialProvider.appex").path)
    }
    @Published private(set) var isEnabled: Bool?

    var description: String {
        guard isInstalled else { return "Unavailable" }
        guard let isEnabled else { return "Checking…" }
        return isEnabled ? "On" : "Off"
    }

    var explanation: String {
        guard isInstalled else {
            return "AutoFill in other apps isn't available in this version of Rain. Passwords still work inside Rain."
        }
        if isEnabled == true {
            return "Rain can fill passwords in other apps. Passwords also work inside Rain."
        }
        return "Turn on Rain in System Settings to fill passwords in other apps. Passwords still work inside Rain."
    }

    func openSystemSettings() {
        // Public Settings URL; fall back to the application if routing fails.
        let url = URL(string: "x-apple.systempreferences:com.apple.Passwords-Settings.extension")!
        if !NSWorkspace.shared.open(url),
           let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(app)
        }
    }

    @discardableResult
    func refresh() async -> Bool {
        guard isInstalled else { isEnabled = false; return false }
        let state = await ASCredentialIdentityStore.shared.state()
        let becameEnabled = isEnabled != true && state.isEnabled
        isEnabled = state.isEnabled
        return becameEnabled
    }
}
