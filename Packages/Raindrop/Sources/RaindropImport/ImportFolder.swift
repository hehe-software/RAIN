// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Darwin
import Foundation

/// A browser's folder that the user chose, read defensively. A file is opened without
/// following links, must be a regular file that is still inside the folder, and must fit
/// its size cap. It is copied into a private scratch folder, and readers work only on the
/// copies, so nothing is ever written into the other browser's folder (SQLite would write a
/// `-shm` there).
public struct ImportFolder: Sendable {
    public let root: URL
    public let scratch: URL
    private let realRoot: String

    /// `scratch` is created (mode 0700) when missing. The caller removes it when done.
    public init(root: URL, scratch: URL) throws {
        self.root = root.standardizedFileURL
        self.scratch = scratch
        guard let real = Self.realPath(self.root.path) else { throw BrowserFolderError.wrongFolder }
        realRoot = real.hasSuffix("/") ? real : real + "/"
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Whether a regular file exists at `relativePath` inside the folder.
    public func contains(_ relativePath: String) -> Bool {
        guard let path = checkedPath(relativePath) else { return false }
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// The names directly inside `relativePath` (a folder), without following links.
    public func entries(in relativePath: String) -> [String] {
        guard let path = checkedPath(relativePath, allowRoot: true) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }

    /// Reads a file into memory, refusing anything larger than `maxBytes`.
    public func read(_ relativePath: String, maxBytes: Int) throws -> Data {
        let fd = try open(relativePath, maxBytes: maxBytes)
        defer { close(fd) }
        return try Self.readAll(fd, maxBytes: maxBytes, name: Self.name(relativePath))
    }

    /// Copies a file into the scratch folder and returns the copy. Used for databases, which
    /// must be opened from a copy.
    @discardableResult
    public func copy(_ relativePath: String, maxBytes: Int, as name: String) throws -> URL {
        let fd = try open(relativePath, maxBytes: maxBytes)
        defer { close(fd) }
        let destination = scratch.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        let out = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard out >= 0 else { throw BrowserFolderError.unreadableFile(name: Self.name(relativePath)) }
        defer { close(out) }
        guard fcopyfile(fd, out, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw BrowserFolderError.unreadableFile(name: Self.name(relativePath))
        }
        // The cap was checked before the copy; a file that grew while copying is refused too.
        var copied = stat()
        guard fstat(out, &copied) == 0, copied.st_size <= off_t(maxBytes) else {
            try? FileManager.default.removeItem(at: destination)
            throw BrowserFolderError.fileTooLarge(name: Self.name(relativePath), limit: maxBytes)
        }
        return destination
    }

    // MARK: - Checks

    private func open(_ relativePath: String, maxBytes: Int) throws -> Int32 {
        let name = Self.name(relativePath)
        guard let path = checkedPath(relativePath) else { throw BrowserFolderError.missingFile(name: name) }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BrowserFolderError.missingFile(name: name) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw BrowserFolderError.missingFile(name: name)
        }
        guard info.st_size <= off_t(maxBytes) else {
            close(fd)
            throw BrowserFolderError.fileTooLarge(name: name, limit: maxBytes)
        }
        // The file the descriptor names must still be inside the folder (no link swapped in
        // between the check and the open).
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else {
            close(fd)
            throw BrowserFolderError.unreadableFile(name: name)
        }
        let opened = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard (Self.realPath(opened) ?? opened).hasPrefix(realRoot) else {
            close(fd)
            throw BrowserFolderError.unreadableFile(name: name)
        }
        return fd
    }

    /// The absolute path for a relative one, refusing `..`, absolute paths and empty parts.
    private func checkedPath(_ relativePath: String, allowRoot: Bool = false) -> String? {
        if relativePath.isEmpty { return allowRoot ? root.path : nil }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.hasPrefix("/"), parts.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }) else { return nil }
        return root.appendingPathComponent(relativePath).path
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func name(_ relativePath: String) -> String {
        relativePath.split(separator: "/").last.map(String.init) ?? relativePath
    }

    private static func readAll(_ fd: Int32, maxBytes: Int, name: String) throws -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 { throw BrowserFolderError.unreadableFile(name: name) }
            if count == 0 { return data }
            data.append(contentsOf: chunk[0..<count])
            if data.count > maxBytes { throw BrowserFolderError.fileTooLarge(name: name, limit: maxBytes) }
        }
    }
}
