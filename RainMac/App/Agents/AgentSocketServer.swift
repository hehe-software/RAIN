// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Darwin
import Foundation

/// The agent bridge's listeners: one Unix socket per registration, in a folder of Rain's
/// container (mac-agent-bridge D1). Everything here runs on one serial queue; lines go to
/// the main actor whole. Never on the network.
final class AgentSocketServer: @unchecked Sendable {
    typealias ConnectionID = UInt64

    static let maximumLineBytes = 1 << 20
    static let maximumUnsentBytes = 16 << 20
    static let maximumConnections = 24
    /// Each Claude Code or Codex session keeps one connection open; a registration gets 8.
    static let maximumConnectionsPerRegistration = 8
    /// More lines than this in one second, or this many bytes without a line, drops the client.
    static let maximumLinesPerSecond = 50
    static let maximumBytesWithoutLine = 64 * 1024

    struct Events: Sendable {
        /// A connection arrived on `registration`'s socket; the peer was read before any byte.
        var connected: @MainActor @Sendable (ConnectionID, UUID, AgentPeer?) -> Void
        var line: @MainActor @Sendable (ConnectionID, Data) -> Void
        var closed: @MainActor @Sendable (ConnectionID) -> Void
    }

    private final class Listener {
        let fd: Int32
        let path: String
        let source: DispatchSourceRead
        init(fd: Int32, path: String, source: DispatchSourceRead) { self.fd = fd; self.path = path; self.source = source }
    }

    private final class Connection {
        let fd: Int32
        let registration: UUID
        let reader: DispatchSourceRead
        var writer: DispatchSourceWrite?
        var inbox = Data()
        var outbox = Data()
        var closing = false
        var windowStart = DispatchTime.now()
        var lastActivity = DispatchTime.now()
        var linesInWindow = 0
        var bytesWithoutLine = 0
        init(fd: Int32, registration: UUID, reader: DispatchSourceRead) {
            self.fd = fd
            self.registration = registration
            self.reader = reader
        }
    }

    private let queue = DispatchQueue(label: "rain.agent.io")
    private let events: Events
    private var listeners: [UUID: Listener] = [:]
    private var connections: [ConnectionID: Connection] = [:]
    private var nextID: ConnectionID = 1

    init(events: Events) {
        self.events = events
    }

    // MARK: Listening

    /// Binds `path` for `registration`. The folder must already be 0700 and Rain's own; a
    /// stale socket there is removed only if it is a socket.
    func listen(registration: UUID, path: String) throws {
        try queue.sync {
            if let existing = listeners[registration], existing.path == path { return }
            closeListener(registration)
            var addr = sockaddr_un()
            guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw AgentBridgeError.socketPathTooLong }
            var info = stat()
            if lstat(path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFSOCK else { throw AgentBridgeError.socket(EEXIST) }
                unlink(path)
            }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw AgentBridgeError.socket(errno) }
            addr.sun_family = sa_family_t(AF_UNIX)
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
                buffer.copyBytes(from: path.utf8)
            }
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 16) == 0 else {
                let failure = errno
                close(fd)
                unlink(path)
                throw AgentBridgeError.socket(failure)
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.accept(on: fd, registration: registration) }
            source.setCancelHandler { close(fd) }
            listeners[registration] = Listener(fd: fd, path: path, source: source)
            source.resume()
        }
    }

    /// Stops listening for `registration` and removes its socket file, so its command fails.
    func stopListening(_ registration: UUID) {
        queue.sync { closeListener(registration) }
    }

    func stopAll() {
        queue.sync {
            for id in Array(listeners.keys) { closeListener(id) }
            for id in Array(connections.keys) { drop(id, notify: false) }
        }
    }

    var listeningRegistrations: Set<UUID> { queue.sync { Set(listeners.keys) } }

    private func closeListener(_ registration: UUID) {
        guard let listener = listeners.removeValue(forKey: registration) else { return }
        listener.source.cancel()
        var info = stat()
        if lstat(listener.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK { unlink(listener.path) }
    }

    private func accept(on listenerFD: Int32, registration: UUID) {
        while true {
            let fd = Darwin.accept(listenerFD, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0, gid: gid_t = 0
            var sameRegistration = connections.filter { $0.value.registration == registration }
            if sameRegistration.count >= Self.maximumConnectionsPerRegistration,
               let idle = sameRegistration.min(by: { $0.value.lastActivity < $1.value.lastActivity }),
               DispatchTime.now().uptimeNanoseconds - idle.value.lastActivity.uptimeNanoseconds > 300_000_000_000 {
                // Full of connections: the one silent longest (over five minutes) makes room.
                drop(idle.key, notify: true)
                sameRegistration[idle.key] = nil
            }
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), connections.count < Self.maximumConnections,
                  sameRegistration.count < Self.maximumConnectionsPerRegistration else {
                close(fd)
                continue
            }
            var on: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            let peer = AgentIdentity.examine(socket: fd)
            let id = nextID
            nextID += 1
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let connection = Connection(fd: fd, registration: registration, reader: reader)
            connections[id] = connection
            reader.setEventHandler { [weak self] in self?.read(id) }
            reader.setCancelHandler { close(fd) }
            let events = events
            DispatchQueue.main.async { MainActor.assumeIsolated { events.connected(id, registration, peer) } }
            reader.resume()
        }
    }

    // MARK: Reading and writing

    /// One bounded read per event: the source fires again while data waits, so a client
    /// that never stops sending can't hold the queue, and Stop and the switch stay prompt.
    private func read(_ id: ConnectionID) {
        guard let connection = connections[id] else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = Darwin.read(connection.fd, &buffer, buffer.count)
        if count > 0 {
            connection.inbox.append(buffer, count: count)
            connection.bytesWithoutLine += count
            connection.lastActivity = .now()
            deliverLines(id, connection)
            return
        }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        drop(id, notify: true)
    }

    private func deliverLines(_ id: ConnectionID, _ connection: Connection) {
        while let newline = connection.inbox.firstIndex(of: 0x0A) {
            let line = connection.inbox[connection.inbox.startIndex..<newline]
            connection.inbox.removeSubrange(connection.inbox.startIndex...newline)
            guard line.count <= Self.maximumLineBytes else { drop(id, notify: true); return }
            let trimmed = Data(line.last == 0x0D ? line.dropLast() : line)
            guard !trimmed.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) else { continue }
            let now = DispatchTime.now()
            if now.uptimeNanoseconds - connection.windowStart.uptimeNanoseconds > 1_000_000_000 {
                connection.windowStart = now
                connection.linesInWindow = 0
            }
            connection.linesInWindow += 1
            connection.bytesWithoutLine = 0
            guard connection.linesInWindow <= Self.maximumLinesPerSecond else { drop(id, notify: true); return }
            let events = events
            DispatchQueue.main.async { MainActor.assumeIsolated { events.line(id, trimmed) } }
        }
        if connection.inbox.count > Self.maximumLineBytes || connection.bytesWithoutLine > Self.maximumBytesWithoutLine + Self.maximumLineBytes {
            drop(id, notify: true)
        }
    }

    /// Queues `line` (a newline is added) for `id`. Too much unsent data drops the connection.
    func send(_ line: Data, to id: ConnectionID) {
        queue.async { [self] in
            guard let connection = connections[id], !connection.closing else { return }
            connection.outbox.append(line)
            connection.outbox.append(0x0A)
            guard connection.outbox.count <= Self.maximumUnsentBytes else { drop(id, notify: true); return }
            flush(id, connection)
        }
    }

    private func flush(_ id: ConnectionID, _ connection: Connection) {
        while !connection.outbox.isEmpty {
            let written = connection.outbox.withUnsafeBytes { Darwin.write(connection.fd, $0.baseAddress, $0.count) }
            if written > 0 {
                connection.outbox.removeSubrange(connection.outbox.startIndex..<connection.outbox.startIndex + written)
                continue
            }
            if written < 0, errno == EAGAIN || errno == EINTR {
                if connection.writer == nil {
                    let writer = DispatchSource.makeWriteSource(fileDescriptor: connection.fd, queue: queue)
                    writer.setEventHandler { [weak self] in
                        guard let self, let connection = self.connections[id] else { return }
                        self.flush(id, connection)
                    }
                    connection.writer = writer
                    writer.resume()
                }
                return
            }
            drop(id, notify: true)
            return
        }
        connection.writer?.cancel()
        connection.writer = nil
        if connection.closing { drop(id, notify: false) }
    }

    /// Closes `id` once what was queued for it is written.
    func disconnect(_ id: ConnectionID) {
        queue.async { [self] in
            guard let connection = connections[id] else { return }
            connection.closing = true
            if connection.outbox.isEmpty { drop(id, notify: false) }
        }
    }

    /// Every drop is reported, after any line read before it.
    private func drop(_ id: ConnectionID, notify _: Bool) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.writer?.cancel()
        connection.reader.cancel()
        let events = events
        DispatchQueue.main.async { MainActor.assumeIsolated { events.closed(id) } }
    }
}

enum AgentBridgeError: Error, Equatable, LocalizedError {
    case socketPathTooLong
    case socket(Int32)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong: "The agent socket's path is too long for macOS."
        case let .socket(code): "Rain couldn't open the agent socket (\(String(cString: strerror(code))))."
        }
    }
}
