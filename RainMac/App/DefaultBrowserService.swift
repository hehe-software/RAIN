// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Injected by Settings flows; only the Release implementation can change the system default.
@MainActor
struct DefaultBrowserService {
    var isDefault: () -> Bool
    var setDefault: (String) async throws -> Void

    /// Makes Rain the default for web links. The system changes http and https together once
    /// the user confirms the first request, and a second request then fails ("The file
    /// couldn't be opened") although Rain is the default. So https is asked only if it is still needed, and a failure
    /// counts only while Rain isn't the default.
    func makeDefault() async throws {
        for scheme in ["http", "https"] where !isDefault() {
            do {
                try await setDefault(scheme)
            } catch {
                if !isDefault() { throw error }
            }
        }
    }

    static var live: Self {
        Self(isDefault: {
            guard let ownIdentifier = Bundle.main.bundleIdentifier else { return false }
            return ["http", "https"].allSatisfy { scheme in
                guard let application = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "\(scheme)://example.com")!),
                      let identifier = Bundle(url: application)?.bundleIdentifier else { return false }
                return identifier == ownIdentifier
            }
        }, setDefault: { scheme in
            #if DEBUG
            throw CocoaError(.featureUnsupported)
            #else
            guard !ProcessInfo.processInfo.arguments.contains("-RainUITesting"),
                  !(Bundle.allFrameworks + Bundle.allBundles).contains(where: { $0.bundleIdentifier == "com.apple.dt.XCTest" }) else {
                throw CocoaError(.featureUnsupported)
            }
            try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: scheme)
            #endif
        })
    }
}
