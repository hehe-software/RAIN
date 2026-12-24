// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Why a browser's folder couldn't be read. Never carries file contents.
public enum BrowserFolderError: Error, Sendable, Equatable {
    /// The chosen folder isn't the browser's: its marker file is missing.
    case wrongFolder
    /// `name` is the file's last path component.
    case missingFile(name: String)
    case fileTooLarge(name: String, limit: Int)
    case unreadableFile(name: String)
    case unreadableDatabase(name: String)
    case cancelled
}

extension BrowserFolderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .wrongFolder: "This isn't the browser's folder."
        case .missingFile(let name): "\(name) isn't in the folder."
        case .fileTooLarge(let name, let limit): "\(name) is larger than \(limit / (1 << 20)) MB."
        case .unreadableFile(let name): "\(name) couldn't be read."
        case .unreadableDatabase(let name): "The database \(name) couldn't be read."
        case .cancelled: "The import was cancelled."
        }
    }
}
