// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// The Rain Passwords contract. The keychain store, the page integration, the
// importers and the credential provider extension all speak only these types.
//
// Rules every implementation keeps:
// - A password leaves the store only through `password(for:)`, and only after the
//   caller passed `LoginAuthenticator`. Lists and suggestions carry no secrets.
// - The origin of a page login comes from WebKit (`WKFrameInfo.securityOrigin`),
//   never from page-supplied data.
// - No password, and no username next to its site, is ever logged, persisted in
//   the session file, snapshotted, or sent anywhere but the keychain.
// - Store calls are async: keychain access can take milliseconds and must never
//   run on the main thread during an animation.

/// The scheme, host and port a login belongs to: WebKit's security origin.
struct LoginOrigin: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    let scheme: String
    let host: String
    /// Nil means the scheme's default port.
    let port: Int?

    init?(scheme: String, host: String, port: Int?) {
        let scheme = scheme.lowercased()
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard scheme == "https" || scheme == "http", !host.isEmpty, !host.contains(" ") else { return nil }
        self.scheme = scheme
        self.host = host
        let defaultPort = scheme == "https" ? 443 : 80
        self.port = (port == nil || port == 0 || port == defaultPort) ? nil : port
    }

    /// For importers and the Passwords pane. Pages use the frame's security origin instead.
    init?(url: URL) {
        guard let scheme = url.scheme, let host = url.host(percentEncoded: false) else { return nil }
        self.init(scheme: scheme, host: host, port: url.port)
    }

    /// Lenient parsing for imported rows: "example.com", "example.com:8443/login",
    /// "https://example.com/login", "http://x:8080". Text that names any other scheme
    /// ("mailto:", "android://", "ftp://", "app-id:") is rejected rather than guessed into
    /// a web origin, so an imported secret can never land on the wrong site.
    init?(imported text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if let colon = trimmed.firstIndex(of: ":") {
            let scheme = trimmed[..<colon]
            let rest = trimmed[trimmed.index(after: colon)...]
            // "host:8080" is a port, not a scheme.
            let isPort = rest.first?.isNumber == true
            let looksLikeScheme = !scheme.isEmpty && scheme.allSatisfy { $0.isLetter || $0.isNumber || "+-.".contains($0) }
                && scheme.first?.isLetter == true
            if looksLikeScheme && !isPort {
                let lowered = scheme.lowercased()
                guard lowered == "http" || lowered == "https", let url = URL(string: trimmed) else { return nil }
                self.init(url: url)
                return
            }
        }
        guard let url = URL(string: "https://" + trimmed) else { return nil }
        self.init(url: url)
    }

    var isSecure: Bool { scheme == "https" }

    /// "example.com" for "www.example.com", for display and grouping only.
    var displayHost: String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }

    /// A login saved for `self` may fill a frame whose origin is `frame` only when
    /// scheme, host and port match exactly. A secure login never fills an insecure page.
    func canFill(_ frame: LoginOrigin) -> Bool {
        self == frame
    }

    var description: String {
        port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }

    static func < (a: LoginOrigin, b: LoginOrigin) -> Bool {
        (a.displayHost, a.host, a.scheme, a.port ?? 0) < (b.displayHost, b.host, b.scheme, b.port ?? 0)
    }
}

/// An opaque, stable identifier for one saved login.
struct LoginID: Hashable, Codable, Sendable {
    let rawValue: String
}

/// What lists, suggestions and the identity store see. Never a password.
struct LoginSummary: Identifiable, Hashable, Sendable {
    let id: LoginID
    let origin: LoginOrigin
    let username: String
    let created: Date?
    let modified: Date?
}

/// A login to add or update. Matching is by origin and username.
struct NewLogin: Sendable {
    let origin: LoginOrigin
    let username: String
    let password: String
}

enum LoginSaveResult: Equatable, Sendable {
    case added(LoginID)
    case updated(LoginID)
    /// Same origin, username and password were already saved.
    case unchanged(LoginID)
}

enum CredentialStoreError: Error, Equatable {
    /// The keychain refused the operation (the status is safe to show; it holds no secret).
    case keychain(OSStatus)
    case notFound
    case invalid
}

/// The single source of saved logins.
@MainActor
protocol CredentialStore: AnyObject {
    /// Logins whose origin equals `origin`, sorted by username.
    func logins(for origin: LoginOrigin) async throws -> [LoginSummary]
    /// Every login, sorted by site then username.
    func allLogins() async throws -> [LoginSummary]
    /// The secret. Callers must have authenticated the device owner first.
    func password(for id: LoginID) async throws -> String
    /// Adds, or updates the password of the login with the same origin and username.
    @discardableResult
    func save(_ login: NewLogin) async throws -> LoginSaveResult
    /// Changes the username and/or password of a saved login.
    func update(_ id: LoginID, username: String?, password: String?) async throws
    func delete(_ id: LoginID) async throws
    /// Whether saved items sync through iCloud Keychain. `.unknown` until the store has
    /// observed an item or attempted a write.
    var synchronization: CredentialSynchronization { get }
    /// True when a login with the same origin, username and password is already saved.
    /// The comparison happens inside the store; the secret never leaves it, so callers
    /// need no authentication (used to skip pointless save prompts and to count imports).
    func containsIdentical(_ login: NewLogin) async throws -> Bool
}

enum CredentialSynchronization: Equatable, Sendable {
    case unknown
    case iCloud
    case thisMacOnly
}

extension Notification.Name {
    /// Posted on the main queue after any change to saved logins. No payload.
    static let rainCredentialStoreDidChange = Notification.Name("hehe.software.rain.mac.credentialStoreDidChange")
}

/// Sites the user chose never to save a password for.
@MainActor
protocol NeverSaveList: AnyObject {
    func contains(_ origin: LoginOrigin) -> Bool
    func add(_ origin: LoginOrigin)
    func remove(_ origin: LoginOrigin)
    var origins: [LoginOrigin] { get }
}

/// Device-owner authentication (Touch ID or the login password) before a fill or a reveal.
@MainActor
protocol LoginAuthenticator: AnyObject {
    /// `reason` is shown by the system prompt, for example "fill your password for example.com".
    func authenticate(reason: String) async -> Bool
}

/// The store tests and previews use. Never touches the keychain.
@MainActor
final class InMemoryCredentialStore: CredentialStore {
    private struct Entry {
        var summary: LoginSummary
        var password: String
    }

    private var entries: [LoginID: Entry] = [:]
    private var nextID = 0
    var synchronization: CredentialSynchronization = .iCloud

    init() {}

    func logins(for origin: LoginOrigin) async throws -> [LoginSummary] {
        entries.values.map(\.summary).filter { $0.origin == origin }.sorted { $0.username < $1.username }
    }

    func allLogins() async throws -> [LoginSummary] {
        entries.values.map(\.summary).sorted { ($0.origin, $0.username) < ($1.origin, $1.username) }
    }

    func password(for id: LoginID) async throws -> String {
        guard let entry = entries[id] else { throw CredentialStoreError.notFound }
        return entry.password
    }

    func containsIdentical(_ login: NewLogin) async throws -> Bool {
        entries.values.contains {
            $0.summary.origin == login.origin && $0.summary.username == login.username && $0.password == login.password
        }
    }

    @discardableResult
    func save(_ login: NewLogin) async throws -> LoginSaveResult {
        guard !login.password.isEmpty else { throw CredentialStoreError.invalid }
        let now = Date()
        if let existing = entries.first(where: { $0.value.summary.origin == login.origin && $0.value.summary.username == login.username }) {
            if existing.value.password == login.password { return .unchanged(existing.key) }
            entries[existing.key]?.password = login.password
            entries[existing.key]?.summary = LoginSummary(id: existing.key, origin: login.origin, username: login.username,
                                                          created: existing.value.summary.created, modified: now)
            changed()
            return .updated(existing.key)
        }
        nextID += 1
        let id = LoginID(rawValue: "memory-\(nextID)")
        entries[id] = Entry(summary: LoginSummary(id: id, origin: login.origin, username: login.username, created: now, modified: now),
                            password: login.password)
        changed()
        return .added(id)
    }

    func update(_ id: LoginID, username: String?, password: String?) async throws {
        guard var entry = entries[id] else { throw CredentialStoreError.notFound }
        if let password {
            guard !password.isEmpty else { throw CredentialStoreError.invalid }
            entry.password = password
        }
        entry.summary = LoginSummary(id: id, origin: entry.summary.origin, username: username ?? entry.summary.username,
                                     created: entry.summary.created, modified: Date())
        entries[id] = entry
        changed()
    }

    func delete(_ id: LoginID) async throws {
        guard entries.removeValue(forKey: id) != nil else { throw CredentialStoreError.notFound }
        changed()
    }

    private func changed() {
        NotificationCenter.default.post(name: .rainCredentialStoreDidChange, object: self)
    }
}

#if DEBUG
/// Tests choose whether the device owner "passes".
@MainActor
final class StubLoginAuthenticator: LoginAuthenticator {
    var result: Bool
    private(set) var reasons: [String] = []

    init(result: Bool) { self.result = result }

    func authenticate(reason: String) async -> Bool {
        reasons.append(reason)
        return result
    }
}
#endif
