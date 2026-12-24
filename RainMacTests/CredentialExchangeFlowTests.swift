// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AuthenticationServices
import XCTest
@testable import RainMac

@MainActor
final class CredentialExchangeFlowTests: XCTestCase {
    func testIDNAPublicSuffixRequiresConfirmation() throws {
        func login(_ host: String) throws -> LoginSummary {
            LoginSummary(id: LoginID(rawValue: "idna-fixture"),
                         origin: try XCTUnwrap(LoginOrigin(scheme: "https", host: host, port: nil)),
                         username: "fixture", created: nil, modified: nil)
        }
        // Regression: Unicode PSL rules must also bound punycode service identifiers.
        for suffix in ["xn--55qx5d.cn", "公司.cn"] {
            let service = ASCredentialServiceIdentifier(identifier: suffix, type: .domain)
            for host in ["victim.xn--55qx5d.cn", "victim.公司.cn"] {
                XCTAssertFalse(SiteIdentity.sameSite(host, suffix))
                XCTAssertEqual(CredentialServiceMatching.decision(try login(host), services: [service]),
                               .confirmationRequired)
            }
        }
        XCTAssertTrue(SiteIdentity.sameSite("a.example.co.uk", "b.example.co.uk"))
        XCTAssertFalse(SiteIdentity.sameSite("example.co.uk", "co.uk"))
        XCTAssertEqual(CredentialServiceMatching.decision(try login("example.co.uk"), services: [
            .init(identifier: "co.uk", type: .domain)
        ]), .confirmationRequired)
        XCTAssertTrue(CredentialServiceMatching.matches(try login("victim.公司.cn"), service:
            .init(identifier: "victim.xn--55qx5d.cn", type: .domain)))
        XCTAssertTrue(CredentialServiceMatching.matches(try login("victim.公司.cn"), service:
            .init(identifier: "https://victim.xn--55qx5d.cn", type: .URL)))
    }

    func testTransferMappingFailuresCancellationAndSecretFreeIdentities() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Credential Exchange requires macOS 26") }
        func field(_ value: String, _ type: ASImportableEditableField.FieldType = .concealedString) -> ASImportableEditableField {
            .init(id: nil, fieldType: type, value: value)
        }
        func basic(_ username: String) -> ASImportableCredential {
            .basicAuthentication(.init(userName: field(username, .string), password: field("synthetic-password")))
        }
        func item(_ urls: [String], _ credentials: [ASImportableCredential]) -> ASImportableItem {
            .init(id: Data(UUID().uuidString.utf8), created: Date(), lastModified: Date(), title: "Fixture",
                  scope: .init(urls: urls.compactMap(URL.init(string:))), credentials: credentials)
        }
        let unsupported: [ASImportableCredential] = [
            .passkey(.init(credentialID: Data([1]), relyingPartyIdentifier: "one.example", userName: "fixture",
                           userDisplayName: "Fixture", userHandle: Data([2]), key: Data([3]))),
            .totp(.init(secret: Data([4]), period: 30, digits: 6, userName: "fixture", algorithm: .sha1)),
            .note(.init(content: field("synthetic note"))),
            .creditCard(.init(number: nil, fullName: nil, cardType: nil, verificationNumber: nil, pin: nil,
                              expiryDate: nil, validFrom: nil)),
            .itemReference(.init(reference: .init(item: Data([5]))))
        ]
        let data = ASExportedCredentialData(accounts: [
            .init(id: Data([1]), userName: "first", email: "", collections: [], items: [
                item(["https://one.example/login", "https://alias.example", "https://one.example/other"], [basic("first")] + unsupported)
            ]),
            .init(id: Data([2]), userName: "second", email: "", collections: [], items: [
                item(["https://two.example"], [basic("second")]),
                item([], [basic("invalid")]),
                item(["mailto:alice@example.com"], [basic("invalid-mailto")]),
                item(["file:///fixture", "ftp://invalid.example"], [basic("invalid-scheme")])
            ])
        ], formatVersion: .v1, exporterRelyingPartyIdentifier: "fixture.example", exporterDisplayName: "Fixture", timestamp: Date())
        let store = InMemoryCredentialStore()
        let source = ExchangeFixtureSource(data: data)
        let importer = CredentialExchangeImporter(source: source, store: store)
        let activity = NSUserActivity(activityType: ASCredentialExchangeActivity)
        let token = UUID()
        activity.userInfo = [ASCredentialImportToken: token]
        let summary = try await importer.handle(activity)
        XCTAssertEqual(source.tokens, [token])
        XCTAssertEqual(summary, CredentialExchangeSummary(imported: 3, added: 3, invalid: 3, passkeys: 1, codes: 1, notes: 1, cards: 1, others: 1))
        let logins = try await store.allLogins()
        XCTAssertEqual(Set(logins.map(\.origin.host)), Set(["one.example", "alias.example", "two.example"]))
        XCTAssertEqual(logins.count, 3)
        XCTAssertTrue(logins.allSatisfy { $0.username == ($0.origin.host == "two.example" ? "second" : "first") })
        let authenticator = StubLoginAuthenticator(result: true)
        let authenticated = await authenticator.authenticate(reason: "verify the synthetic import")
        XCTAssertTrue(authenticated)
        if authenticated {
            for login in logins {
                let password = try await store.password(for: login.id)
                XCTAssertTrue(password == "synthetic-password", "Imported fixture password differs")
            }
        }
        // Identity construction accepts only LoginSummary, whose type cannot hold a password.
        let identities = CredentialIdentitySync.identities(for: logins)
        for (login, identity) in zip(logins, identities) {
            XCTAssertEqual(identity.serviceIdentifier.identifier, login.origin.description)
            XCTAssertEqual(identity.serviceIdentifier.type, .URL)
            XCTAssertEqual(identity.user, login.username)
            XCTAssertEqual(identity.recordIdentifier, login.id.rawValue)
        }
        let repeated = try await importer.handle(activity)
        XCTAssertEqual(repeated?.imported, 0)
        XCTAssertEqual(repeated?.alreadySaved, 3)

        // Regression: Show all must keep the HTTP request's downgrade boundary.
        let secure = try XCTUnwrap(logins.first { $0.origin.host == "one.example" })
        let httpService = ASCredentialServiceIdentifier(identifier: "http://one.example", type: .URL)
        XCTAssertFalse(CredentialServiceMatching.matches(secure, service: httpService))
        XCTAssertEqual(CredentialServiceMatching.decision(secure, services: [httpService]), .forbidden)
        XCTAssertEqual(CredentialServiceMatching.decision(secure, services: [
            .init(identifier: "https://unrelated.example", type: .URL)
        ]), .confirmationRequired)
        XCTAssertTrue(CredentialServiceMatching.matches(secure, service: .init(identifier: "one.example", type: .domain)))
        let subdomain = LoginSummary(id: secure.id, origin: try XCTUnwrap(LoginOrigin(imported: "https://www.one.example")),
                                    username: secure.username, created: nil, modified: nil)
        XCTAssertTrue(CredentialServiceMatching.matches(subdomain, service: .init(identifier: "one.example", type: .domain)))
        let suffixTrick = LoginSummary(id: secure.id, origin: try XCTUnwrap(LoginOrigin(imported: "https://evil-one.example")),
                                      username: secure.username, created: nil, modified: nil)
        XCTAssertFalse(CredentialServiceMatching.matches(suffixTrick, service: .init(identifier: "one.example", type: .domain)))

        // Regression: independent saves retain successes and report the unprocessed tail.
        let partialStore = FailingExchangeStore()
        try await partialStore.backing.save(NewLogin(origin: try XCTUnwrap(LoginOrigin(imported: "alias.example")),
                                                     username: "first", password: "old-synthetic-password"))
        let partial = try await CredentialExchangeImporter(source: source, store: partialStore).handle(activity)
        XCTAssertEqual(partial?.added, 1)
        XCTAssertEqual(partial?.updated, 1)
        XCTAssertEqual(partial?.imported, 2)
        XCTAssertEqual(partial?.notImported, 1)
        XCTAssertEqual(partial?.interruption, .failed)
        XCTAssertTrue(partial?.message.contains("stopped because of an error") == true)
        let retained = try await partialStore.allLogins()
        XCTAssertEqual(retained.count, 2)
        let cancelledStore = FailingExchangeStore(failure: CancellationError())
        let cancelledPartial = try await CredentialExchangeImporter(source: source, store: cancelledStore).handle(activity)
        XCTAssertEqual(cancelledPartial?.imported, 2)
        XCTAssertEqual(cancelledPartial?.notImported, 1)
        XCTAssertEqual(cancelledPartial?.interruption, .cancelled)

        // Regression: a second activity remains queued while the first source awaits.
        let firstStarted = expectation(description: "First transfer awaiting payload")
        let bothPresented = expectation(description: "Both queued transfers presented")
        bothPresented.expectedFulfillmentCount = 2
        let queuedSource = ExchangeFixtureSource(data: data)
        queuedSource.pauseFirst = { firstStarted.fulfill() }
        let queuedImporter = CredentialExchangeImporter(source: queuedSource, store: InMemoryCredentialStore())
        var messages: [String] = []
        let integration = PasswordSystemIntegration(providerAvailable: { true }, importer: queuedImporter, present: { message in
            messages.append(message)
            bothPresented.fulfill()
        })
        let firstActivity = NSUserActivity(activityType: ASCredentialExchangeActivity)
        let firstToken = UUID()
        firstActivity.userInfo = [ASCredentialImportToken: firstToken]
        let secondActivity = NSUserActivity(activityType: ASCredentialExchangeActivity)
        let secondToken = UUID()
        secondActivity.userInfo = [ASCredentialImportToken: secondToken]
        integration.receive(firstActivity)
        await fulfillment(of: [firstStarted], timeout: 2)
        integration.receive(secondActivity)
        XCTAssertEqual(queuedSource.tokens, [firstToken])
        queuedSource.resumeFirst?.resume()
        await fulfillment(of: [bothPresented], timeout: 2)
        XCTAssertEqual(queuedSource.tokens, [firstToken, secondToken])
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.first?.contains("Imported 3 passwords") == true)
        XCTAssertTrue(messages.last?.contains("Already saved: 3") == true)

        let empty = InMemoryCredentialStore()
        let failingImporter = CredentialExchangeImporter(source: source, store: empty)
        source.error = FixtureError.failed
        do { _ = try await failingImporter.handle(activity); XCTFail("Expected source failure") }
        catch FixtureError.failed {} catch { XCTFail("Unexpected error type") }
        var remaining = try await empty.allLogins()
        XCTAssertTrue(remaining.isEmpty)
        source.error = CancellationError()
        do { _ = try await failingImporter.handle(activity); XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error type") }
        remaining = try await empty.allLogins()
        XCTAssertTrue(remaining.isEmpty)
        source.error = nil
        let cancelled = Task { try await failingImporter.handle(activity) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Expected cancelled task") }
        catch is CancellationError {} catch { XCTFail("Unexpected error type") }
        remaining = try await empty.allLogins()
        XCTAssertTrue(remaining.isEmpty)
        activity.userInfo = [:]
        do { _ = try await failingImporter.handle(activity); XCTFail("Expected missing token") }
        catch CredentialExchangeError.missingToken {} catch { XCTFail("Unexpected error type") }
        remaining = try await empty.allLogins()
        XCTAssertTrue(remaining.isEmpty)
    }
}

private enum FixtureError: Error { case failed }

@available(macOS 26, *)
@MainActor
private final class ExchangeFixtureSource: CredentialImportSource {
    let data: ASExportedCredentialData
    var error: Error?
    var tokens: [UUID] = []
    var pauseFirst: (() -> Void)?
    var resumeFirst: CheckedContinuation<Void, Never>?
    init(data: ASExportedCredentialData) { self.data = data }
    func importCredentials(token: UUID) async throws -> ASExportedCredentialData {
        tokens.append(token)
        if tokens.count == 1, let pauseFirst {
            await withCheckedContinuation { continuation in
                resumeFirst = continuation
                pauseFirst()
            }
        }
        if let error { throw error }
        return data
    }
}

@MainActor
private final class FailingExchangeStore: CredentialStore {
    let backing = InMemoryCredentialStore()
    private var saves = 0
    private let failure: Error
    init(failure: Error = FixtureError.failed) { self.failure = failure }
    var synchronization: CredentialSynchronization { backing.synchronization }
    func containsIdentical(_ login: NewLogin) async throws -> Bool { try await backing.containsIdentical(login) }
    func allLogins() async throws -> [LoginSummary] { try await backing.allLogins() }
    func logins(for origin: LoginOrigin) async throws -> [LoginSummary] { try await backing.logins(for: origin) }
    func password(for id: LoginID) async throws -> String { try await backing.password(for: id) }
    func save(_ login: NewLogin) async throws -> LoginSaveResult {
        saves += 1
        if saves == 3 { throw failure }
        return try await backing.save(login)
    }
    func update(_ id: LoginID, username: String?, password: String?) async throws {
        try await backing.update(id, username: username, password: password)
    }
    func delete(_ id: LoginID) async throws { try await backing.delete(id) }
}
