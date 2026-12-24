// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AuthenticationServices

@MainActor
final class PasswordSystemIntegration {
    static let shared = PasswordSystemIntegration()
    private var identitySync: CredentialIdentitySync?
    private var exchangeImporter: AnyObject?
    private var receiving = false
    private var activities: [NSUserActivity] = []
    private let present: @MainActor (String) async -> Void
    private var providerAvailable: @MainActor () -> Bool = { PasswordManagerStatus.shared.isInstalled }

    init(importer: AnyObject? = nil,
         present: @escaping @MainActor (String) async -> Void = PasswordSystemIntegration.showSummary) {
        exchangeImporter = importer
        self.present = present
    }

    #if DEBUG
    convenience init(providerAvailable: @escaping @MainActor () -> Bool,
                     importer: AnyObject,
                     present: @escaping @MainActor (String) async -> Void) {
        self.init(importer: importer, present: present)
        self.providerAvailable = providerAvailable
    }
    #endif

    func start() {
        guard !TestHostIsolation.isUITestLaunch, providerAvailable() else { return }
        if identitySync == nil { identitySync = CredentialIdentitySync(store: RainPasswords.store) }
    }

    @available(macOS 26, *)
    func receive(_ activity: NSUserActivity) {
        guard providerAvailable() else { return }
        activities.append(activity)
        guard !receiving else { return }
        receiving = true
        let importer: CredentialExchangeImporter
        if let existing = exchangeImporter as? CredentialExchangeImporter {
            importer = existing
        } else {
            importer = CredentialExchangeImporter(source: ASCredentialImportManager(), store: RainPasswords.store)
            exchangeImporter = importer
        }
        Task {
            defer { receiving = false }
            while !activities.isEmpty {
                let activity = activities.removeFirst()
                let message: String
                do {
                    guard let result = try await importer.handle(activity) else { continue }
                    message = result.message
                } catch is CancellationError {
                    message = "Password transfer was cancelled. No passwords were imported."
                } catch {
                    // Only pre-write failures throw. Mid-write failures return counts.
                    message = "Password transfer could not be completed. No passwords were imported. Please try again."
                }
                // Keep the FIFO occupied until its result sheet is dismissed.
                await present(message)
            }
        }
    }

    static func showSummary(_ message: String) async {
        let alert = NSAlert()
        alert.messageText = "Move passwords to Rain"
        alert.informativeText = message
        if let window = NSApp.keyWindow ?? NSApp.mainWindow { _ = await alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

}

extension AppDelegate {
    // AppKit invokes this on initial activation as well as later activations. Keep
    // package-owned startup wiring here; do not initialize real services in tests.
    func applicationWillBecomeActive(_ notification: Notification) {
        guard !TestHostIsolation.isXCTestHost, !TestHostIsolation.isUITestLaunch else { return }
        PasswordSystemIntegration.shared.start()
    }
}
