// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import LocalAuthentication

@MainActor
final class DefaultsNeverSaveList: NeverSaveList {
    private let defaults: UserDefaults
    private let key = "passwords_never_save"

    init(defaults: UserDefaults = TestHostIsolation.defaults) { self.defaults = defaults }
    var origins: [LoginOrigin] {
        (defaults.stringArray(forKey: key) ?? []).compactMap { LoginOrigin(imported: $0) }.sorted()
    }
    func contains(_ origin: LoginOrigin) -> Bool { origins.contains(origin) }
    func add(_ origin: LoginOrigin) { persist(Set(origins).union([origin])) }
    func remove(_ origin: LoginOrigin) { persist(Set(origins).subtracting([origin])) }
    private func persist(_ origins: Set<LoginOrigin>) {
        defaults.set(origins.sorted().map(\.description), forKey: key)
    }
}

@MainActor
final class LocalLoginAuthenticator: LoginAuthenticator {
    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 60
        do { return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) }
        catch { return false }
    }
}

@MainActor
enum RainPasswords {
    private(set) static var store: any CredentialStore = TestHostIsolation.isUITestLaunch ? InMemoryCredentialStore()
        : KeychainCredentialStore(synchronizable: !KeychainAccessGroup.signedAsRainDev)
    private(set) static var neverSave: any NeverSaveList = DefaultsNeverSaveList()
    private(set) static var authenticator: any LoginAuthenticator = LocalLoginAuthenticator()

    #if DEBUG
    /// Keep the returned restore closure and call it in defer.
    @discardableResult
    static func useForTesting(store: any CredentialStore, neverSave: any NeverSaveList,
                              authenticator: any LoginAuthenticator) -> @MainActor () -> Void {
        let previous = (self.store, self.neverSave, self.authenticator)
        self.store = store
        self.neverSave = neverSave
        self.authenticator = authenticator
        return {
            (self.store, self.neverSave, self.authenticator) = previous
        }
    }
    #endif
}

extension Notification.Name {
    static let rainShowMoveToRain = Notification.Name("rainShowMoveToRain")
}
