// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AuthenticationServices
import LocalAuthentication
import SwiftUI

@MainActor
final class CredentialProviderViewController: ASCredentialProviderViewController {
    private let store: any CredentialStore = KeychainCredentialStore()
    private let authenticator: any LoginAuthenticator = ProviderAuthenticator()
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    private var confirmationAlert: NSAlert?
    private var requestedServices: [ASCredentialServiceIdentifier] = []

    override func loadView() {
        view = NSHostingView(rootView: Text("Unlock Rain passwords to continue.").padding(24))
        preferredContentSize = NSSize(width: 440, height: 420)
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        requestedServices = serviceIdentifiers
        begin { [weak self] ticket in
            guard let self else { return }
            let authenticated = await self.authenticator.authenticate(reason: "show your Rain passwords")
            guard self.generation == ticket, !Task.isCancelled else { return }
            guard authenticated else { self.cancel(); return }
            do {
                let logins = try await self.store.allLogins()
                guard self.generation == ticket, !Task.isCancelled else { return }
                self.view = NSHostingView(rootView: ProviderLoginList(logins: logins, services: serviceIdentifiers,
                    choose: { [weak self] login in self?.provide(login.id) }, cancel: { [weak self] in self?.cancel() }))
            } catch {
                guard self.generation == ticket, !Task.isCancelled else { return }
                self.cancel(.failed)
            }
        }
    }

    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        cancel(.userInteractionRequired)
    }

    override func provideCredentialWithoutUserInteraction(for credentialIdentity: ASPasswordCredentialIdentity) {
        cancel(.userInteractionRequired)
    }

    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        guard let identity = credentialRequest.credentialIdentity as? ASPasswordCredentialIdentity,
              let record = identity.recordIdentifier else { cancel(.credentialIdentityNotFound); return }
        requestedServices = [identity.serviceIdentifier]
        provide(LoginID(rawValue: record), expected: identity)
    }

    override func prepareInterfaceToProvideCredential(for credentialIdentity: ASPasswordCredentialIdentity) {
        guard let record = credentialIdentity.recordIdentifier else { cancel(.credentialIdentityNotFound); return }
        requestedServices = [credentialIdentity.serviceIdentifier]
        provide(LoginID(rawValue: record), expected: credentialIdentity)
    }

    /// Defensive receiving path only: no SDK header promises exchange delivery to extensions.
    /// If an extension request contains an actual activity, accept only the standard type/token.
    override func beginRequest(with context: NSExtensionContext) {
        super.beginRequest(with: context)
        if #available(macOS 26, *) {
            for item in context.inputItems.compactMap({ $0 as? NSExtensionItem }) {
                for value in item.userInfo?.values ?? Dictionary<AnyHashable, Any>().values {
                    if let activity = value as? NSUserActivity,
                       activity.activityType == ASCredentialExchangeActivity {
                        receiveExchange(activity)
                        return
                    }
                }
            }
        }
    }

    @available(macOS 26, *)
    private func receiveExchange(_ activity: NSUserActivity) {
        begin { [weak self] ticket in
            guard let self else { return }
            let importer = CredentialExchangeImporter(source: ASCredentialImportManager(), store: self.store)
            let message: String
            do {
                guard let summary = try await importer.handle(activity) else { return }
                message = summary.message
            } catch {
                // Report a failed transfer without exposing credential contents.
                message = "Password transfer could not be completed. Open Rain and try the transfer again."
            }
            guard self.generation == ticket, !Task.isCancelled else { return }
            self.view = NSHostingView(rootView: ProviderMessage(message: message, close: { [weak self] in self?.cancel() }))
        }
    }

    private func provide(_ id: LoginID, expected: ASPasswordCredentialIdentity? = nil) {
        begin { [weak self] ticket in
            guard let self else { return }
            let authenticated = await self.authenticator.authenticate(reason: "fill a Rain password")
            guard self.generation == ticket, !Task.isCancelled else { return }
            guard authenticated else { self.cancel(); return }
            do {
                let logins = try await self.store.allLogins()
                guard self.generation == ticket, !Task.isCancelled else { return }
                guard let login = logins.first(where: { $0.id == id }),
                      expected == nil || expected?.user == login.username else {
                    self.cancel(.credentialIdentityNotFound); return
                }
                guard self.generation == ticket, !Task.isCancelled else { return }
                switch CredentialServiceMatching.decision(login, services: self.requestedServices) {
                case .forbidden:
                    self.view = NSHostingView(rootView: ProviderMessage(
                        message: "This password cannot be used for this service.", close: { [weak self] in self?.cancel() }))
                    return
                case .confirmationRequired:
                    let service = self.requestedServices.map(\.identifier).joined(separator: ", ")
                    let alert = NSAlert()
                    alert.messageText = "Use this password for \(service.isEmpty ? "the requested service" : service)?"
                    alert.addButton(withTitle: "Use Password")
                    alert.addButton(withTitle: "Cancel")
                    guard let window = self.view.window else { self.cancel(); return }
                    self.confirmationAlert = alert
                    let response = await alert.beginSheetModal(for: window)
                    guard self.generation == ticket, !Task.isCancelled else { return }
                    self.confirmationAlert = nil
                    guard response == .alertFirstButtonReturn else { self.cancel(); return }
                case .matched: break
                }
                guard self.generation == ticket, !Task.isCancelled else { return }
                let password = try await self.store.password(for: id)
                guard self.generation == ticket, !Task.isCancelled else { return }
                self.extensionContext.completeRequest(withSelectedCredential: ASPasswordCredential(user: login.username, password: password), completionHandler: nil)
            } catch {
                guard self.generation == ticket, !Task.isCancelled else { return }
                self.cancel(.failed)
            }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        invalidateOperation()
        view = NSHostingView(rootView: Text("Unlock Rain passwords to continue.").padding(24))
    }

    private func begin(_ work: @escaping @MainActor (UUID) async -> Void) {
        invalidateOperation()
        let ticket = generation
        view = NSHostingView(rootView: Text("Unlock Rain passwords to continue.").padding(24))
        operation = Task { await work(ticket) }
    }

    private func invalidateOperation() {
        generation = UUID()
        operation?.cancel()
        operation = nil
        // Invalidate before ending the sheet: its suspended task may now resume.
        if let alert = confirmationAlert {
            confirmationAlert = nil
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .abort)
            alert.window.orderOut(nil)
        }
    }

    private func cancel(_ code: ASExtensionError.Code = .userCanceled) {
        invalidateOperation()
        extensionContext.cancelRequest(withError: NSError(domain: ASExtensionErrorDomain, code: code.rawValue))
    }
}

@MainActor
private final class ProviderAuthenticator: LoginAuthenticator {
    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        defer { context.invalidate() }
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
        } onCancel: {
            context.invalidate()
        }
    }
}

private struct ProviderLoginList: View {
    let logins: [LoginSummary]
    let services: [ASCredentialServiceIdentifier]
    let choose: (LoginSummary) -> Void
    let cancel: () -> Void
    @State private var search = ""
    @State private var showAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rain passwords").font(.headline)
            TextField("Search passwords", text: $search)
            Toggle("Show all passwords", isOn: $showAll)
            List {
                ForEach(logins.filter { login in
                    (showAll || services.isEmpty || services.contains { CredentialServiceMatching.matches(login, service: $0) }) &&
                    (search.isEmpty || login.origin.host.localizedCaseInsensitiveContains(search) || login.username.localizedCaseInsensitiveContains(search))
                }) { login in
                    Button { choose(login) } label: {
                        VStack(alignment: .leading) {
                            Text(login.origin.description)
                            Text(login.username).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                }
            }
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
        }.padding(20).frame(minWidth: 400, minHeight: 360)
    }
}

private struct ProviderMessage: View {
    let message: String
    let close: () -> Void
    var body: some View {
        VStack(spacing: 20) {
            Text(message)
            Button("Close", action: close)
        }.padding(24).frame(width: 400)
    }
}
