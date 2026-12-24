// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

@MainActor
final class PageDialogAnswerOnce<Value> {
    private var handler: ((Value) -> Void)?
    init(_ handler: @escaping (Value) -> Void) { self.handler = handler }
    func answer(_ value: Value) {
        let callback = handler
        handler = nil
        callback?(value)
    }
}

struct PageDialogRequest {
    enum Kind { case alert, confirm, prompt, upload, credentials, mediaCapture, mediaAccessNotice }
    let kind: Kind
    let title: String
    let message: String
    let defaultText: String?
    let origin: String?
    let offersSuppression: Bool
    var isJavaScript: Bool { kind == .alert || kind == .confirm || kind == .prompt }
    var allowsMultipleSelection = false
    var allowsDirectories = false
}

struct PageDialogResponse {
    var accepted = false
    var madeChoice = false
    var text: String?
    var urls: [URL]?
    var password: String?
    var suppress = false
}

@MainActor
protocol PageDialogPresenting: AnyObject {
    /// Returns a dismissal action. Answers may arrive synchronously or after dismissal.
    func present(_ request: PageDialogRequest, in window: NSWindow,
                 answer: @escaping (PageDialogResponse) -> Void) -> () -> Void
}

@MainActor
final class NativePageDialogPresenter: PageDialogPresenting {
    private let makeAlert: () -> NSAlert

    init(makeAlert: @escaping () -> NSAlert = { NSAlert() }) {
        self.makeAlert = makeAlert
    }

    func present(_ request: PageDialogRequest, in window: NSWindow,
                 answer: @escaping (PageDialogResponse) -> Void) -> () -> Void {
        if request.kind == .upload {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = request.allowsMultipleSelection
            panel.canChooseDirectories = request.allowsDirectories
            panel.canChooseFiles = true
            panel.beginSheetModal(for: window) { response in
                answer(PageDialogResponse(urls: response == .OK ? panel.urls : nil))
            }
            return { panel.cancel(nil) }
        }
        let alert = makeAlert()
        alert.messageText = request.title
        alert.informativeText = request.message
        alert.addButton(withTitle: request.kind == .mediaCapture ? "Allow" : (request.kind == .mediaAccessNotice ? "Open System Settings" : "OK"))
        if request.kind != .alert {
            let cancel = alert.addButton(withTitle: request.kind == .mediaCapture ? "Don't Allow" : "Cancel")
            cancel.keyEquivalent = "\u{1b}"
        }
        alert.showsSuppressionButton = request.offersSuppression
        alert.suppressionButton?.title = "Don't allow more dialogs from this page"
        let field: NSTextField?
        var password: NSSecureTextField?
        if request.kind == .prompt {
            let input = NSTextField(string: request.defaultText ?? "")
            input.setAccessibilityLabel("Dialog response")
            input.setAccessibilityIdentifier("pageDialog.response")
            input.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
            field = input
        } else if request.kind == .credentials {
            let username = NSTextField(string: request.defaultText ?? "")
            username.placeholderString = "User name"
            username.setAccessibilityLabel("User name")
            username.setAccessibilityIdentifier("pageDialog.username")
            username.frame = NSRect(x: 0, y: 36, width: 320, height: 24)
            let secret = NSSecureTextField(string: "")
            secret.placeholderString = "Password"
            secret.setAccessibilityLabel("Password")
            secret.setAccessibilityIdentifier("pageDialog.password")
            secret.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
            let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
            accessory.addSubview(username)
            accessory.addSubview(secret)
            alert.accessoryView = accessory
            alert.window.initialFirstResponder = username
            field = username
            password = secret
        } else { field = nil }
        alert.beginSheetModal(for: window) { response in
            answer(PageDialogResponse(accepted: response == .alertFirstButtonReturn,
                                      madeChoice: response == .alertFirstButtonReturn || response == .alertSecondButtonReturn,
                                      text: field?.stringValue,
                                      password: password?.stringValue,
                                      suppress: alert.suppressionButton?.state == .on))
        }
        field?.selectText(nil)
        return {
            if alert.window.sheetParent === window { window.endSheet(alert.window, returnCode: .abort) }
        }
    }
}

/// One FIFO shared by all runtimes. Hidden tabs do not hold up visible tabs.
@MainActor
final class PageDialogQueue {
    static let shared = PageDialogQueue()
    private final class Entry {
        let id = UUID()
        weak var owner: PageDialogs?
        weak var window: NSWindow?
        let request: PageDialogRequest
        let answer: PageDialogAnswerOnce<PageDialogResponse>
        let resolveWithoutPresentation: (() -> PageDialogResponse?)?
        var dismiss: (() -> Void)?
        init(owner: PageDialogs, window: NSWindow, request: PageDialogRequest,
             answer: PageDialogAnswerOnce<PageDialogResponse>,
             resolveWithoutPresentation: (() -> PageDialogResponse?)?) {
            self.owner = owner; self.window = window; self.request = request; self.answer = answer
            self.resolveWithoutPresentation = resolveWithoutPresentation
        }
    }
    private var pumping = false
    private var pumpRequested = false
    private var pending: [Entry] = []
    private var active: [Entry] = []
    private var observers: [NSObjectProtocol] = []
    private var closingWindows = NSHashTable<NSWindow>.weakObjects()

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let window = note.object as? NSWindow else { return }
                self.closingWindows.add(window)
                self.cancel { $0.window === window }
            }
        })
        observers.append(center.addObserver(forName: NSWindow.didEndSheetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pump() }
        })
    }

    func enqueue(owner: PageDialogs, window: NSWindow, request: PageDialogRequest,
                 answer: PageDialogAnswerOnce<PageDialogResponse>,
                 resolveWithoutPresentation: (() -> PageDialogResponse?)?) {
        guard !closingWindows.contains(window) else { answer.answer(PageDialogResponse()); return }
        pending.append(Entry(owner: owner, window: window, request: request, answer: answer,
                             resolveWithoutPresentation: resolveWithoutPresentation))
        pump()
    }

    func cancel(owner: PageDialogs, javaScriptOnly: Bool = false) {
        cancel { $0.owner === owner && (!javaScriptOnly || $0.request.isJavaScript) }
    }

    private func cancel(where matches: (Entry) -> Bool) {
        let removed = (pending + active).filter(matches)
        pending.removeAll(where: matches)
        active.removeAll(where: matches)
        for entry in removed {
            entry.dismiss?()
            entry.answer.answer(PageDialogResponse())
        }
        pump()
    }

    func pump() {
        pumpRequested = true
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        repeat {
            pumpRequested = false
            pumpOnce()
        } while pumpRequested
    }

    private func pumpOnce() {
        // A moved tab must not leave a sheet over unrelated content in its old window.
        let moved = active.filter { $0.owner == nil || $0.window !== $0.owner?.currentWindow }
        active.removeAll { entry in moved.contains { $0 === entry } }
        for entry in moved {
            entry.dismiss?()
            entry.answer.answer(PageDialogResponse())
        }
        // Remove before calling WebKit: answering can synchronously enqueue another dialog.
        for entry in pending { entry.window = entry.owner?.currentWindow }
        let dead = pending.filter { $0.window == nil || $0.owner == nil }
        pending.removeAll { $0.window == nil || $0.owner == nil }
        for entry in dead { entry.answer.answer(PageDialogResponse()) }
        for entry in pending {
            guard let window = entry.window, let owner = entry.owner, owner.isShown,
                  !closingWindows.contains(window), window.attachedSheet == nil,
                  !active.contains(where: { $0.window === window }) else { continue }
            guard pending.contains(where: { $0 === entry }) else { continue }
            pending.removeAll { $0 === entry }
            active.append(entry)
            // Re-read media permissions only after visibility and lifetime checks.
            // Reserve this window while resolving: the check can enqueue a notice.
            if let response = entry.resolveWithoutPresentation?() {
                active.removeAll { $0 === entry }
                entry.answer.answer(response)
                pump()
                continue
            }
            entry.dismiss = owner.presenter.present(entry.request, in: window) { [weak self, weak entry] response in
                guard let self, let entry, self.active.contains(where: { $0 === entry }) else { return }
                self.active.removeAll { $0 === entry }
                if response.suppress, entry.request.isJavaScript { entry.owner?.suppress() }
                entry.answer.answer(response)
                self.pump()
            }
        }
    }
}

@MainActor
final class PageDialogs {
    var presenter: PageDialogPresenting = NativePageDialogPresenter()
    private let window: () -> NSWindow?
    private let shown: () -> Bool
    private var count = 0
    private var suppressed = false
    private var closed = false
    var isShown: Bool { shown() }
    var currentWindow: NSWindow? { window() }
    init(window: @escaping () -> NSWindow?, shown: @escaping () -> Bool) {
        self.window = window; self.shown = shown
    }

    func submit(_ request: PageDialogRequest,
                resolveWithoutPresentation: (() -> PageDialogResponse?)? = nil,
                answer: @escaping (PageDialogResponse) -> Void) {
        let once = PageDialogAnswerOnce(answer)
        guard !closed, let window = window(), !request.isJavaScript || !suppressed else {
            once.answer(PageDialogResponse()); return
        }
        PageDialogQueue.shared.enqueue(owner: self, window: window, request: request, answer: once,
                                       resolveWithoutPresentation: resolveWithoutPresentation)
    }

    func request(kind: PageDialogRequest.Kind, message: String, defaultText: String? = nil,
                 frame: WKFrameInfo, mainURL: URL?) -> PageDialogRequest {
        if kind != .upload { count += 1 }
        let origin = frame.securityOrigin
        let host = origin.host.lowercased()
        let scheme = origin.protocol.lowercased()
        let port = origin.port
        let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        let label = host.contains(":") && !(host.hasPrefix("[") && host.hasSuffix("]")) ? "[\(host)]" : host
        let authority = label + (port == 0 || defaultPort ? "" : ":\(port)")
        let valid = !scheme.isEmpty && scheme != "file" && scheme != "about" && !host.isEmpty
        let mainScheme = mainURL?.scheme?.lowercased()
        let mainPort = mainURL?.port ?? (mainScheme == "https" ? 443 : 80)
        let framePort = port == 0 ? (scheme == "https" ? 443 : 80) : port
        let embedded = !frame.isMainFrame && (scheme != mainScheme || host != mainURL?.host?.lowercased() || framePort != mainPort)
        let title = valid ? (embedded ? "An embedded page at \(authority) says" : "\(authority) says") : "This page says"
        return PageDialogRequest(kind: kind, title: title, message: String(decoding: message.utf16.prefix(1_000), as: UTF16.self),
                                 defaultText: defaultText.map { String(decoding: $0.utf16.prefix(1_000), as: UTF16.self) }, origin: valid ? "\(scheme)://\(authority)" : nil,
                                 offersSuppression: count >= 2)
    }

    func suppress() {
        suppressed = true
        PageDialogQueue.shared.cancel(owner: self, javaScriptOnly: true)
    }
    func committed() {
        count = 0
        suppressed = false
        PageDialogQueue.shared.cancel(owner: self)
    }
    func processTerminated() {
        PageDialogQueue.shared.cancel(owner: self)
    }
    func close() {
        closed = true
        PageDialogQueue.shared.cancel(owner: self)
    }
}
