// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation
import Security
import WebKit

/// Certificates the person chose to trust with Visit Anyway (mac-certificate-warnings).
/// An exception is one leaf certificate, by SHA-256, for one host and port, in one website
/// data store: a normal profile's (every context of that profile shares WebKit's store) or a
/// private epoch's own store. Those end when Rain quits; a private epoch's end when its store
/// is released.
///
/// Always Visit (mac-certificate-remember) keeps one certificate per host and port for a
/// normal profile across quits. The store is read once, on `install`; every check reads
/// memory. A private window neither makes nor uses a remembered certificate.
@MainActor
enum CertificateExceptions {
    struct Exception: Hashable {
        let host: String
        let port: Int
        let leaf: Data
    }

    private final class Entries { var exceptions: Set<Exception> = [] }
    private static var profiles: [UUID: Set<Exception>] = [:]
    private static let privateStores = NSMapTable<WKWebsiteDataStore, Entries>.weakToStrongObjects()

    private struct Site: Hashable { let host: String; let port: Int }
    private static var remembered: [UUID: [Site: RememberedCertificate]] = [:]
    private static var store: (any CertificateExceptionStore)?

    /// Loads the remembered certificates. Called when the Library opens, before tabs restore.
    static func install(_ store: any CertificateExceptionStore) {
        self.store = store
        remembered = [:]
        for certificate in store.all() {
            remembered[certificate.profileID, default: [:]][Site(host: certificate.host, port: certificate.port)] = certificate
        }
    }

    /// The Library is open, so Always Visit can be kept.
    static var canRemember: Bool { store != nil }

    /// A deleted profile's rows go by the table's foreign key; this drops them from memory.
    static func forgetProfile(_ profileID: UUID) {
        remembered[profileID] = nil
        profiles[profileID] = nil
    }

    /// Always Visit: remembers this certificate for its host and port in a normal profile,
    /// replacing an earlier one. False in a private window, or when it could not be written:
    /// the remembered set never holds more than the database does.
    @discardableResult
    static func remember(_ trust: SecTrust, host: String, port: Int?, in context: BrowsingContext) -> Bool {
        guard context.mode == .normal, let store, let exception = exception(trust, host: host, port: port),
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return false }
        let certificate = RememberedCertificate(
            profileID: context.profileID, host: exception.host, port: exception.port, leaf: exception.leaf,
            subject: (SecCertificateCopySubjectSummary(leaf) as String?) ?? exception.host, remembered: Date())
        guard store.remember(certificate) else { return false }
        remembered[context.profileID, default: [:]][Site(host: exception.host, port: exception.port)] = certificate
        return true
    }

    /// Forget: this host and port warns again on its next new connection. The session's own
    /// Visit Anyway for the same site goes too, or Forget would seem to do nothing until a quit.
    /// False, with nothing changed, when the database could not be written: trust that would
    /// come back after a quit is not shown as forgotten.
    @discardableResult
    static func forget(_ certificate: RememberedCertificate) -> Bool {
        guard let store, store.forget(profileID: certificate.profileID, host: certificate.host, port: certificate.port)
        else { return false }
        remembered[certificate.profileID]?[Site(host: certificate.host, port: certificate.port)] = nil
        profiles[certificate.profileID] = profiles[certificate.profileID]?
            .filter { $0.host != certificate.host || $0.port != certificate.port }
        return true
    }

    /// Every profile's remembered certificates, by host and port, for Settings.
    static func allRememberedCertificates() -> [RememberedCertificate] {
        var all: [RememberedCertificate] = []
        for profile in remembered.values { all.append(contentsOf: profile.values) }
        return all.sorted { $0.id < $1.id }
    }

    /// True when this host and port has a remembered certificate and `trust` shows another:
    /// the warning then says the certificate changed.
    static func differsFromRemembered(_ trust: SecTrust, host: String, port: Int?, in context: BrowsingContext) -> Bool {
        guard context.mode == .normal, let exception = exception(trust, host: host, port: port),
              let kept = remembered[context.profileID]?[Site(host: exception.host, port: exception.port)] else { return false }
        return kept.leaf != exception.leaf
    }

    #if DEBUG
    /// Tests: a relaunch empties memory, and a later `install` reads the database again.
    static func resetForTesting() {
        profiles = [:]; remembered = [:]; store = nil; privateStores.removeAllObjects()
    }
    #endif

    static func allow(_ trust: SecTrust, host: String, port: Int?, in context: BrowsingContext) {
        guard let exception = exception(trust, host: host, port: port) else { return }
        switch context.mode {
        case .normal:
            profiles[context.profileID, default: []].insert(exception)
        case .privateBrowsing:
            let entries = privateStores.object(forKey: context.websiteDataStore) ?? Entries()
            entries.exceptions.insert(exception)
            privateStores.setObject(entries, forKey: context.websiteDataStore)
        }
    }

    /// True only for the exact certificate allowed for this host and port in this context's
    /// store. Cheap when the store has none, which is every server-trust challenge normally.
    static func allows(_ trust: SecTrust, host: String, port: Int?, in context: BrowsingContext) -> Bool {
        let stored = stored(in: context)
        let kept = context.mode == .normal ? remembered[context.profileID] : nil
        guard !stored.isEmpty || kept?.isEmpty == false,
              let exception = exception(trust, host: host, port: port) else { return false }
        return stored.contains(exception) || kept?[Site(host: exception.host, port: exception.port)]?.leaf == exception.leaf
    }

    /// True when any certificate was allowed for this host and port in this context's store.
    /// Agent tabs refuse such a site's documents even when WebKit reuses a connection the
    /// owner opened, which asks no server-trust question.
    static func hasAny(host: String, port: Int?, in context: BrowsingContext) -> Bool {
        let host = host.lowercased(), port = normalized(port)
        if context.mode == .normal, remembered[context.profileID]?[Site(host: host, port: port)] != nil { return true }
        return stored(in: context).contains { $0.host == host && $0.port == port }
    }

    private static func stored(in context: BrowsingContext) -> Set<Exception> {
        switch context.mode {
        case .normal: profiles[context.profileID] ?? []
        case .privateBrowsing: privateStores.object(forKey: context.websiteDataStore)?.exceptions ?? []
        }
    }

    private static func normalized(_ port: Int?) -> Int { port.flatMap { $0 > 0 ? $0 : nil } ?? 443 }

    private static func exception(_ trust: SecTrust, host: String, port: Int?) -> Exception? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              !host.isEmpty else { return nil }
        let digest = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        return Exception(host: host.lowercased(), port: normalized(port), leaf: digest)
    }
}
