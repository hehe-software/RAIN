// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A session file the store, save pipeline, and lifecycle coordinator can persist.
/// `loaded(from:)` and `encodedData()` throw `SessionStoreError`. A load does not write.
protocol SessionDocument: Equatable, Sendable {
    static var maximumEncodedBytes: Int { get }

    /// Canonical bytes published to disk.
    func encodedData() throws -> Data

    /// Document restored from file bytes. Does not write.
    static func loaded(from data: Data) throws -> Self

    /// Maps this document's codec errors into the store's error family.
    static func storeError(_ error: Error) -> SessionStoreError
}

extension SessionSnapshot: SessionDocument {
    static func loaded(from data: Data) throws -> SessionSnapshot {
        try decoded(from: data)
    }

    static func storeError(_ error: Error) -> SessionStoreError {
        SessionStoreError.normalize(error)
    }
}
