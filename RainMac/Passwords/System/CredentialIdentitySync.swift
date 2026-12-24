// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AuthenticationServices
import Foundation

@MainActor
final class CredentialIdentitySync {
    private let store: any CredentialStore
    private var observer: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var pending: Task<Void, Never>?
    private var publishing = false
    private var needsPublish = false
    private var lastEnabled: Bool?
    private(set) var lastPublishSucceeded: Bool?

    init(store: any CredentialStore) {
        self.store = store
        observer = NotificationCenter.default.addObserver(forName: .rainCredentialStoreDidChange,
                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedule() }
        }
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                      object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await PasswordManagerStatus.shared.refresh()
                let enabled = PasswordManagerStatus.shared.isEnabled == true
                let becameEnabled = self.lastEnabled != true && enabled
                self.lastEnabled = enabled
                // Logins synced in from another device post no local change, so republish on every activation.
                if enabled { self.schedule(delay: !becameEnabled) }
            }
        }
        schedule(delay: false)
    }

    deinit {
        pending?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
    }

    static func identities(for summaries: [LoginSummary]) -> [ASPasswordCredentialIdentity] {
        // Preserve the store's canonical attribute-tuple ID verbatim; the provider
        // resolves it through the same KeychainCredentialStore implementation.
        summaries.map {
            ASPasswordCredentialIdentity(serviceIdentifier: ASCredentialServiceIdentifier(identifier: $0.origin.description, type: .URL),
                                         user: $0.username, recordIdentifier: $0.id.rawValue)
        }
    }

    private func schedule(delay: Bool = true) {
        pending?.cancel()
        pending = Task { [weak self] in
            if delay { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled, let self else { return }
            await self.publish()
        }
    }

    private func publish() async {
        // Serialize replacements so a stale snapshot cannot overwrite a newer one.
        if publishing { needsPublish = true; return }
        publishing = true
        defer {
            publishing = false
            if needsPublish { needsPublish = false; schedule(delay: false) }
        }
        await PasswordManagerStatus.shared.refresh()
        lastEnabled = PasswordManagerStatus.shared.isEnabled == true
        guard lastEnabled == true else { return }
        let identityStore = ASCredentialIdentityStore.shared
        do {
            let summaries = try await store.allLogins()
            guard !Task.isCancelled else { return }
            try await identityStore.replaceCredentialIdentities(Self.identities(for: summaries))
            lastPublishSucceeded = true
        } catch {
            lastPublishSucceeded = false
        }
    }
}
