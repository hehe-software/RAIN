// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Security
import XCTest
@testable import RainMac

@MainActor
final class PasswordStoreFlowTests: XCTestCase {
    func testPasswordManagementFlow() async throws {
        let store = InMemoryCredentialStore()
        let authenticator = StubLoginAuthenticator(result: false)
        let defaults = TestHostIsolation.defaults
        let previous = defaults.object(forKey: "passwords_never_save")
        defer {
            if let previous { defaults.set(previous, forKey: "passwords_never_save") }
            else { defaults.removeObject(forKey: "passwords_never_save") }
        }
        let neverSave = DefaultsNeverSaveList(defaults: defaults)
        let restore = RainPasswords.useForTesting(store: store, neverSave: neverSave, authenticator: authenticator)
        defer { restore() }
        let clock = PasswordFlowClock()
        let pasteboard = NSPasteboard(name: .init("rain-password-flow-" + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        let model = PasswordsViewModel(pasteboard: pasteboard, schedule: clock.schedule)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 540),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.attach(to: window)
        defer { model.lock(); window.close() }
        let origin = try XCTUnwrap(LoginOrigin(imported: "https://password-flow.invalid"))
        await model.add(website: origin.description, username: "fixture", password: "first-secret")
        let lockedItems = try await store.allLogins()
        XCTAssertTrue(lockedItems.isEmpty)
        await model.unlock()
        XCTAssertFalse(model.isUnlocked)
        authenticator.result = true
        await model.unlock()
        XCTAssertTrue(model.isUnlocked)
        XCTAssertEqual(authenticator.reasons.count, 2)
        await model.add(website: origin.description, username: "fixture", password: "first-secret")
        let id = try XCTUnwrap(model.logins.first?.id)
        await model.add(website: origin.description, username: "fixture", password: "updated-secret")
        XCTAssertEqual(model.logins.count, 1)
        XCTAssertEqual(model.logins.first?.id, id)
        // The summary type has no password member and its reflected representation contains no secret.
        let summaries = String(reflecting: model.logins)
        XCTAssertFalse(summaries.contains("first-secret"))
        XCTAssertFalse(summaries.contains("updated-secret"))
        model.selection = id
        XCTAssertNil(model.revealedPassword)
        await model.reveal()
        XCTAssertEqual(model.revealedPassword, "updated-secret")
        clock.advance(by: 29)
        XCTAssertNotNil(model.revealedPassword)
        clock.advance(by: 1)
        XCTAssertNil(model.revealedPassword)

        await model.copyPassword()
        XCTAssertEqual(pasteboard.string(forType: .string), "updated-secret")
        XCTAssertTrue(pasteboard.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        clock.advance(by: 89)
        XCTAssertNotNil(pasteboard.string(forType: .string))
        clock.advance(by: 1)
        XCTAssertNil(pasteboard.string(forType: .string))
        await model.copyPassword()
        pasteboard.clearContents()
        pasteboard.setString("unrelated clipboard content", forType: .string)
        clock.advance(by: 90)
        XCTAssertEqual(pasteboard.string(forType: .string), "unrelated clipboard content")

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertFalse(model.isUnlocked)
        XCTAssertTrue(model.logins.isEmpty)
        XCTAssertNil(model.revealedPassword)
        model.selection = id
        await model.reveal()
        XCTAssertNil(model.revealedPassword)
        await model.unlock()
        await model.update(id, username: "changed", password: "edited-secret")
        XCTAssertEqual(model.logins.first?.username, "changed")
        XCTAssertEqual(model.selection, model.logins.first?.id)
        await model.reveal()
        XCTAssertEqual(model.revealedPassword, "edited-secret")
        model.addNeverSave(origin)
        XCTAssertTrue(neverSave.contains(origin))
        model.removeNeverSave(origin)
        XCTAssertFalse(neverSave.contains(origin))
        // Exercise the real sheet and its live field editor, rather than only
        // checking a stored string after focus has already left the secure field.
        window.orderFront(nil)
        model.showEditor(editing: true)
        let editor = try XCTUnwrap(model.editorForTesting)
        let field = editor.secureFieldForTesting
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.makeFirstResponder(field)
        field.selectText(nil)
        let fieldEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        fieldEditor.insertText("discard-this-edit", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(fieldEditor.string, "discard-this-edit")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(model.isUnlocked)
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(fieldEditor.string, "")
        XCTAssertFalse(fieldEditor.undoManager?.canUndo ?? false)
        XCTAssertNil(model.editorForTesting)
        let preserved = try await store.password(for: id)
        XCTAssertEqual(preserved, "edited-secret")

        await model.unlock()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        clock.advance(by: 299)
        XCTAssertTrue(model.isUnlocked)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        clock.advance(by: 1)
        XCTAssertTrue(model.isUnlocked)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        clock.advance(by: 300)
        XCTAssertFalse(model.isUnlocked)
        await model.unlock()
        await model.delete(id)
        XCTAssertTrue(model.logins.isEmpty)
        XCTAssertNil(model.revealedPassword)

        let delayed = DeferredPasswordAuthenticator()
        let delayedModel = PasswordsViewModel(store: store, neverSave: neverSave, authenticator: delayed)
        delayedModel.attach(to: window)
        let unlock = Task { await delayedModel.unlock() }
        await delayed.waitForRequest()
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        delayed.complete(true)
        await unlock.value
        XCTAssertFalse(delayedModel.isUnlocked)
        XCTAssertFalse(delayedModel.isAuthenticating)
        XCTAssertTrue(delayedModel.logins.isEmpty)
    }

    func testIsolatedNonSynchronizableKeychainRoundTrip() async throws {
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String],
              !groups.isEmpty else {
            throw XCTSkip("The Debug test host intentionally has no keychain-access-groups entitlement; the real-keychain round trip requires an entitled host.")
        }
        // Only this store touches Security. UUID origin and label isolate it from real items.
        let token = UUID().uuidString.lowercased()
        let realStore = KeychainCredentialStore(synchronizable: false, labelPrefix: "Rain test \(token) ")
        let realOrigin = try XCTUnwrap(LoginOrigin(imported: "https://\(token).invalid"))
        var cleanup: Task<Void, Never>?
        func roundTrip() async throws {
            var itemID: LoginID?
            defer {
                if let itemID { cleanup = Task { try? await realStore.delete(itemID) } }
            }
            let result = try await realStore.save(NewLogin(origin: realOrigin, username: "test", password: "synthetic-one"))
            guard case .added(let added) = result else { XCTFail("Expected an isolated add"); return }
            itemID = added
            XCTAssertEqual(realStore.synchronization, .thisMacOnly)
            let password = try await realStore.password(for: added)
            XCTAssertEqual(password, "synthetic-one")
            let identical = try await realStore.containsIdentical(NewLogin(origin: realOrigin, username: "test", password: "synthetic-one"))
            let different = try await realStore.containsIdentical(NewLogin(origin: realOrigin, username: "test", password: "different"))
            XCTAssertTrue(identical)
            XCTAssertFalse(different)
            let updated = try await realStore.save(NewLogin(origin: realOrigin, username: "test", password: "synthetic-two"))
            XCTAssertEqual(updated, .updated(added))
            let renamed = try await realStore.updateReturningID(added, username: "test-edited", password: "synthetic-three")
            itemID = renamed
            XCTAssertNotEqual(renamed, added)
            let edited = try await realStore.password(for: renamed)
            XCTAssertEqual(edited, "synthetic-three")
            let listed = try await realStore.allLogins()
            XCTAssertEqual(listed.map(\.username), ["test-edited"])
            XCTAssertEqual(listed.first?.id, renamed)
            try await realStore.delete(renamed)
            itemID = nil
            let remaining = try await realStore.allLogins()
            XCTAssertTrue(remaining.isEmpty)
        }
        do { try await roundTrip() }
        catch {
            await cleanup?.value
            if case CredentialStoreError.keychain(let status) = error, status == errSecMissingEntitlement {
                throw XCTSkip("Host lacks the shared keychain entitlement (\(status)).")
            }
            // A locked Mac refuses data-protection items accessible only when unlocked.
            if case CredentialStoreError.keychain(let status) = error, status == errSecInteractionNotAllowed {
                throw XCTSkip("The keychain is locked while the screen is locked (\(status)).")
            }
            throw error
        }
        await cleanup?.value
    }
}

/// Deterministic timer driver: actions are the production callbacks, and cancel
/// still suppresses them when the model hides, locks or regains key status.
@MainActor
private final class PasswordFlowClock {
    private var now: TimeInterval = 0
    private var timers: [(deadline: TimeInterval, timer: PasswordsTimer)] = []

    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> PasswordsTimer {
        let timer = PasswordsTimer(action)
        timers.append((now + delay, timer))
        return timer
    }

    func advance(by seconds: TimeInterval) {
        now += seconds
        let due = timers.filter { $0.deadline <= now }.sorted { $0.deadline < $1.deadline }
        timers.removeAll { $0.deadline <= now }
        for entry in due { entry.timer.fire() }
    }
}

@MainActor
private final class DeferredPasswordAuthenticator: LoginAuthenticator {
    private var completion: CheckedContinuation<Bool, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func authenticate(reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            completion = continuation
            started?.resume()
            started = nil
        }
    }

    func waitForRequest() async {
        if completion != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func complete(_ result: Bool) {
        completion?.resume(returning: result)
        completion = nil
    }
}
