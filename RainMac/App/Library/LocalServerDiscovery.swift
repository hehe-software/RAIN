// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Darwin
import Foundation

/// A web server answering on this Mac's loopback.
struct LocalServer: Equatable, Sendable {
    let port: Int
    let status: Int
    let title: String?
    let framework: String?
    /// Known from History as `https`: the probe speaks plain HTTP and can't read it.
    var secure = false
    /// The icon the page declares (`apple-touch-icon` first), relative to the root.
    var iconPath: String? = nil

    var address: String { "localhost:\(port)" }
    var url: URL { URL(string: "\(secure ? "https" : "http")://localhost:\(port)/")! }
    var iconURL: URL? { iconPath.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL } }
    /// A page someone would open, not just an endpoint answering an error.
    var isPage: Bool { status < 400 || title != nil }
}

/// What each loopback port answered, shared by the toolbar's monitor and every Library
/// window: a server is asked for `/` once while its port stays open, whoever looks.
/// Which ports a window lists stays its own (History ports never cross profiles).
@MainActor
enum LocalServerFindings {
    static var known: [Int: LocalServerDiscovery.Finding] = [:]

    /// Records a scan of `ports`: their findings, and that the rest of them closed.
    static func record(_ found: [Int: LocalServerDiscovery.Finding], scanned ports: some Sequence<Int>) {
        for port in ports { known[port] = found[port] }
    }
}

/// Finds web servers on this Mac with outgoing loopback connections only. The sandbox
/// can't list other processes' sockets, so a port counts when it accepts a TCP connection
/// on 127.0.0.1 or ::1 and answers one `GET /` over HTTP. Nothing is stored.
enum LocalServerDiscovery {
    /// Where dev servers listen: the registered range below the ephemeral ports'
    /// usual start, plus common higher dev ports.
    static let defaultPorts: [Int] = Array(1024...9999) + [10000, 11434, 15672, 19000, 19001, 19002, 19006]

    /// What an open port turned out to be. `silent` counts unanswered requests: a dev
    /// server compiling its first page may take longer than one probe.
    enum Finding: Equatable, Sendable {
        case server(LocalServer)
        case notHTTP
        case silent(Int)
    }
    /// Unanswered requests before a port counts as not HTTP.
    static let silentLimit = 3

    /// Sweeps `ports` and asks only newly open ones for `/`: a dev server logs each request,
    /// so a port already answered in `known` is just checked for still accepting. The result
    /// holds every open port and drops closed ones.
    static func scan(ports: [Int], known: [Int: Finding]) async -> [Int: Finding] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let open = openPorts(ports)
                var result: [Int: Finding] = [:]
                var fresh: [(port: Int, family: Int32, attempts: Int)] = []
                for entry in open {
                    switch known[entry.port] {
                    case .server, .notHTTP: result[entry.port] = known[entry.port]
                    case .silent(let attempts): fresh.append((entry.port, entry.family, attempts))
                    case nil: fresh.append((entry.port, entry.family, 0))
                    }
                }
                let answers = Results(count: fresh.count)
                DispatchQueue.concurrentPerform(iterations: fresh.count) { index in
                    answers.set(index, probe(port: fresh[index].port, family: fresh[index].family))
                }
                for (index, answer) in answers.values.enumerated() {
                    let attempts = fresh[index].attempts + 1
                    result[fresh[index].port] = answer ?? (attempts >= silentLimit ? .notHTTP : .silent(attempts))
                }
                continuation.resume(returning: result)
            }
        }
    }

    static func discover(ports: [Int]) async -> [LocalServer] {
        await scan(ports: ports, known: [:]).values.compactMap {
            if case .server(let server) = $0 { return server }
            return nil
        }.sorted { $0.port < $1.port }
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Finding?]
        init(count: Int) { stored = Array(repeating: nil, count: count) }
        func set(_ index: Int, _ value: Finding?) { lock.withLock { stored[index] = value } }
        var values: [Finding?] { lock.withLock { stored } }
    }

    // MARK: Connect sweep

    /// Ports that accept a connection, with the address family that accepted. Non-blocking
    /// connects in small batches: a closed loopback port refuses at once.
    static func openPorts(_ ports: [Int]) -> [(port: Int, family: Int32)] {
        var open: [Int: Int32] = [:]
        let wanted = Array(Set(ports.filter { (1...65535).contains($0) })).sorted()
        for family in [AF_INET, AF_INET6] {
            let candidates = wanted.filter { open[$0] == nil }
            for start in stride(from: 0, to: candidates.count, by: 64) {
                var pending: [(fd: Int32, port: Int)] = []
                for port in candidates[start..<min(start + 64, candidates.count)] {
                    let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
                    guard fd >= 0 else { continue }
                    configure(fd)
                    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                    if connectLoopback(fd, family: family, port: port) == 0 {
                        open[port] = family
                        close(fd)
                    } else if errno == EINPROGRESS {
                        pending.append((fd, port))
                    } else {
                        close(fd)
                    }
                }
                let deadline = Date().addingTimeInterval(0.25)
                while !pending.isEmpty, Date() < deadline {
                    var fds = pending.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
                    let wait = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
                    let ready = poll(&fds, nfds_t(fds.count), wait)
                    if ready < 0, errno == EINTR { continue }
                    guard ready > 0 else { break }
                    var still: [(fd: Int32, port: Int)] = []
                    for (index, entry) in pending.enumerated() {
                        guard fds[index].revents != 0 else { still.append(entry); continue }
                        var error: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(entry.fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 {
                            open[entry.port] = family
                        }
                        close(entry.fd)
                    }
                    pending = still
                }
                pending.forEach { close($0.fd) }
            }
        }
        return open.sorted { $0.key < $1.key }.map { (port: $0.key, family: $0.value) }
    }

    private static func configure(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func connectLoopback(_ fd: Int32, family: Int32, port: Int) -> Int32 {
        if family == AF_INET6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(port).bigEndian
            address.sin6_addr = in6addr_loopback
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    // MARK: HTTP probe

    /// One `GET /` without cookies. Reads until the title, the end of the response,
    /// 256 KB or `timeout`, whichever comes first. Nil when nothing came back in time;
    /// a connection closed without a byte is not HTTP.
    static func probe(port: Int, family: Int32, timeout: TimeInterval = 1.5) -> Finding? {
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        configure(fd)
        var limit = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        // A bounded connect: non-blocking, then back to blocking reads with timeouts.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        if connectLoopback(fd, family: family, port: port) != 0 {
            guard errno == EINPROGRESS else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard poll(&descriptor, 1, 300) > 0, getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0
            else { return nil }
        }
        _ = fcntl(fd, F_SETFL, flags)
        let request = Array("GET / HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Rain\r\nAccept: text/html,*/*;q=0.8\r\nConnection: close\r\n\r\n".utf8)
        var sent = 0
        while sent < request.count {
            let count = request[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return nil }
            sent += count
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var closed = false
        let deadline = Date().addingTimeInterval(timeout)
        while data.count < 262_144, Date() < deadline {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                if LocalServerResponse.isEnough(data) { break }
            } else if count < 0, errno == EAGAIN || errno == EINTR {
                continue
            } else {
                closed = true
                break
            }
        }
        if data.isEmpty { return closed ? .notHTTP : nil }
        return LocalServerResponse.parse(data, port: port).map { .server($0) } ?? .notHTTP
    }
}

/// Reads a dev server's answer: status, title and the framework its markup or headers name.
enum LocalServerResponse {
    private static let headerEnd = Data("\r\n\r\n".utf8)

    /// The probe can stop once the title has arrived or the declared body is complete.
    static func isEnough(_ data: Data) -> Bool {
        guard let end = data.range(of: headerEnd) else { return false }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
        if let line = head.split(separator: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
           let length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
           data.count - end.upperBound >= length { return true }
        let body = String(decoding: data[end.upperBound...], as: UTF8.self).lowercased()
        return body.contains("</title>") || body.contains("</head>")
    }

    static func parse(_ data: Data, port: Int) -> LocalServer? {
        let end = data.range(of: headerEnd)
        let head = String(decoding: data[..<(end?.lowerBound ?? data.endIndex)], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, statusLine.hasPrefix("HTTP/"),
              let status = statusLine.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let server = headers["server"] ?? ""
        // The macOS AirPlay receiver answers HTTP on 5000 and 7000.
        if server.lowercased().hasPrefix("airtunes") { return nil }
        let body = end.map { String(decoding: data[$0.upperBound...], as: UTF8.self) } ?? ""
        return LocalServer(port: port, status: status, title: title(in: body),
                           framework: framework(headers: headers, body: body), iconPath: iconPath(in: body))
    }

    /// The best icon a page's `<link>` tags declare: a touch icon, else the largest `icon`.
    static func iconPath(in body: String) -> String? {
        var best: (score: Int, href: String)?
        var search = body.startIndex..<body.endIndex
        while let open = body.range(of: "<link", options: .caseInsensitive, range: search),
              let close = body.range(of: ">", range: open.upperBound..<body.endIndex) {
            search = close.upperBound..<body.endIndex
            let tag = String(body[open.upperBound..<close.lowerBound])
            guard let rel = attribute("rel", in: tag)?.lowercased(), rel.contains("icon"),
                  let href = attribute("href", in: tag), !href.isEmpty, !href.hasPrefix("data:") else { continue }
            let size = attribute("sizes", in: tag).flatMap { Int($0.split(separator: "x").first ?? "") } ?? 0
            let score = (rel.contains("apple-touch-icon") ? 10_000 : 0) + size + (href.lowercased().hasSuffix(".svg") ? 64 : 0)
            if best.map({ score > $0.score }) ?? true { best = (score, href) }
        }
        return best?.href
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let start = tag.range(of: name + "=", options: .caseInsensitive) else { return nil }
        let rest = tag[start.upperBound...]
        guard let quote = rest.first, quote == "\"" || quote == "'" else {
            return rest.split(whereSeparator: { $0 == " " || $0 == "/" }).first.map(String.init)
        }
        let value = rest.dropFirst()
        return value.firstIndex(of: quote).map { String(value[..<$0]) }
    }

    static func title(in body: String) -> String? {
        guard let open = body.range(of: "<title", options: .caseInsensitive),
              let close = body.range(of: ">", range: open.upperBound..<body.endIndex),
              let finish = body.range(of: "</title>", options: .caseInsensitive, range: close.upperBound..<body.endIndex)
        else { return nil }
        var text = String(body[close.upperBound..<finish.lowerBound])
        for (entity, character) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
                                    ("&#x27;", "'"), ("&apos;", "'"), ("&nbsp;", " "), ("&middot;", "·"), ("&mdash;", "—"), ("&ndash;", "–")] {
            text = text.replacingOccurrences(of: entity, with: character, options: .caseInsensitive)
        }
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? nil : String(words.prefix(120))
    }

    static func framework(headers: [String: String], body: String) -> String? {
        let html = body.lowercased()
        let powered = (headers["x-powered-by"] ?? "").lowercased()
        let server = headers["server"] ?? ""
        if powered.contains("next.js") || html.contains("/_next/") { return "Next.js" }
        if html.contains("/@vite/client") { return "Vite" }
        if html.contains("/_nuxt/") || html.contains("__nuxt") { return "Nuxt" }
        if html.contains("__sveltekit") || html.contains("data-sveltekit") { return "SvelteKit" }
        if html.contains("__reactroutercontext") { return "React Router" }
        if html.contains("__remixcontext") { return "Remix" }
        if let generator = generator(in: body) { return generator }
        if html.contains("ng-version=") { return "Angular" }
        if html.contains("storybook") { return "Storybook" }
        if html.contains("webpack-dev-server") { return "webpack" }
        if html.hasPrefix("ollama is running") { return "Ollama" }
        let product = server.split(separator: "/").first.map(String.init) ?? ""
        switch product.lowercased() {
        case "wsgiserver": return "Django"
        case "werkzeug": return "Flask"
        case "uvicorn": return "Uvicorn"
        case "kestrel": return ".NET"
        case "puma", "webrick": return "Rails"
        case "tornadoserver": return "Tornado"
        case "simplehttp": return "Python"
        default: break
        }
        if powered.hasPrefix("express") { return "Express" }
        if powered.hasPrefix("php") { return "PHP" }
        let name = product.trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.count > 24 ? nil : name
    }

    /// `<meta name="generator" content="Astro v4.2">` names Astro, Hugo, Docusaurus, VitePress and others.
    private static func generator(in body: String) -> String? {
        guard let meta = body.range(of: "name=\"generator\"", options: .caseInsensitive) else { return nil }
        let tagStart = body[..<meta.lowerBound].range(of: "<", options: .backwards)?.lowerBound ?? meta.lowerBound
        guard let tagEnd = body.range(of: ">", range: meta.upperBound..<body.endIndex) else { return nil }
        let tag = body[tagStart..<tagEnd.lowerBound]
        guard let content = tag.range(of: "content=\"", options: .caseInsensitive),
              let quote = tag.range(of: "\"", range: content.upperBound..<tag.endIndex) else { return nil }
        let value = tag[content.upperBound..<quote.lowerBound]
        guard let first = value.split(separator: " ").first, first.count <= 24 else { return nil }
        return String(first)
    }
}
