// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Security

@MainActor
final class KeychainCredentialStore: CredentialStore {
    private let worker: CredentialKeychainWorker
    private(set) var synchronization: CredentialSynchronization = .unknown

    /// Local fallback items are never silently migrated. Every new add retries sync.
    /// Tests must use synchronizable: false and a dedicated label prefix.
    init(synchronizable: Bool = true, labelPrefix: String = "Rain — ") {
        worker = CredentialKeychainWorker(synchronizable: synchronizable, labelPrefix: labelPrefix)
    }

    func allLogins() async throws -> [LoginSummary] {
        let (items, state) = try await worker.perform { worker in
            let items = try worker.summaries()
            return (items, worker.observedSynchronization)
        }
        if state != .unknown { synchronization = state }
        return items
    }

    func logins(for origin: LoginOrigin) async throws -> [LoginSummary] {
        try await allLogins().filter { $0.origin == origin }.sorted { $0.username < $1.username }
    }

    func password(for id: LoginID) async throws -> String {
        try await worker.perform { worker in
            var query = try worker.attributeQuery(id)
            query[kSecReturnData] = true
            var result: CFTypeRef?
            try worker.check(SecItemCopyMatching(query as CFDictionary, &result))
            guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
                throw CredentialStoreError.invalid
            }
            return password
        }
    }

    func containsIdentical(_ login: NewLogin) async throws -> Bool {
        try await worker.perform { worker in
            var query = try worker.attributeQuery(worker.id(origin: login.origin, username: login.username))
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitAll
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return false }
            try worker.check(status)
            guard let secrets = result as? [Data] else { throw CredentialStoreError.invalid }
            return secrets.contains(Data(login.password.utf8))
        }
    }

    func save(_ login: NewLogin) async throws -> LoginSaveResult {
        guard !login.password.isEmpty else { throw CredentialStoreError.invalid }
        let (result, state) = try await worker.perform { worker -> (LoginSaveResult, CredentialSynchronization) in
            let id = try worker.id(origin: login.origin, username: login.username)
            var item = try worker.attributeQuery(id)
            // Match both storage classes before adding; a local item must not be duplicated in iCloud.
            if let existing = try worker.attributes(for: id) {
                try worker.check(SecItemUpdate(item as CFDictionary,
                                              [kSecValueData: Data(login.password.utf8)] as CFDictionary))
                return (.updated(id), worker.synchronization(of: existing))
            }
            item[kSecAttrLabel] = worker.labelPrefix + login.origin.host
            item[kSecValueData] = Data(login.password.utf8)
            item[kSecAttrSynchronizable] = worker.synchronizable
            var status = SecItemAdd(item as CFDictionary, nil)
            var synced = worker.synchronizable
            if synced && CredentialKeychainWorker.localFallbackStatuses.contains(status) {
                item[kSecAttrSynchronizable] = false
                status = SecItemAdd(item as CFDictionary, nil)
                synced = false
            }
            try worker.check(status)
            return (.added(id), synced ? .iCloud : .thisMacOnly)
        }
        synchronization = state
        changed()
        return result
    }

    /// The shared contract returns Void. Concrete callers can retain the replacement ID
    /// here; contract callers must refresh and reselect by origin + new username.
    /// Renaming changes the primary attributes, therefore it always changes the ID.
    @discardableResult
    func updateReturningID(_ id: LoginID, username: String?, password: String?) async throws -> LoginID {
        if let password, password.isEmpty { throw CredentialStoreError.invalid }
        let (newID, state) = try await worker.perform { worker in
            guard let existing = try worker.attributes(for: id) else { throw CredentialStoreError.notFound }
            let identity = try worker.identity(id)
            let newID = try worker.id(origin: identity.origin, username: username ?? identity.username)
            if newID != id, try worker.attributes(for: newID) != nil { throw CredentialStoreError.invalid }
            var attributes: [CFString: Any] = [:]
            if let username { attributes[kSecAttrAccount] = username }
            if let password { attributes[kSecValueData] = Data(password.utf8) }
            if !attributes.isEmpty {
                try worker.check(SecItemUpdate(try worker.attributeQuery(id) as CFDictionary, attributes as CFDictionary))
            }
            return (newID, worker.synchronization(of: existing))
        }
        synchronization = state
        changed()
        return newID
    }

    func update(_ id: LoginID, username: String?, password: String?) async throws {
        try await updateReturningID(id, username: username, password: password)
    }

    func delete(_ id: LoginID) async throws {
        synchronization = try await worker.perform { worker in
            guard let existing = try worker.attributes(for: id) else { throw CredentialStoreError.notFound }
            try worker.check(SecItemDelete(try worker.attributeQuery(id) as CFDictionary))
            return worker.synchronization(of: existing)
        }
        changed()
    }

    private func changed() {
        NotificationCenter.default.post(name: .rainCredentialStoreDidChange, object: nil)
    }
}

/// All Security calls, including entitlement inspection and secret comparisons,
/// are serialized off the UI thread.
private final class CredentialKeychainWorker: @unchecked Sendable {
    let synchronizable: Bool
    let labelPrefix: String
    private(set) var observedSynchronization: CredentialSynchronization = .unknown
    private static let queue = DispatchQueue(label: "rain.passwords.keychain", qos: .utility)

    // The brief permits missing entitlement as evidence for a local retry. Apple:
    // https://developer.apple.com/documentation/security/errsecmissingentitlement
    // No other documented sync-unsupported status applies to these Internet passwords.
    // Interaction, availability and service errors do not establish sync policy.
    static let localFallbackStatuses: Set<OSStatus> = [errSecMissingEntitlement]

    init(synchronizable: Bool, labelPrefix: String) {
        self.synchronizable = synchronizable
        self.labelPrefix = labelPrefix
    }

    func perform<T>(_ operation: @escaping (CredentialKeychainWorker) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                do { continuation.resume(returning: try operation(self)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// The daily group, Rain Dev's own in Rain Dev (mac-agent-bridge D37), or nothing.
    private var accessGroup: String? { KeychainAccessGroup.forPasswords(KeychainAccessGroup.signed()) }

    var baseQuery: [CFString: Any] {
        get throws {
            guard let accessGroup else { throw CredentialStoreError.keychain(errSecMissingEntitlement) }
            var query: [CFString: Any] = [kSecClass: kSecClassInternetPassword,
                                        kSecUseDataProtectionKeychain: true,
                                        kSecAttrSynchronizable: kSecAttrSynchronizableAny,
                                        kSecAttrAccessGroup: accessGroup]
            if labelPrefix != "Rain — " { query[kSecAttrSecurityDomain] = labelPrefix }
            return query
        }
    }

    // Canonical JSON string tuple: protocol, server, port (empty = default), account.
    // Array order and string encoding are stable; JSON escaping makes it unambiguous.
    func id(origin: LoginOrigin, username: String) throws -> LoginID {
        let tuple = [origin.scheme, origin.host, origin.port.map(String.init) ?? "", username]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return LoginID(rawValue: try encoder.encode(tuple).base64EncodedString())
    }

    func identity(_ id: LoginID) throws -> (origin: LoginOrigin, username: String) {
        guard let data = Data(base64Encoded: id.rawValue),
              let tuple = try? JSONDecoder().decode([String].self, from: data), tuple.count == 4,
              let origin = LoginOrigin(scheme: tuple[0], host: tuple[1], port: Int(tuple[2])),
              try self.id(origin: origin, username: tuple[3]) == id else { throw CredentialStoreError.invalid }
        return (origin, tuple[3])
    }

    func attributeQuery(_ id: LoginID) throws -> [CFString: Any] {
        let identity = try identity(id)
        var query = try baseQuery
        query[kSecAttrProtocol] = identity.origin.isSecure ? kSecAttrProtocolHTTPS : kSecAttrProtocolHTTP
        query[kSecAttrServer] = identity.origin.host
        // Security represents an absent port as zero. Including it prevents a
        // default-port lookup from matching the same host/account on a custom port.
        query[kSecAttrPort] = identity.origin.port ?? 0
        query[kSecAttrAccount] = identity.username
        return query
    }

    func attributes(for id: LoginID) throws -> [CFString: Any]? {
        var query = try attributeQuery(id)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let attributes = result as? [CFString: Any] else { throw CredentialStoreError.invalid }
        return attributes
    }

    func synchronization(of attributes: [CFString: Any]) -> CredentialSynchronization {
        (attributes[kSecAttrSynchronizable] as? Bool) == true ? .iCloud : .thisMacOnly
    }

    func summaries() throws -> [LoginSummary] {
        var query = try baseQuery
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            observedSynchronization = .unknown
            return []
        }
        try check(status)
        let items = (result as? [[CFString: Any]] ?? []).filter {
            ($0[kSecAttrLabel] as? String)?.hasPrefix(labelPrefix) == true
        }
        observedSynchronization = items.isEmpty ? .unknown :
            (items.allSatisfy { synchronization(of: $0) == .iCloud } ? .iCloud : .thisMacOnly)
        return try items.compactMap { attributes in
            guard let host = attributes[kSecAttrServer] as? String,
                  let username = attributes[kSecAttrAccount] as? String,
                  let proto = attributes[kSecAttrProtocol] as? String,
                  proto == (kSecAttrProtocolHTTPS as String) || proto == (kSecAttrProtocolHTTP as String),
                  let origin = LoginOrigin(scheme: proto == (kSecAttrProtocolHTTPS as String) ? "https" : "http",
                                           host: host, port: attributes[kSecAttrPort] as? Int) else { return nil }
            return LoginSummary(id: try id(origin: origin, username: username), origin: origin, username: username,
                                created: attributes[kSecAttrCreationDate] as? Date, modified: attributes[kSecAttrModificationDate] as? Date)
        }.sorted { ($0.origin, $0.username) < ($1.origin, $1.username) }
    }

    func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
    }
}
