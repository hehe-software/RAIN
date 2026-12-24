// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation
import os
import Security

/// Seals the interaction-state sidecar (`mac-session-state-at-rest` D2, D3). WebKit's session
/// state keeps a POSTed form's body in clear, so Rain never writes it to disk plain.
struct SessionStateSeal: Sendable {
    private let key: @Sendable () -> SymmetricKey?

    init(key: @escaping @Sendable () -> SymmetricKey?) { self.key = key }

    /// One fixed key: tests, since the test host has no keychain group.
    static func fixed(_ key: SymmetricKey) -> SessionStateSeal { SessionStateSeal { key } }

    /// This build's key, in the group `KeychainAccessGroup.forForms` picks, made on first use.
    /// Nil in a build without that group (the test host, dev Release launches), which keeps no
    /// session state on disk (D4).
    static let thisBuild: SessionStateSeal? = KeychainAccessGroup.forForms(KeychainAccessGroup.signed()).map { group in
        let keychain = SessionStateKeychain(group: group)
        return SessionStateSeal { keychain.key() }
    }

    /// `RAINSEAL` and the format version, authenticated with the box.
    private static let header = Data("RAINSEAL".utf8) + Data([1])
    /// What sealing adds: the header, the nonce and the tag.
    static let overhead = header.count + 12 + 16

    static func isSealed(_ data: Data) -> Bool { data.starts(with: header) }
    /// What older Rain wrote: a binary plist.
    static func isPlain(_ data: Data) -> Bool { data.starts(with: Data("bplist00".utf8)) }

    /// Nil when there's no key; the caller then writes nothing.
    func seal(_ plaintext: Data) throws -> Data? {
        guard let key = key() else { return nil }
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: Self.header)
        guard let combined = box.combined else { throw CocoaError(.fileWriteUnknown) }
        return Self.header + combined
    }

    /// Nil for a header Rain doesn't know, another key or a changed byte.
    func open(_ data: Data) -> Data? {
        guard Self.isSealed(data), let key = key(),
              let box = try? AES.GCM.SealedBox(combined: Data(data.dropFirst(Self.header.count))) else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: Self.header)
    }
}

/// One random 256-bit key, a generic password in the data-protection keychain: this device
/// only, never synced, readable after first unlock with no prompt, since restore runs at launch
/// (D2). Read once a launch and kept in memory. Any keychain failure but a missing item gives
/// no key, never a new one, and is logged once a launch: the only sign is tabs restoring at
/// their addresses.
private final class SessionStateKeychain: @unchecked Sendable {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "SessionState")
    private let group: String
    private let lock = NSLock()
    private var cached: SymmetricKey?
    private var reported = false

    init(group: String) { self.group = group }

    func key() -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if cached == nil { cached = read() }
        return cached
    }

    private var item: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: false,
            kSecAttrAccessGroup: group,
            kSecAttrService: "hehe.software.rain.session-state",
            kSecAttrAccount: "interaction-state",
        ]
    }

    private func read(creating: Bool = true) -> SymmetricKey? {
        var query = item
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess {
            guard let data = result as? Data, data.count == 32 else { return failed(errSecDecode) }
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound, creating else { return failed(status) }
        let fresh = SymmetricKey(size: .bits256)
        var add = item
        add[kSecValueData] = fresh.withUnsafeBytes { Data($0) }
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel] = "Rain session state"
        switch SecItemAdd(add as CFDictionary, nil) {
        case errSecSuccess: return fresh
        // Another Rain process made it first: use that one.
        case errSecDuplicateItem: return read(creating: false)
        case let status: return failed(status)
        }
    }

    private func failed(_ status: OSStatus) -> SymmetricKey? {
        if !reported {
            reported = true
            Self.logger.error("No session-state key (OSStatus \(status, privacy: .public)); session state isn't kept on disk")
        }
        return nil
    }
}
