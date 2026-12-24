// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Per-window sidebar width. The suite is injected so a test host never writes
/// the user's defaults. Keys are the window id, which the session file keeps.
struct SidebarWidthStore {
    static let suiteName = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").sidebar"

    /// Also holds the sessions' identities (`SessionIdentityStore`): the same app suite, and
    /// in tests the same isolated domain.
    let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The app's suite. Not `UserDefaults.standard` in production, and in the
    /// XCTest host the isolated per-run domain so tests never write the user's widths.
    static let app: SidebarWidthStore = {
        #if DEBUG
        if TestHostIsolation.isXCTestHost {
            return SidebarWidthStore(defaults: TestHostIsolation.defaults)
        }
        #endif
        let suite = UserDefaults(suiteName: suiteName)
            ?? UserDefaults(suiteName: "\(suiteName).fallback")
        return SidebarWidthStore(defaults: suite ?? UserDefaults(suiteName: suiteName)!)
    }()

    static func key(for windowID: UUID) -> String {
        "sidebar.width.\(windowID.uuidString)"
    }

    func policy(for windowID: UUID) -> SidebarWidthPolicy {
        guard let data = defaults.data(forKey: Self.key(for: windowID)),
              let record = try? JSONDecoder().decode(Record.self, from: data) else {
            return SidebarWidthPolicy()
        }
        return SidebarWidthPolicy(expandedWidth: record.expanded, isCollapsed: record.collapsed)
    }

    func save(_ policy: SidebarWidthPolicy, for windowID: UUID) {
        let record = Record(expanded: policy.expandedWidth, collapsed: policy.isCollapsed)
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: Self.key(for: windowID))
    }

    func isCompact(for windowID: UUID) -> Bool {
        defaults.bool(forKey: "sidebar.compact.\(windowID.uuidString)")
    }

    func saveCompact(_ compact: Bool, for windowID: UUID) {
        defaults.set(compact, forKey: "sidebar.compact.\(windowID.uuidString)")
    }

    private struct Record: Codable {
        var expanded: Double
        var collapsed: Bool
    }
}
