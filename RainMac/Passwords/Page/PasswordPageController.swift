// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Security
import WebKit

@MainActor
enum PasswordPageSettings {
    static var open: () -> Void = {
        NSApp.sendAction(#selector(AppDelegate.showPasswordsSettings(_:)), to: nil, from: nil)
    }
}

@MainActor
final class PasswordPageController: NSObject, WKScriptMessageHandler {
    struct Candidate {
        let id = UUID()
        let login: NewLogin
        let isNew: Bool
        let documentID: String
        let generatedMatch: Bool
    }
    struct Prompt {
        let candidate: Candidate
        let isUpdate: Bool
        var errorMessage: String? = nil
    }
    struct Focus {
        let frame: WKFrameInfo
        let origin: LoginOrigin
        let documentID: String
        let token: Int
        let rect: CGRect
        let topCoordinates: Bool
        let isNew: Bool
        /// One step of an email-first sign-in: "username" or "password". Nil for a whole form.
        let step: String?
    }
    weak var webView: WKWebView?
    let isPrivate: Bool
    private(set) var candidate: Candidate? { didSet { onIndicator?() } }
    private(set) var prompt: Prompt?
    private(set) var focus: Focus?
    private(set) var suggestions: [LoginSummary] = []
    private(set) var generatedPreview: String?
    var onIndicator: (() -> Void)?
    var hasSaveIndicator: Bool { candidate != nil && !closed }
    var onPrompt: ((Prompt?) -> Void)?
    var onSuggestions: (() -> Void)?
    var onSaved: (() -> Void)?
    var onSensitivity: ((Bool) -> Void)?
    /// Called just before a password goes into the page: the tab's session state stops being
    /// captured for this web view's life (mac-session-state-at-rest D6).
    var onSecretWrite: (() -> Void)?
    private(set) var isPasswordSensitive = false
    private var restoringHistory = false
    private var generatedExpiry: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var generation = 0
    private var closed = false
    private var offering: UUID?
    private var saving: UUID?
    private var generated: (origin: LoginOrigin, documentID: String, password: String, frame: WKFrameInfo)?
    /// A multi-step sign-in (`mac-password-steps` D3): the address sent on its email step in this
    /// tab, and the login held from the password step's Next until the page shows it went through.
    private var stepUsername: (origin: LoginOrigin, username: String, at: Date)?
    private var pendingStep: (candidate: Candidate, at: Date)?
    /// The page's 10 s, its 2 s wait for a removed field, and the messages' way here.
    static let stepWindow: TimeInterval = 15
    static let usernameWindow: TimeInterval = 300

    init(webView: WKWebView, isPrivate: Bool) {
        self.webView = webView
        self.isPrivate = isPrivate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !closed, message.webView === webView,
              let body = message.body as? [String: Any], let event = body["event"] as? String,
              let documentID = body["documentID"] as? String, documentID.count <= 100,
              let origin = Self.origin(message.frameInfo) else { return }
        switch event {
        case "focus":
            // The isolated script also checks every embedding frame's visibility.
            guard message.frameInfo.isMainFrame ||
                    (origin == webView?.url.flatMap(LoginOrigin.init(url:)) && body["topCoordinates"] as? Bool == true) else {
                hideSuggestions(); return
            }
            guard let token = body["target"] as? Int, let rect = body["rect"] as? [String: Double],
                  let x = rect["x"], let y = rect["y"], let w = rect["width"], let h = rect["height"],
                  [x,y,w,h].allSatisfy(\.isFinite), w >= 0, h >= 0 else { return }
            let next = Focus(frame: message.frameInfo, origin: origin, documentID: documentID, token: token,
                             rect: CGRect(x: x, y: y, width: w, height: h), topCoordinates: body["topCoordinates"] as? Bool == true, isNew: body["isNew"] as? Bool == true,
                             step: (body["step"] as? String).flatMap { ["username", "password"].contains($0) ? $0 : nil })
            // The same offer again (a click on the field already offered): its rows stay, and
            // the suggestions stay put, or show if the window wasn't key the first time.
            if let current = focus, current.documentID == documentID, current.token == token, current.origin == origin,
               current.step == next.step, current.isNew == next.isNew {
                focus = next
                onSuggestions?()
                return
            }
            generation += 1
            let ticket = generation
            focus = next
            suggestions = []
            generatedPreview = focus?.isNew == true ? try? Self.strongPassword() : nil
            let held = (body["held"] as? String).flatMap { $0.count <= 256 ? $0 : nil } ?? ""
            Task { [weak self] in
                guard let self else { return }
                // The site's logins, exact matches first.
                let rows = Self.offered((try? await RainPasswords.store.allLogins()) ?? [], for: origin, held: held)
                guard !self.closed, self.generation == ticket else { return }
                self.suggestions = rows
                self.onSuggestions?()
            }
        case "submit":
            guard !isPrivate, !RainPasswords.neverSave.contains(origin),
                  let password = body["password"] as? String, !password.isEmpty, password.utf8.count <= 65536,
                  let username = body["username"] as? String, username.utf8.count <= 65536 else { return }
            timer?.cancel()
            dismissPrompt()
            candidate = Candidate(login: NewLogin(origin: origin, username: username, password: password),
                                  isNew: body["isNew"] as? Bool == true, documentID: documentID,
                                  generatedMatch: body["generatedMatch"] as? Bool == true && generated?.documentID == documentID && generated?.origin == origin && generated?.password == password)
            if candidate?.generatedMatch == true {
                Task { [weak self] in await self?.offerSave() }
            } else {
                timer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    await self?.offerSave()
                }
            }
        case "gone":
            guard candidate?.documentID == documentID, candidate?.login.origin == origin else { return }
            Task { [weak self] in await self?.offerSave() }
        case "step-username":
            // As for focus: the page, or a frame of the page's own origin.
            guard !isPrivate, message.frameInfo.isMainFrame || origin == webView?.url.flatMap(LoginOrigin.init(url:)),
                  let username = body["username"] as? String, !username.isEmpty, username.count <= 256 else { return }
            stepUsername = (origin, username, Date())
        case "step-submit":
            pendingStep = nil
            // The page's own username field, or the address this tab sent on the site's email step.
            guard !isPrivate, message.frameInfo.isMainFrame || origin == webView?.url.flatMap(LoginOrigin.init(url:)),
                  !RainPasswords.neverSave.contains(origin),
                  let password = body["password"] as? String, !password.isEmpty, password.utf8.count <= 65536,
                  let kept = body["username"] as? String, kept.count <= 256,
                  let username = kept.isEmpty ? carriedUsername(to: origin) : kept else { return }
            let held = Candidate(login: NewLogin(origin: origin, username: username, password: password),
                                 isNew: false, documentID: documentID, generatedMatch: false)
            pendingStep = (held, Date())
            // Not kept past its window: a page that neither leaves nor cancels drops it.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.stepWindow))
                if self?.pendingStep?.candidate.id == held.id { self?.pendingStep = nil }
            }
        case "step-cancel":
            if pendingStep?.candidate.documentID == documentID { pendingStep = nil }
        case "step-left":
            guard pendingStep?.candidate.documentID == documentID, pendingStep?.candidate.login.origin == origin else { return }
            promoteStep()
        case "sensitive":
            isPasswordSensitive = true
            onSensitivity?(true)
        case "departed":
            // WKFrameInfo supplies the origin/frame kind; the isolated document nonce
            // distinguishes successive documents even when WebKit wraps frame info anew.
            if let value = generated, value.documentID == documentID,
               Self.origin(value.frame) == origin,
               value.frame.isMainFrame == message.frameInfo.isMainFrame {
                clearGenerated()
            }
            if movesOffer(message.frameInfo, documentID: documentID) { hideSuggestions() }
        case "moved":
            if movesOffer(message.frameInfo, documentID: documentID) { hideSuggestions() }
        // Focus left the offered field, or a click landed elsewhere: from any frame.
        case "hide": hideSuggestions()
        default: break
        }
    }

    /// Whether a frame's scroll, resize or departure moves or ends the suggestions: the main
    /// frame's moves every frame, and a subframe's only its own. Google's sign-in loads hidden
    /// frames beside the email step whose pagehide closed the suggestions as soon as they
    /// showed.
    private func movesOffer(_ frame: WKFrameInfo, documentID: String) -> Bool {
        frame.isMainFrame || focus?.documentID == documentID
    }

    static func origin(_ frame: WKFrameInfo) -> LoginOrigin? {
        let o = frame.securityOrigin
        return LoginOrigin(scheme: o.protocol, host: o.host, port: o.port)
    }

    func preparingForHistoryNavigation() {
        // Block captures before a cached document becomes visible. Keep this
        // conservative protection until the next ordinary document commit.
        restoringHistory = true
        isPasswordSensitive = true
        onSensitivity?(true)
    }

    func committed() {
        hideSuggestions()
        // The page left after its password step was sent. Its own `step-left` or `step-cancel`
        // comes from `pagehide`, sent while the page goes away, and may arrive after this commit
        // or not at all. So a step still held a second later is taken as gone through.
        if let held = pendingStep?.candidate.id {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if self?.pendingStep?.candidate.id == held { self?.promoteStep() }
            }
        }
        Task { [weak self] in await self?.offerSave() }
        clearGenerated()
        isPasswordSensitive = restoringHistory
        onSensitivity?(isPasswordSensitive)
        restoringHistory = false
    }

    func processTerminated() {
        timer?.cancel()
        pendingStep = nil
        clearGenerated()
        hideSuggestions()
        // Only failed saves survive for explicit Retry/Copy. Other candidates
        // belong to the destroyed document, including any in-flight offer.
        if prompt?.errorMessage == nil {
            candidate = nil
            dismissPrompt()
        }
        // Keep snapshot protection until the next document commit, even if
        // the terminated process was restoring history.
        restoringHistory = false
    }

    func offerSave() async {
        guard !closed, !isPrivate, let value = candidate,
              !RainPasswords.neverSave.contains(value.login.origin), offering != value.id else { return }
        if let prompt, prompt.candidate.id == value.id {
            onPrompt?(prompt)
            return
        }
        self.prompt = nil
        offering = value.id
        defer { if offering == value.id { offering = nil } }
        timer?.cancel()
        let rows: [LoginSummary]
        do {
            // Already saved, here or on another host of the site that was just filled from.
            if try await Self.savedOnSite(value.login) {
                guard candidate?.id == value.id, !closed else { return }
                candidate = nil
                clearGenerated()
                return
            }
            rows = try await RainPasswords.store.logins(for: value.login.origin)
        } catch {
            showSaveError(value, error: error)
            return
        }
        guard candidate?.id == value.id, !closed else { return }
        if value.generatedMatch && !rows.contains(where: { $0.username == value.login.username }) {
            await save(value)
            return
        }
        prompt = Prompt(candidate: value, isUpdate: rows.contains { $0.username == value.login.username })
        onPrompt?(prompt)
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, self?.candidate?.id == value.id else { return }
            self?.notNow()
        }
    }

    /// A multi-step sign-in went through: its held login becomes the one offered to save, as a
    /// submitted form's is. Held longer than the page allows, it's dropped.
    private func promoteStep() {
        guard let held = pendingStep else { return }
        pendingStep = nil
        // The address is used up: a later lone password on the site (unlocking a page, confirming
        // an action) isn't paired with it.
        stepUsername = nil
        guard !closed, !isPrivate, Date().timeIntervalSince(held.at) <= Self.stepWindow else { return }
        timer?.cancel()
        dismissPrompt()
        candidate = held.candidate
        Task { [weak self] in await self?.offerSave() }
    }

    /// The address sent on an email step in this tab, for a password step of the same site
    /// within five minutes.
    private func carriedUsername(to origin: LoginOrigin) -> String? {
        guard let carried = stepUsername, Date().timeIntervalSince(carried.at) <= Self.usernameWindow,
              carried.origin.canFillSameSite(origin) else { return nil }
        return carried.username
    }

    func reopenSavePrompt() {
        guard hasSaveIndicator else { return }
        Task { [weak self] in await self?.offerSave() }
    }

    func savePrompt() async {
        guard let value = prompt?.candidate, candidate?.id == value.id else { return }
        await save(value)
    }
    private func save(_ value: Candidate) async {
        guard !closed, !isPrivate, candidate?.id == value.id,
              !RainPasswords.neverSave.contains(value.login.origin), saving != value.id else { return }
        saving = value.id
        defer { if saving == value.id { saving = nil } }
        do {
            _ = try await RainPasswords.store.save(value.login)
            guard candidate?.id == value.id, !closed else { return }
            candidate = nil
            clearGenerated()
            dismissPrompt()
            onSaved?()
        } catch { showSaveError(value, error: error) }
    }
    func neverForSite() {
        if let origin = prompt?.candidate.login.origin { RainPasswords.neverSave.add(origin) }
        notNow()
    }
    private func showSaveError(_ value: Candidate, error: Error) {
        guard !closed, candidate?.id == value.id else { return }
        expiry?.cancel()
        // The prompt's title says it couldn't save; this is the reason under it.
        var message = "Retry, or copy the password before you leave this page."
        if case CredentialStoreError.keychain(let status) = error {
            message += " (OSStatus \(status))"
        }
        prompt = Prompt(candidate: value, isUpdate: prompt?.isUpdate ?? false, errorMessage: message)
        onPrompt?(prompt)
    }
    func copyPassword() {
        guard let value = prompt?.candidate, candidate?.id == value.id else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value.login.password, forType: .string)
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let changeCount = pasteboard.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(90))
            if pasteboard.changeCount == changeCount { pasteboard.clearContents() }
        }
    }
    #if DEBUG
    var hasGeneratedPassword: Bool { generated != nil }
    #endif

    /// `notifyPage` is false while closing: a JavaScript call into a closing web view may
    /// never complete, and the awaiting task would keep the web view alive.
    private func clearGenerated(notifyPage: Bool = true) {
        generatedExpiry?.cancel(); generatedExpiry = nil
        guard let previous = generated else { return }
        let frame = previous.frame
        let documentID = previous.documentID
        generated = nil
        guard notifyPage, !closed, let webView else { return }
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript("globalThis.rainPasswordPage?.clearGenerated(doc);",
                arguments: ["doc": documentID ?? ""], in: frame, contentWorld: BrowserScripts.passwordsWorld)
        }
    }
    func notNow() { timer?.cancel(); clearGenerated(); candidate = nil; dismissPrompt() }
    private func dismissPrompt() { expiry?.cancel(); prompt = nil; onPrompt?(nil) }
    func hideSuggestions() {
        generation += 1
        focus = nil
        suggestions = []
        generatedPreview = nil
        onSuggestions?()
    }
    func choose(_ login: LoginSummary) async {
        guard let target = focus, login.origin.canFillSameSite(target.origin), !closed else { return }
        let ticket = generation
        guard await validate(target), generation == ticket else { hideSuggestions(); return }
        let what = target.step == "username" ? "username" : "password"
        // A login saved for another host of the site names it.
        let saved = login.origin == target.origin ? "" : " saved for \(login.origin.host)"
        guard await RainPasswords.authenticator.authenticate(reason: "fill your \(what)\(saved) on \(target.origin.host)"),
              !closed, generation == ticket else { return }
        guard await validate(target), generation == ticket else { hideSuggestions(); return }
        // The email step of an email-first sign-in fills the username only: no secret is read.
        let password: String
        if target.step == "username" {
            password = ""
        } else {
            guard let secret = try? await RainPasswords.store.password(for: login.id) else { return }
            password = secret
        }
        guard !closed, generation == ticket, login.origin.canFillSameSite(target.origin) else { return }
        _ = await fill(target, username: login.username, password: password, generate: false)
        if generation == ticket { hideSuggestions() }
    }
    func useStrongPassword() async {
        guard let target = focus, target.isNew, let password = generatedPreview, !closed else { return }
        let ticket = generation
        guard await validate(target), generation == ticket else { hideSuggestions(); return }
        guard await RainPasswords.authenticator.authenticate(reason: "fill your password for \(target.origin.host)"),
              generation == ticket, !closed else { return }
        if await fill(target, username: "", password: password, generate: true), generation == ticket {
            generated = (target.origin, target.documentID, password, target.frame)
            generatedExpiry?.cancel()
            generatedExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(600))
                guard !Task.isCancelled else { return }
                self?.clearGenerated()
            }
            hideSuggestions()
        }
    }
    private func validate(_ target: Focus) async -> Bool {
        guard let webView, !closed else { return false }
        return (try? await webView.callAsyncJavaScript(
            "return globalThis.rainPasswordPage?.validTarget(doc, token, origin) === true;",
            arguments: ["doc": target.documentID, "token": target.token, "origin": target.origin.description],
            in: target.frame, contentWorld: BrowserScripts.passwordsWorld)) as? Bool == true
    }
    private func fill(_ target: Focus, username: String, password: String, generate: Bool) async -> Bool {
        guard let webView, !closed else { return false }
        // Block snapshots before the asynchronous frame write can expose a secret. The email
        // step writes no secret.
        if target.step != "username" {
            isPasswordSensitive = true
            onSensitivity?(true)
            onSecretWrite?()
        }
        return (try? await webView.callAsyncJavaScript(
            "return globalThis.rainPasswordPage?.fill(doc, token, origin, username, password, generate) === true;",
            arguments: ["doc": target.documentID, "token": target.token, "origin": target.origin.description,
                        "username": username, "password": password, "generate": generate],
            in: target.frame, contentWorld: BrowserScripts.passwordsWorld)) as? Bool == true
    }
    func showForFocusedField() {
        guard let webView, !closed else { return }
        // A retained subframe focus is used directly; otherwise discover the main frame's first field.
        let frame = focus?.frame
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript("globalThis.rainPasswordPage?.locate();", arguments: [:],
                                                     in: frame, contentWorld: BrowserScripts.passwordsWorld)
        }
    }
    func close() {
        closed = true
        timer?.cancel(); expiry?.cancel()
        candidate = nil; pendingStep = nil; stepUsername = nil; clearGenerated(notifyPage: false)
        dismissPrompt(); hideSuggestions()
        onIndicator = nil; onPrompt = nil; onSuggestions = nil; onSaved = nil; onSensitivity = nil; onSecretWrite = nil
        webView = nil
    }
    static func strongPassword() throws -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        func random(_ count: Int) throws -> Int {
            var byte: UInt8 = 0
            repeat {
                guard SecRandomCopyBytes(kSecRandomDefault, 1, &byte) == errSecSuccess else { throw CredentialStoreError.invalid }
            } while Int(byte) >= (256 / count) * count
            return Int(byte) % count
        }
        while true {
            let chars = try (0..<18).map { _ in alphabet[try random(alphabet.count)] }
            guard chars.contains(where: \.isUppercase), chars.contains(where: \.isLowercase), chars.contains(where: \.isNumber) else { continue }
            return stride(from: 0, to: 18, by: 6).map { String(chars[$0..<$0+6]) }.joined(separator: "-")
        }
    }
}

/// In-page matching (mac-password-steps D2). Saving
/// stays on the exact origin, and the system AutoFill provider keeps `LoginOrigin.canFill`.
extension LoginOrigin {
    /// A login saved for `self` may be offered and filled in a frame of the same site: the
    /// same registrable domain under the full Public Suffix List, so user sites on shared
    /// hosts like github.io stay apart, with the same scheme and port. An IP address,
    /// localhost or a host that is itself a public suffix needs the same host, and so does
    /// every host when the suffix list didn't load.
    func canFillSameSite(_ frame: LoginOrigin, suffixListLoaded: Bool = SiteIdentity.hasSuffixList) -> Bool {
        guard scheme == frame.scheme, port == frame.port else { return false }
        if host == frame.host { return true }
        return suffixListLoaded && SiteIdentity.sameSite(host, frame.host)
    }
}

extension PasswordPageController {
    /// The logins offered on a field of `origin`: exact matches first, then the site's other
    /// hosts, each by username. `held`, the username a password step already holds (page
    /// data), moves its login to the front of its own group only.
    static func offered(_ logins: [LoginSummary], for origin: LoginOrigin, held: String = "",
                        suffixListLoaded: Bool = SiteIdentity.hasSuffixList) -> [LoginSummary] {
        logins.filter { $0.origin.canFillSameSite(origin, suffixListLoaded: suffixListLoaded) }.sorted { a, b in
            let exactA = a.origin == origin, exactB = b.origin == origin
            if exactA != exactB { return exactA }
            let heldA = !held.isEmpty && a.username == held, heldB = !held.isEmpty && b.username == held
            if heldA != heldB { return heldA }
            if a.origin.host != b.origin.host { return a.origin.host < b.origin.host }
            // Without regard to case, so two logins differing only in it sit together.
            let order = a.username.localizedCaseInsensitiveCompare(b.username)
            return order == .orderedSame ? a.username < b.username : order == .orderedAscending
        }
    }

    /// Whether `login` is already saved, with the same password, on its own origin or another
    /// host of its site (it was filled from there): no Save offer for a duplicate.
    static func savedOnSite(_ login: NewLogin) async throws -> Bool {
        if try await RainPasswords.store.containsIdentical(login) { return true }
        let hosts = Set(try await RainPasswords.store.allLogins()
            .filter { $0.username == login.username && $0.origin != login.origin && $0.origin.canFillSameSite(login.origin) }
            .map(\.origin))
        for origin in hosts {
            if try await RainPasswords.store.containsIdentical(NewLogin(origin: origin, username: login.username, password: login.password)) {
                return true
            }
        }
        return false
    }
}
