// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Read-only snapshot of profiles, tab groups, and space appearance.
/// The library controller refills it after a profile or space write. This value does not write.
struct LibrarySpaceCatalog: SpaceLibraryCatalog {
    private let profileList: [BrowserProfile]
    private let groupsByProfile: [UUID: [BrowserTabGroup]]
    private let appearances: [UUID: SpaceAppearance]

    init(profiles: [BrowserProfile], groups: [BrowserTabGroup], appearances: [SpaceAppearance]) {
        var ordered = profiles
        if let personal = ordered.firstIndex(where: { $0.id == BrowserProfile.personalID }), personal != 0 {
            ordered.insert(ordered.remove(at: personal), at: 0)
        }
        self.profileList = ordered
        var grouped: [UUID: [BrowserTabGroup]] = [:]
        for group in groups {
            grouped[group.profileID, default: []].append(group)
        }
        self.groupsByProfile = grouped
        var looks: [UUID: SpaceAppearance] = [:]
        for appearance in appearances {
            looks[appearance.groupID] = appearance
        }
        self.appearances = looks
    }

    static let personalOnly = LibrarySpaceCatalog(
        profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
        groups: [],
        appearances: []
    )

    static func load(from store: BrowserLibraryStore) async throws -> LibrarySpaceCatalog {
        let profiles = try await store.profiles()
        var groups: [BrowserTabGroup] = []
        groups.reserveCapacity(profiles.count)
        for profile in profiles {
            let rows = try await store.tabGroups(profileID: profile.id)
            groups.append(contentsOf: rows)
        }
        var appearances: [SpaceAppearance] = []
        for group in groups {
            if let appearance = try await store.spaceAppearance(groupID: group.id) {
                appearances.append(appearance)
            }
        }
        return LibrarySpaceCatalog(profiles: profiles, groups: groups, appearances: appearances)
    }

    func profiles() -> [BrowserProfile] { profileList }

    func tabGroups(profileID: UUID) -> [BrowserTabGroup] { groupsByProfile[profileID] ?? [] }

    func spaceAppearance(groupID: UUID) -> SpaceAppearance? { appearances[groupID] }
}
