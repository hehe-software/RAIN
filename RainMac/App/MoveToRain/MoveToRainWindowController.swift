// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

@MainActor
final class MoveToRainWindowController: NSWindowController, NSWindowDelegate {
    private enum Step: Int, CaseIterable {
        case defaultBrowser, library, passwords, passkeys, done
        var title: String {
            switch self {
            case .defaultBrowser: "Default browser"
            case .library: "Tabs, bookmarks and history"
            case .passwords: "Passwords"
            case .passkeys: "Passkeys"
            case .done: "Done"
            }
        }
    }
    private let service: DefaultBrowserService
    private let passwords: PasswordImportCoordinator
    private let importLibrary: () -> Void
    private let content = MoveToRainContentStack()
    private let scroll = NSScrollView()
    private let continueButton = SpaceKeyboardButton()
    private var step = Step.defaultBrowser
    private var completedSteps: Set<Step> = []
    private var source = PasswordImportSource.apple
    private var stepButtons: [NSButton] = []
    private var defaultMessage: String?
    private var libraryResult: String?
    private var passwordSummary: PasswordImportSummary?
    private var activationObserver: NSObjectProtocol?

    init(store: CredentialStore? = nil, service: DefaultBrowserService? = nil, importLibrary: @escaping () -> Void) {
        self.service = service ?? .live
        self.passwords = PasswordImportCoordinator(store: store ?? RainPasswords.store)
        self.importLibrary = importLibrary
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Move to Rain"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildWindow(window)
        passwords.onSummary = { [weak self] summary in
            self?.passwordSummary = summary
            self?.render()
        }
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await PasswordManagerStatus.shared.refresh()
                    self?.render()
                }
            }
        window.center()
    }
    required init?(coder: NSCoder) { nil }

    deinit { if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) } }

    func show() {
        Task { [weak self] in
            await PasswordManagerStatus.shared.refresh()
            self?.render()
        }
        let opening = window?.isVisible != true
        render()
        showWindow(nil)
        if let window { WindowOrdering.makeKeyAndOrderFront(window) }
        // AppKit focuses the first key view on opening, which is the step list's first row:
        // with keyboard navigation on, a focus ring sat on "Default browser" whatever the
        // step. Open with nothing focused; Tab still enters the steps.
        if opening { window?.makeFirstResponder(nil) }
    }

    func noteLibraryResult(_ text: String) {
        libraryResult = text
        render()
    }

    /// The file route's result in one sentence. Its own summary is a column of every count.
    static func fileResult(_ counts: BrowserImportCounts) -> String {
        var text = "Imported \(counts.imported.formatted()) \(counts.imported == 1 ? "item" : "items") from the file."
        if counts.skippedDuplicates > 0 {
            text += " \(counts.skippedDuplicates.formatted()) \(counts.skippedDuplicates == 1 ? "was a duplicate" : "were duplicates")."
        }
        return text
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if passwords.isRunning { passwords.cancel(); return false }
        return sender.attachedSheet == nil
    }

    private func buildWindow(_ window: NSWindow) {
        let root = NSView(frame: window.contentView?.bounds ?? .zero)
        let steps = NSStackView()
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 4
        for entry in Step.allCases {
            let button = SpaceKeyboardButton(title: "\(entry.rawValue + 1). \(entry.title)", target: self, action: #selector(selectStep(_:)))
            button.tag = entry.rawValue
            button.setAccessibilityLabel(entry.title)
            button.setAccessibilityIdentifier("moveToRain.step.\(entry.rawValue)")
            button.isBordered = false
            button.alignment = .left
            button.setButtonType(.momentaryPushIn)
            // Add before constraining to the stack: activating a constraint between views
            // with no common ancestor raised an exception that AppKit swallowed, so the
            // window never opened (since 2026-10-28, found 2026-11-12).
            steps.addArrangedSubview(button)
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
            button.widthAnchor.constraint(equalTo: steps.widthAnchor).isActive = true
            stepButtons.append(button)
        }
        steps.widthAnchor.constraint(equalToConstant: 205).isActive = true
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.wantsLayer = true
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.documentView = content
        steps.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        continueButton.bezelStyle = .rounded
        continueButton.keyEquivalent = "\r"
        continueButton.target = self
        continueButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(steps)
        root.addSubview(scroll)
        root.addSubview(continueButton)
        window.contentView = root
        window.defaultButtonCell = continueButton.cell as? NSButtonCell
        NSLayoutConstraint.activate([
            steps.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            steps.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            scroll.leadingAnchor.constraint(equalTo: steps.trailingAnchor, constant: 24),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            scroll.bottomAnchor.constraint(equalTo: continueButton.topAnchor, constant: -20),
            continueButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            continueButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            continueButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 88)
        ])
        render()
    }

    @objc private func selectStep(_ sender: NSButton) {
        guard let chosen = Step(rawValue: sender.tag) else { return }
        step = chosen
        render()
    }

    private func label(_ text: String, heading: Bool = false) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = heading ? .systemFont(ofSize: 23, weight: .semibold) : .systemFont(ofSize: 13)
        label.maximumNumberOfLines = 0
        content.addArrangedSubview(label)
        label.widthAnchor.constraint(equalToConstant: 470).isActive = true
    }

    private func button(_ title: String, _ action: Selector) {
        let control = SpaceKeyboardButton(title: title, target: self, action: action)
        control.setAccessibilityLabel(title)
        content.addArrangedSubview(control)
    }

    private func render() {
        let focusWasInContent = (window?.firstResponder as? NSView).map { $0.isDescendant(of: content) } == true
        Motion.crossFadeContents(of: content, duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade)
        content.arrangedSubviews.forEach { content.removeArrangedSubview($0); $0.removeFromSuperview() }
        // Rows are 470 wide: give the frame-based stack its width and room before adding
        // them, then fit the height below (it logged unsatisfiable constraints at zero size).
        content.setFrameSize(NSSize(width: 470, height: 10_000))
        stepButtons.forEach {
            guard let entry = Step(rawValue: $0.tag) else { return }
            let current = entry == step
            let completed = completedSteps.contains(entry)
            let marker = completed ? "✓" : "\(entry.rawValue + 1)."
            $0.attributedTitle = NSAttributedString(string: "\(marker) \(entry.title)", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: current ? .semibold : .regular),
                .foregroundColor: current ? NSColor.labelColor : NSColor.secondaryLabelColor
            ])
            $0.setAccessibilitySelected(current)
            $0.setAccessibilityValue(completed ? "Completed" : (current ? "Current step" : ""))
        }
        continueButton.title = step == .done ? "Done" : "Continue"
        continueButton.action = step == .done ? #selector(finish) : #selector(nextStep)
        continueButton.setAccessibilityLabel(continueButton.title)
        continueButton.setAccessibilityIdentifier(step == .done ? "moveToRain.done" : "moveToRain.continue")
        switch step {
        case .defaultBrowser:
            label("Make Rain your default browser", heading: true)
            label(service.isDefault() ? "Rain is your default browser." : "Open web links in Rain.")
            if let defaultMessage { label(defaultMessage) }
            button("Make Default…", #selector(makeDefault))
        case .library:
            label("Bring your tabs, bookmarks and history", heading: true)
            label("Choose the browser you're moving from: bookmarks and history from any browser, and tabs from Arc. Rain shows what comes over before it adds anything.")
            button("Import From Browser…", #selector(chooseLibrary))
            if let libraryResult { label(libraryResult) }
        case .passwords:
            label("Bring your passwords", heading: true)
            let picker = SpaceKeyboardPopUpButton()
            picker.addItems(withTitles: PasswordImportSource.allCases.map(\.rawValue))
            picker.selectItem(withTitle: source.rawValue)
            picker.target = self
            picker.action = #selector(selectSource(_:))
            picker.setAccessibilityLabel("Password source")
            content.addArrangedSubview(picker)
            label(source.instructions)
            if source == .apple { button("Open Passwords", #selector(openPasswords)) }
            label("Choose the exported CSV or Safari ZIP. Only passwords are imported. The export file isn't encrypted; move it to the Trash when you're finished.")
            button("Choose Export File…", #selector(choosePasswords))
        case .passkeys:
            label("Your passkeys stay where they are", heading: true)
            label("Passkeys stay in iCloud Keychain or your password manager. They don't need to be imported.")
            label(PasskeyAvailability.isAvailable
                  ? "You can use your existing passkeys to sign in to websites in Rain."
                  : "Passkey sign-in isn't available in this version of Rain.")
        case .done:
            label("You're ready to browse", heading: true)
            label(service.isDefault() ? "Rain is your default browser." : "Rain isn't your default browser.")
            if let libraryResult { label(libraryResult) }
            // Only a result that brought passwords: a failure or an empty file was already
            // reported in its alert, and means nothing under "You're ready to browse".
            if let passwordSummary, passwordSummary.failure == nil,
               passwordSummary.added + passwordSummary.updated + passwordSummary.unchanged > 0 {
                label(passwordSummary.text)
            }
        }
        content.setFrameSize(NSSize(width: 470, height: content.fittingSize.height))
        content.scroll(.zero)
        window?.recalculateKeyViewLoop()
        if focusWasInContent {
            let first = content.arrangedSubviews.first(where: {
                guard let control = $0 as? NSControl else { return false }
                return control.acceptsFirstResponder && control.isEnabled && control.action != nil
            })
            window?.makeFirstResponder(first ?? continueButton)
        }
    }

    @objc private func nextStep() {
        completedSteps.insert(step)
        step = Step(rawValue: step.rawValue + 1) ?? .done
        render()
    }
    @objc private func finish() { window?.performClose(nil) }
    @objc private func selectSource(_ sender: NSPopUpButton) {
        source = PasswordImportSource.allCases[sender.indexOfSelectedItem]
        render()
    }
    @objc private func chooseLibrary() { importLibrary() }
    @objc private func choosePasswords() { if let window { passwords.chooseExportFile(parent: window) } }
    @objc private func openPasswords() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Passwords") else {
            showMessage("Passwords couldn't be opened.")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            if error != nil { Task { @MainActor in self?.showMessage("Passwords couldn't be opened.") } }
        }
    }
    @objc private func makeDefault() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await service.makeDefault()
                defaultMessage = service.isDefault() ? nil : "The default browser wasn't changed."
            } catch { defaultMessage = "The default browser couldn't be changed in this build. You can choose Rain in System Settings ▸ Desktop & Dock." }
            render()
        }
    }
    private func showMessage(_ message: String) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }
}

private final class MoveToRainContentStack: NSStackView {
    override var isFlipped: Bool { true }
}
