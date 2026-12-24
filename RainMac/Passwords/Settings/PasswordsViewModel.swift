// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation

@MainActor
@Observable
final class PasswordsViewModel {
    private(set) var isUnlocked = false
    private(set) var isAuthenticating = false
    private(set) var logins: [LoginSummary] = []
    private(set) var neverSaved: [LoginOrigin] = []
    private(set) var revealedPassword: String?
    var selection: LoginID? { didSet { hidePassword() } }
    var search = ""
    var notice: String?
    private(set) var synchronization: CredentialSynchronization = .unknown
    private let store: any CredentialStore
    private let neverSave: any NeverSaveList
    private let authenticator: any LoginAuthenticator
    private var generation = UUID()
    @ObservationIgnored private let lifetime = PasswordsLifetime()
    private weak var window: NSWindow?
    private var editor: PasswordEditor?
    private let pasteboard: NSPasteboard
    private let schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> PasswordsTimer

    #if DEBUG
    var editorForTesting: PasswordEditor? { editor }
    #endif

    init(store: (any CredentialStore)? = nil, neverSave: (any NeverSaveList)? = nil,
         authenticator: (any LoginAuthenticator)? = nil, pasteboard: NSPasteboard = .general,
         schedule: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> PasswordsTimer = PasswordsTimer.schedule) {
        self.pasteboard = pasteboard
        self.schedule = schedule
        self.store = store ?? RainPasswords.store
        self.neverSave = neverSave ?? RainPasswords.neverSave
        self.authenticator = authenticator ?? RainPasswords.authenticator
    }

    var selected: LoginSummary? { logins.first { $0.id == selection } }
    var groups: [(host: String, logins: [LoginSummary])] {
        let filtered = logins.filter {
            search.isEmpty || $0.origin.displayHost.localizedCaseInsensitiveContains(search) || $0.username.localizedCaseInsensitiveContains(search)
        }
        return Dictionary(grouping: filtered, by: { $0.origin.displayHost }).sorted { $0.key < $1.key }
            .map { (host: $0.key, logins: $0.value) }
    }

    func attach(to window: NSWindow) {
        guard self.window == nil else { return }
        self.window = window
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            lifetime.observers.append((center, center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    if name == NSWindow.willCloseNotification { self?.lock() }
                    else if name == NSWindow.didResignKeyNotification { self?.resignedKey() }
                    else { self?.becameKey() }
                }
            }))
        }
        lifetime.observers.append((center, center.addObserver(forName: .rainCredentialStoreDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }))
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        lifetime.observers.append((workspaceCenter, workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock() }
        }))
    }

    func unlock() async {
        guard !isUnlocked, !isAuthenticating else { return }
        isAuthenticating = true
        let ticket = generation
        let granted = await authenticator.authenticate(reason: "unlock your passwords in Rain")
        guard ticket == generation else { return }
        isAuthenticating = false
        guard granted else { notice = "Passwords remain locked."; return }
        isUnlocked = true
        notice = nil
        await refresh()
    }

    func lock() {
        generation = UUID()
        isUnlocked = false
        isAuthenticating = false
        logins = []
        neverSaved = []
        selection = nil
        search = ""
        notice = nil
        hidePassword()
        lifetime.inactiveTask?.cancel()
        editor?.cancel()
        editor = nil
        if let sheet = window?.attachedSheet { window?.endSheet(sheet, returnCode: .cancel) }
    }

    func resignedKey() {
        lifetime.inactiveTask?.cancel()
        lifetime.inactiveTask = schedule(300) { [weak self] in self?.lock() }
    }
    func becameKey() { lifetime.inactiveTask?.cancel(); lifetime.inactiveTask = nil }

    func refresh() async {
        guard isUnlocked else { return }
        let ticket = generation
        do {
            let items = try await store.allLogins()
            guard isUnlocked, generation == ticket else { return }
            logins = items
            neverSaved = neverSave.origins
            synchronization = store.synchronization
            if !items.contains(where: { $0.id == selection }) { selection = nil }
        } catch { if ticket == generation { showError(error) } }
    }

    func add(website: String, username: String, password: String) async {
        guard isUnlocked else { return }
        guard let origin = LoginOrigin(imported: website), origin.port.map({ (1...65535).contains($0) }) ?? true else {
            notice = "Enter a valid HTTP or HTTPS website."; return
        }
        let ticket = generation
        do {
            try await store.save(NewLogin(origin: origin, username: username, password: password))
            guard generation == ticket else { return }
            await refresh()
        } catch { if ticket == generation { showError(error) } }
    }

    func update(_ id: LoginID, username: String, password: String?) async {
        guard isUnlocked else { return }
        let ticket = generation
        let origin = logins.first { $0.id == id }?.origin
        do {
            try await store.update(id, username: username, password: password)
            guard generation == ticket else { return }
            hidePassword()
            await refresh()
            guard isUnlocked, generation == ticket else { return }
            // IDs encode the primary attributes. A username edit replaces the ID.
            selection = logins.first { $0.origin == origin && $0.username == username }?.id
        } catch {
            if ticket == generation {
                if error as? CredentialStoreError == .invalid {
                    notice = "A password for this username already exists on this site"
                } else { showError(error) }
            }
        }
    }

    func reveal() async {
        guard isUnlocked, let id = selection else { return }
        let ticket = generation
        do {
            let password = try await store.password(for: id)
            guard isUnlocked, generation == ticket, selection == id else { return }
            hidePassword()
            revealedPassword = password
            lifetime.revealTask = schedule(30) { [weak self] in self?.hidePassword() }
        } catch { if ticket == generation { showError(error) } }
    }

    func hidePassword() { lifetime.revealTask?.cancel(); lifetime.revealTask = nil; revealedPassword = nil }

    func copyPassword() async {
        guard isUnlocked, let id = selection else { return }
        let ticket = generation
        do {
            let password = try await store.password(for: id)
            guard isUnlocked, generation == ticket, selection == id else { return }
            let pasteboard = self.pasteboard
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(password, forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pasteboard.writeObjects([item])
            let change = pasteboard.changeCount
            // Retain until expiry even if the pane closes or locks.
            PasswordsClipboardExpiry.schedule(using: schedule) {
                if pasteboard.changeCount == change { pasteboard.clearContents() }
            }
        } catch { if ticket == generation { showError(error) } }
    }

    func delete(_ id: LoginID) async {
        guard isUnlocked else { return }
        let ticket = generation
        do {
            try await store.delete(id)
            guard generation == ticket else { return }
            selection = nil
            await refresh()
        } catch { if ticket == generation { showError(error) } }
    }

    func addNeverSave(_ origin: LoginOrigin) {
        guard isUnlocked else { return }
        neverSave.add(origin); neverSaved = neverSave.origins
    }
    func removeNeverSave(_ origin: LoginOrigin) {
        guard isUnlocked else { return }
        neverSave.remove(origin); neverSaved = neverSave.origins
    }

    func showEditor(editing: Bool) {
        guard isUnlocked, let window, window.attachedSheet == nil else { return }
        let login = editing ? selected : nil
        guard !editing || login != nil else { return }
        let ticket = generation
        let editor = PasswordEditor(login: login)
        self.editor = editor
        editor.present(on: window) { [weak self] website, username, password in
            guard let self, self.isUnlocked, self.generation == ticket else { return }
            self.editor = nil
            Task { @MainActor in
                guard self.isUnlocked, self.generation == ticket else { return }
                if let login { await self.update(login.id, username: username, password: password.isEmpty ? nil : password) }
                else { await self.add(website: website, username: username, password: password) }
            }
        }
    }

    func confirmDelete() {
        guard isUnlocked, let id = selection, let window, window.attachedSheet == nil else { return }
        let ticket = generation
        let alert = NSAlert()
        alert.messageText = "Delete this password?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Cancel")
        let button = alert.addButton(withTitle: "Delete Password")
        button.hasDestructiveAction = true
        button.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == ticket else { return }
                await self.delete(id)
            }
        }
    }

    private func showError(_ error: Error) {
        if case CredentialStoreError.keychain(let status) = error { notice = "Keychain error (\(status))." }
        else { notice = "The password operation could not be completed." }
    }
}

/// Notification removal and Task cancellation are thread safe, including during deinit.
private final class PasswordsLifetime: @unchecked Sendable {
    var observers: [(NotificationCenter, NSObjectProtocol)] = []
    var revealTask: PasswordsTimer?
    var inactiveTask: PasswordsTimer?

    deinit {
        for (center, observer) in observers { center.removeObserver(observer) }
    }
}

/// A cancellable one-shot timer. The injected scheduler lets the flow advance time
/// without real waits, while exercising exactly the same expiry callbacks.
@MainActor
final class PasswordsTimer {
    private var action: (@MainActor () -> Void)?
    private var task: Task<Void, Never>?

    init(_ action: @escaping @MainActor () -> Void) { self.action = action }

    func fire() {
        let action = self.action
        self.action = nil
        action?()
    }

    func cancel() { action = nil; task?.cancel() }

    static func schedule(after seconds: TimeInterval, action: @escaping @MainActor () -> Void) -> PasswordsTimer {
        let timer = PasswordsTimer(action)
        timer.task = Task { @MainActor [weak timer] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            timer?.fire()
        }
        return timer
    }

    deinit { task?.cancel() }
}

/// Clipboard clearing outlives the view model; no secret is retained by this timer.
@MainActor
private enum PasswordsClipboardExpiry {
    private static var timers: [UUID: PasswordsTimer] = [:]
    static func schedule(using scheduler: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> PasswordsTimer,
                         action: @escaping @MainActor () -> Void) {
        let id = UUID()
        timers[id] = scheduler(90) {
            action()
            timers.removeValue(forKey: id)
        }
    }
}
