// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import SQLite3

/// A browser database, read from Rain's own copy. The copy is opened read-write so SQLite
/// can recover a write-ahead log copied beside it, and then locked down: queries only, no
/// trusted schema, checked cells, a length cap per value. Only fixed `SELECT`s run.
public final class ImportSQLite {
    private var handle: OpaquePointer?
    private let name: String

    /// Copies `relativePath` and its `-wal` and `-journal` (when present) out of `folder`,
    /// then opens the copy.
    public convenience init(copying relativePath: String, from folder: ImportFolder, maxBytes: Int) throws {
        let base = "db-\(UUID().uuidString)"
        let copy = try folder.copy(relativePath, maxBytes: maxBytes, as: base)
        for suffix in ["-wal", "-journal"] where folder.contains(relativePath + suffix) {
            try folder.copy(relativePath + suffix, maxBytes: maxBytes, as: base + suffix)
        }
        try self.init(path: copy.path, name: relativePath.split(separator: "/").last.map(String.init) ?? relativePath)
    }

    public init(path: String, name: String) throws {
        self.name = name
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_PRIVATECACHE
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw BrowserFolderError.unreadableDatabase(name: name)
        }
        handle = db
        // `sqlite3_db_config` is variadic, so Swift can't call it; the pragmas cover the same:
        // no functions or views from the file's schema, checked pages, and reads only.
        sqlite3_exec(db, "PRAGMA trusted_schema = OFF; PRAGMA cell_size_check = ON", nil, nil, nil)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1 << 20)
        // Recover the copied log into the copy, then allow nothing but reads.
        guard sqlite3_exec(db, "PRAGMA schema_version", nil, nil, nil) == SQLITE_OK else {
            throw BrowserFolderError.unreadableDatabase(name: name)
        }
        sqlite3_exec(db, "PRAGMA query_only = 1", nil, nil, nil)
    }

    deinit { sqlite3_close(handle) }

    /// Whether a table exists, so readers can cope with older and newer schemas.
    public func hasTable(_ table: String) -> Bool {
        var found = false
        try? rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [table]) { _ in found = true; return false }
        return found
    }

    /// Runs `sql` with text bindings and calls `row` for each result until it returns false.
    public func rows(_ sql: String, _ bindings: [String] = [], _ row: (Row) throws -> Bool) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw BrowserFolderError.unreadableDatabase(name: name)
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw BrowserFolderError.unreadableDatabase(name: name) }
            guard try row(Row(statement: statement)) else { return }
        }
    }

    public struct Row {
        fileprivate let statement: OpaquePointer

        public func text(_ column: Int32) -> String? {
            guard sqlite3_column_type(statement, column) != SQLITE_NULL, let bytes = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: bytes)
        }

        public func int64(_ column: Int32) -> Int64 {
            sqlite3_column_int64(statement, column)
        }
    }
}
