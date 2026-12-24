// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Security

/// An agent the owner added in Settings ▸ Agents: its own socket, its own session
/// (mac-agent-bridge D1, D2). The owner names it; a client's name for itself confers nothing.
struct AgentRegistration: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case claudeCode, codex, other

        var title: String {
            switch self {
            case .claudeCode: "Claude Code"
            case .codex: "Codex"
            case .other: "Other Agent"
            }
        }

        /// The program expected to start `nc` for this kind; nil for Other, which is never
        /// remembered.
        var launcher: String? {
            switch self {
            case .claudeCode: "claude"
            case .codex: "codex"
            case .other: nil
            }
        }

        /// What the owner pastes into the agent's own setup.
        func command(socket: String, server: String = AgentRegistration.serverName) -> String {
            let quoted = "\"" + socket.replacingOccurrences(of: "\"", with: "\\\"") + "\""
            switch self {
            case .claudeCode: return "claude mcp add --scope user \(server) -- /usr/bin/nc -U \(quoted)"
            case .codex: return "codex mcp add \(server) -- /usr/bin/nc -U \(quoted)"
            case .other: return "/usr/bin/nc -U \(quoted)"
            }
        }
    }

    /// The name the pasted command gives Rain in the agent's config. Rain Dev and every other
    /// non-daily build use `rain-dev`, so adding its agent leaves the daily `rain` entry alone (D37).
    static let serverName = Bundle.main.bundleIdentifier == "hehe.software.rain" ? "rain" : "rain-dev"

    let id: UUID
    var kind: Kind
    var label: String
    var profileID: UUID
    /// The socket's name: 128 random bits in base32 (26 characters).
    let token: String
    let created: Date
    /// The agent's own session once made: a named session in `profileID`.
    var groupID: UUID?

    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            preconditionFailure("no random bytes for an agent token")
        }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var out = "", buffer = 0, bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }
}

/// "Always allow" for one registration's own session, recognised by kernel facts because
/// the sandbox can't read the launcher's signature (D4).
struct RememberedAgent: Codable, Equatable, Sendable {
    static let lifetime: TimeInterval = 30 * 24 * 3600
    static let idleLimit: TimeInterval = 7 * 24 * 3600

    let registrationID: UUID
    let launcherName: String
    /// The launcher's path with its version segments as `*`.
    let installRoot: String
    let uid: UInt32
    let granted: Date
    var lastUsed: Date
    var suspended = false

    func admits(at now: Date) -> Bool {
        !suspended && now.timeIntervalSince(granted) < Self.lifetime && now.timeIntervalSince(lastUsed) < Self.idleLimit
    }
}

struct AgentVaultState: Codable, Equatable, Sendable {
    var enabled = false
    var registrations: [AgentRegistration] = []
    var remembered: [RememberedAgent] = []
    /// Hosts the owner added to the test kit's local origins (D29), kept here so a stray
    /// defaults write can't widen where agents' scripts run.
    var testOrigins: [String] = []
    /// The owner turned the test kit off (D35); on by default.
    var testKitOff = false

    init(enabled: Bool = false, registrations: [AgentRegistration] = [], remembered: [RememberedAgent] = [],
         testOrigins: [String] = [], testKitOff: Bool = false) {
        self.enabled = enabled
        self.registrations = registrations
        self.remembered = remembered
        self.testOrigins = testOrigins
        self.testKitOff = testKitOff
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        registrations = try container.decode([AgentRegistration].self, forKey: .registrations)
        remembered = try container.decode([RememberedAgent].self, forKey: .remembered)
        // Written before the test kit: no extra origins.
        testOrigins = try container.decodeIfPresent([String].self, forKey: .testOrigins) ?? []
        testKitOff = try container.decodeIfPresent(Bool.self, forKey: .testKitOff) ?? false
    }
}

enum AgentVaultError: Error, Equatable, LocalizedError {
    case keychain(OSStatus)
    case unreadable

    var errorDescription: String? {
        switch self {
        case .keychain(errSecMissingEntitlement):
            "This copy of Rain can't keep the agent switch in the keychain, so agents stay off."
        case let .keychain(status):
            "The keychain refused the agent switch (\(status)), so agents stay off."
        case .unreadable:
            "The agent switch in the keychain can't be read, so agents stay off."
        }
    }
}

/// Where the switch, the registrations and the remembered agents are kept. Release keeps
/// them in the keychain, so another program writing Rain's defaults can't turn agents on.
protocol AgentVault: AnyObject {
    func load() throws -> AgentVaultState
    func save(_ state: AgentVaultState) throws
}

final class MemoryAgentVault: AgentVault {
    var state: AgentVaultState
    var failure: AgentVaultError?

    init(_ state: AgentVaultState = AgentVaultState()) { self.state = state }

    func load() throws -> AgentVaultState {
        if let failure { throw failure }
        return state
    }

    func save(_ state: AgentVaultState) throws {
        if let failure { throw failure }
        self.state = state
    }
}

/// One generic password in the data-protection keychain, this device only, never synced,
/// in the access group the build already uses for passwords. A missing item means off.
final class KeychainAgentVault: AgentVault {
    private let service = "hehe.software.rain.agent-bridge"
    private let account = "state"

    /// The group D2 names, Rain Dev's own in Rain Dev (D37), or nothing: no other group is a
    /// fallback.
    private var accessGroup: String? { KeychainAccessGroup.choose(KeychainAccessGroup.signed()) }

    private func query() throws -> [CFString: Any] {
        guard let accessGroup else { throw AgentVaultError.keychain(errSecMissingEntitlement) }
        return [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: false,
            kSecAttrAccessGroup: accessGroup,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }

    func load() throws -> AgentVaultState {
        var request = try query()
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return AgentVaultState() }
        guard status == errSecSuccess else { throw AgentVaultError.keychain(status) }
        guard let data = result as? Data, let state = try? JSONDecoder().decode(AgentVaultState.self, from: data) else {
            throw AgentVaultError.unreadable
        }
        return state
    }

    func save(_ state: AgentVaultState) throws {
        let base = try query()
        if !state.enabled && state.registrations.isEmpty && state.remembered.isEmpty {
            let status = SecItemDelete(base as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AgentVaultError.keychain(status) }
            return
        }
        let data = try JSONEncoder().encode(state)
        let update = SecItemUpdate(base as CFDictionary, [kSecValueData: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw AgentVaultError.keychain(update) }
        var add = base
        add[kSecValueData] = data
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw AgentVaultError.keychain(status) }
    }
}
