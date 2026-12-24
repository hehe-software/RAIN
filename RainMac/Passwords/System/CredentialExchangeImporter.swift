// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AuthenticationServices
import Foundation

@available(macOS 26, *)
@MainActor
protocol CredentialImportSource {
    func importCredentials(token: UUID) async throws -> ASExportedCredentialData
}

@available(macOS 26, *)
extension ASCredentialImportManager: CredentialImportSource {}

struct CredentialExchangeSummary: Equatable {
    var imported = 0
    var added = 0
    var updated = 0
    var alreadySaved = 0
    var notImported = 0
    var interruption: Interruption?
    enum Interruption: Equatable { case cancelled, failed }
    var invalid = 0
    var passkeys = 0
    var codes = 0
    var notes = 0
    var cards = 0
    var others = 0

    var message: String {
        let prefix: String
        switch interruption {
        case .cancelled: prefix = "Password transfer was cancelled. "
        case .failed: prefix = "Password transfer stopped because of an error. "
        case nil: prefix = ""
        }
        return prefix + "Imported \(imported) passwords (added \(added), updated \(updated)). Already saved: \(alreadySaved). Passwords not processed: \(notImported). Passkeys stay where they are and will work in Rain once passkeys are available. Not imported: passkeys \(passkeys), codes \(codes), notes \(notes), cards \(cards), other items \(others), invalid passwords \(invalid)."
    }
}

enum CredentialExchangeError: Error {
    case missingToken
    case busy
}

@available(macOS 26, *)
@MainActor
final class CredentialExchangeImporter {
    private let source: any CredentialImportSource
    private let store: any CredentialStore
    private var importing = false

    init(source: any CredentialImportSource, store: any CredentialStore) {
        self.source = source
        self.store = store
    }

    func handle(_ activity: NSUserActivity) async throws -> CredentialExchangeSummary? {
        guard activity.activityType == ASCredentialExchangeActivity else { return nil }
        guard let token = activity.userInfo?[ASCredentialImportToken] as? UUID else {
            throw CredentialExchangeError.missingToken
        }
        return try await importCredentials(token: token)
    }

    func importCredentials(token: UUID) async throws -> CredentialExchangeSummary {
        guard !importing else { throw CredentialExchangeError.busy }
        importing = true
        defer { importing = false }
        // No store calls until the entire transfer has succeeded and cancellation is checked.
        let data = try await source.importCredentials(token: token)
        try Task.checkCancellation()
        let (logins, planned) = Self.map(data)
        var summary = planned
        // Map and validate the complete payload before any write. Keychain saves
        // are independent: stop on the first failure and retain honest counts.
        for (index, login) in logins.enumerated() {
            do {
                try Task.checkCancellation()
                let identical = try await store.containsIdentical(login)
                try Task.checkCancellation()
                if identical {
                    summary.alreadySaved += 1
                    continue
                }
                switch try await store.save(login) {
                case .added: summary.added += 1
                case .updated: summary.updated += 1
                case .unchanged: summary.alreadySaved += 1
                }
                summary.imported = summary.added + summary.updated
            } catch {
                summary.interruption = error is CancellationError ? .cancelled : .failed
                summary.notImported = logins.count - index
                return summary
            }
        }
        return summary
    }

    static func map(_ data: ASExportedCredentialData) -> ([NewLogin], CredentialExchangeSummary) {
        var logins: [NewLogin] = []
        var summary = CredentialExchangeSummary()
        for account in data.accounts {
            for item in account.items {
                let origins = Set((item.scope?.urls ?? []).compactMap { url -> LoginOrigin? in
                    if url.scheme == nil { return LoginOrigin(imported: url.absoluteString) }
                    return LoginOrigin(url: url)
                }).sorted()
                for credential in item.credentials {
                    switch credential {
                    case .basicAuthentication(let basic):
                        guard !origins.isEmpty, let password = basic.password?.value, !password.isEmpty else {
                            summary.invalid += 1
                            continue
                        }
                        for origin in origins {
                            let login = NewLogin(origin: origin, username: basic.userName?.value ?? "", password: password)
                            // A transfer may repeat an item across collections/accounts. Last value wins.
                            if let index = logins.firstIndex(where: { $0.origin == origin && $0.username == login.username }) {
                                logins[index] = login
                            } else {
                                logins.append(login)
                            }
                        }
                    case .passkey: summary.passkeys += 1
                    case .totp: summary.codes += 1
                    case .note: summary.notes += 1
                    case .creditCard: summary.cards += 1
                    default: summary.others += 1
                    }
                }
            }
        }
        return (logins, summary)
    }
}
