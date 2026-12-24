// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Which space a window shows in the catalog.
/// Normal windows point at a persisted space (a named tab group or a profile's default
/// space) and are captured in the schema-2 session. Private windows each point at an
/// ephemeral space that lives only for that window and is never captured.
enum SpaceKey: Equatable, Hashable, Sendable {
    case persisted(Session2SpaceRef)
    case ephemeral(UUID)

    /// The owning profile of a persisted space. A private (ephemeral) space has none.
    var profileID: UUID? {
        switch self {
        case let .persisted(ref):
            return ref.profileID
        case .ephemeral:
            return nil
        }
    }

    var isPrivate: Bool {
        if case .ephemeral = self { return true }
        return false
    }

    /// A profile's ungrouped tabs. The header shows the profile, and the space cannot be renamed or deleted.
    var isDefaultSpace: Bool {
        if case .persisted(.default) = self { return true }
        return false
    }
}
