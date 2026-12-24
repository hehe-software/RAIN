// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public enum SiteDarkModeChoice: String, Sendable { case `default`, on, off }

public protocol SiteDarkModeStore: AnyObject {
    func choice(host: String, profileID: UUID) -> SiteDarkModeChoice
    func setChoice(_ choice: SiteDarkModeChoice, host: String, profileID: UUID)
    func hasOn(profileID: UUID) -> Bool
}

public final class MemorySiteDarkModeStore: SiteDarkModeStore, @unchecked Sendable {
    public init() {}
    private let lock = NSLock()
    private var rows: [UUID: [String: SiteDarkModeChoice]] = [:]
    public func choice(host: String, profileID: UUID) -> SiteDarkModeChoice {
        lock.lock(); defer { lock.unlock() }
        return rows[profileID]?[host] ?? .default
    }
    public func setChoice(_ choice: SiteDarkModeChoice, host: String, profileID: UUID) {
        lock.lock(); defer { lock.unlock() }
        rows[profileID, default: [:]][host] = choice == .default ? nil : choice
    }
    public func hasOn(profileID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return rows[profileID]?.values.contains(.on) == true
    }
}

