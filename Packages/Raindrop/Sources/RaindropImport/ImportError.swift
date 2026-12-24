// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public enum ImportError: Error, Sendable, Equatable {
    case unreadableFile
    case corruptArchive
    case tooManyEntries(limit: Int)
    case entryTooLarge(limit: Int)
    case uncompressedTooLarge(limit: Int)
    case tooManyHistoryItems(limit: Int)
    /// `fileName` is the zip entry's last path component, not its contents.
    case invalidHistory(fileName: String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "The file couldn't be read."
        case .corruptArchive:
            return "The archive is damaged or isn't a ZIP file."
        case .tooManyEntries(let limit):
            return "The archive contains more than \(limit) entries."
        case .entryTooLarge(let limit):
            return "An archive entry is larger than \(limit) bytes."
        case .uncompressedTooLarge(let limit):
            return "The archive's uncompressed contents are larger than \(limit) bytes."
        case .tooManyHistoryItems(let limit):
            return "The history contains more than \(limit) items."
        case .invalidHistory(let fileName):
            return "The history file \(fileName) couldn't be read."
        }
    }
}

extension ImportError: LocalizedError {}

extension ImportError: CustomStringConvertible {
    public var description: String { errorDescription ?? "" }
}
