// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The question an agent's first call puts to the owner (mac-agent-bridge D3): a floating
/// panel that never becomes key, so the owner's typing stays where it was and Rain stays
/// in the background. Only a fresh mouse click on Allow or Don't Allow answers it.
@MainActor
final class AgentConsentPresenter: AgentConsentPresenting {
    /// A click this soon after the panel appears is not taken as an answer.
    static let settle: TimeInterval = 0.7

    func ask(_ request: AgentConsentRequest, answer: @escaping @MainActor (AgentConsentAnswer?) -> Void) -> () -> Void {
        let controller = AgentConsentPanelController(request: request, answer: answer)
        controller.show()
        return { [weak controller] in controller?.dismiss() }
    }
}

/// A hand-over (mac-agent-bridge D19): the same kind of panel, answered the same way.
extension AgentConsentPresenter: AgentHandOverPresenting {
    func offer(_ handOver: AgentHandOver, profileName: String?, answer: @escaping @MainActor (Bool) -> Void) -> () -> Void {
        let controller = AgentHandOverPanelController(handOver: handOver, profileName: profileName, answer: answer)
        controller.show()
        return { [weak controller] in controller?.dismiss() }
    }
}

private final class AgentConsentPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A button that takes the first click in a window that is never key.
private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class AgentConsentPanelController: NSObject {
    private static var showing: [AgentConsentPanelController] = []

    private let request: AgentConsentRequest
    private let answer: @MainActor (AgentConsentAnswer?) -> Void
    private let panel: AgentConsentPanel
    private let ownSession = FirstClickButton(radioButtonWithTitle: "Its own session", target: nil, action: nil)
    private let myTabs = FirstClickButton(radioButtonWithTitle: "Its own session and my tabs", target: nil, action: nil)
    private let remember = FirstClickButton(checkboxWithTitle: "Always allow", target: nil, action: nil)
    private let allow = FirstClickButton(title: "Allow", target: nil, action: nil)
    private let deny = FirstClickButton(title: "Don’t Allow", target: nil, action: nil)
    private var shownAt: TimeInterval = 0
    /// When the mouse last went down in this panel: a click only counts if its press, too,
    /// came after the panel settled.
    private var lastMouseDown: TimeInterval = 0
    private var monitor: Any?
    private var done = false

    init(request: AgentConsentRequest, answer: @escaping @MainActor (AgentConsentAnswer?) -> Void) {
        self.request = request
        self.answer = answer
        panel = AgentConsentPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityIdentifier("agentConsent.panel")
        build()
    }

    private func build() {
        let registration = request.registration
        let title = NSTextField(wrappingLabelWithString: request.upgrade
            ? "\(registration.label) wants to use your tabs"
            : "\(registration.label) wants to use Rain")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        var lines: [String] = []
        if let launcher = request.launcherName, let path = request.launcherPath {
            lines.append("Started by \(launcher) (\((path as NSString).abbreviatingWithTildeInPath))")
        } else {
            lines.append("Rain can't tell which program started it.")
        }
        if let client = Self.plain(request.clientName), !client.isEmpty { lines.append("It calls itself “\(client)”.") }
        let detail = NSTextField(wrappingLabelWithString: lines.joined(separator: "\n"))
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        let profile = request.profileName.map { "profile “\($0)”" } ?? "your profile"
        var ownWords = "It works in tabs of its own in \(profile), signed in to the sites you're signed in to there."
        if request.testsLocalSites {
            ownWords += " It can also test web apps running on this Mac, in test tabs that don't have your sign-ins."
        }
        let tabsWords = "With your tabs, it can also read the tabs you have open in \(profile), and click and type in ones you aren't looking at. It's asked every time."
        let never = "It never sees private windows or what password, card and one-time-code fields hold."
        let explain = NSTextField(wrappingLabelWithString: request.upgrade
            ? "It works in its own session now. \(tabsWords) \(never)"
            : "\(ownWords) \(tabsWords) \(never)")
        explain.font = .systemFont(ofSize: 11)
        explain.textColor = .secondaryLabelColor

        ownSession.state = .on
        ownSession.target = self
        ownSession.action = #selector(scopeChanged)
        myTabs.target = self
        myTabs.action = #selector(scopeChanged)
        if request.upgrade {
            // Only the owner's tabs are asked about; the agent keeps its own session either way.
            myTabs.state = .on
            ownSession.isHidden = true
            myTabs.isHidden = true
            remember.isHidden = true
        }
        remember.target = self
        remember.action = #selector(rememberChanged(_:))
        remember.isEnabled = request.canRemember
        remember.toolTip = request.canRemember
            ? "Rain recognises it by the program that started it and where that is installed, for 30 days or until 7 days unused."
            : "Rain can only remember Claude Code or Codex started directly by their own program."
        allow.target = self
        allow.action = #selector(choose(_:))
        deny.target = self
        deny.action = #selector(choose(_:))
        allow.setAccessibilityIdentifier("agentConsent.allow")
        deny.setAccessibilityIdentifier("agentConsent.deny")
        // No key equivalents: the panel never takes the keyboard, and Return must not answer.
        allow.keyEquivalent = ""
        deny.keyEquivalent = ""

        let buttons = NSStackView(views: [NSView(), deny, allow])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let stack = NSStackView(views: [title, detail, ownSession, myTabs, remember, explain, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 18, bottom: 16, right: 18)
        stack.setCustomSpacing(12, after: detail)
        stack.setCustomSpacing(14, after: explain)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 380),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])
        panel.contentView = content
    }

    func show() {
        Self.showing.append(self)
        panel.layoutIfNeeded()
        let size = panel.contentView?.fittingSize ?? NSSize(width: 380, height: 220)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(NSRect(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 16,
                              width: size.width, height: size.height), display: true)
        // Ordered in without activating Rain: the owner's app keeps the keyboard.
        panel.orderFrontRegardless()
        shownAt = ProcessInfo.processInfo.systemUptime
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, event.window === self.panel { self.lastMouseDown = event.timestamp }
            return event
        }
    }

    func dismiss() {
        guard !done else { return }
        done = true
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        panel.orderOut(nil)
        Self.showing.removeAll { $0 === self }
    }

    /// A press and release by hand, on `control`, both after the panel settled.
    private func isOwnersClick(on control: NSView) -> Bool {
        let settled = shownAt + AgentConsentPresenter.settle
        return lastMouseDown > settled && AgentRules.isClick(NSApp.currentEvent, on: control, in: panel, after: settled)
    }

    /// The client's own name, shown small: one line of plain text.
    static func plain(_ text: String?) -> String? {
        guard let text else { return nil }
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: false
            default: true
            }
        }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(40).description
    }

    @objc private func scopeChanged() {
        remember.isEnabled = request.canRemember && ownSession.state == .on
        if ownSession.state != .on { remember.state = .off }
    }

    @objc private func rememberChanged(_ sender: NSButton) {
        // Ticked only by hand, like the answer itself.
        guard isOwnersClick(on: sender) else {
            sender.state = sender.state == .on ? .off : .on
            NSSound.beep()
            return
        }
    }

    @objc private func choose(_ sender: NSButton) {
        // Only a real click, on this button, after the panel settled. A press through
        // Accessibility arrives without a mouse event and is refused.
        guard !done, isOwnersClick(on: sender) else {
            NSSound.beep()
            return
        }
        // "My tabs" is never remembered (D4, D22).
        let scope: AgentBridge.Scope = myTabs.state == .on ? .myTabs : .ownSession
        let result = sender === allow
            ? AgentConsentAnswer(scope: scope, remember: scope == .ownSession && request.canRemember && remember.state == .on)
            : nil
        dismiss()
        answer(result)
    }
}

/// "Claude Code has a page for you": the site and the agent's note, with Open Beside and
/// Later. Everything shown comes from Rain's own state but the note, which is plain text
/// on one line, quoted and attributed.
@MainActor
private final class AgentHandOverPanelController: NSObject {
    private static var showing: [AgentHandOverPanelController] = []

    private let handOver: AgentHandOver
    private let profileName: String?
    private let answer: @MainActor (Bool) -> Void
    private let panel: AgentConsentPanel
    private let open = FirstClickButton(title: "Open Beside", target: nil, action: nil)
    private let later = FirstClickButton(title: "Later", target: nil, action: nil)
    private var shownAt: TimeInterval = 0
    private var lastMouseDown: TimeInterval = 0
    private var monitor: Any?
    private var done = false

    init(handOver: AgentHandOver, profileName: String?, answer: @escaping @MainActor (Bool) -> Void) {
        self.handOver = handOver
        self.profileName = profileName
        self.answer = answer
        panel = AgentConsentPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 160),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityIdentifier("agentHandOver.panel")
        build()
    }

    private func build() {
        let agent = handOver.agent
        let title = NSTextField(wrappingLabelWithString: "\(agent) has a page for you")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        let site = handOver.host.isEmpty ? "A page" : handOver.host
        let detail = NSTextField(wrappingLabelWithString: profileName.map { "\(site), in profile “\($0)”" } ?? site)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        let said = handOver.note.isEmpty
            ? (handOver.reason == .help ? "It needs you to do a step there." : "It's done and wants you to check it.")
            : "\(agent) says: “\(handOver.note)”"
        let note = NSTextField(wrappingLabelWithString: said)
        note.font = .systemFont(ofSize: 13)
        let explain = NSTextField(wrappingLabelWithString: "Open Beside puts the page next to your current tab. It's yours from then on: the agent can't touch it again.")
        explain.font = .systemFont(ofSize: 11)
        explain.textColor = .secondaryLabelColor

        open.target = self
        open.action = #selector(choose(_:))
        later.target = self
        later.action = #selector(choose(_:))
        open.setAccessibilityIdentifier("agentHandOver.open")
        later.setAccessibilityIdentifier("agentHandOver.later")
        // No key equivalents: the panel never takes the keyboard, and Return must not answer.
        open.keyEquivalent = ""
        later.keyEquivalent = ""

        let buttons = NSStackView(views: [NSView(), later, open])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let stack = NSStackView(views: [title, detail, note, explain, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 18, bottom: 16, right: 18)
        stack.setCustomSpacing(12, after: detail)
        stack.setCustomSpacing(14, after: explain)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 380),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])
        panel.contentView = content
    }

    func show() {
        Self.showing.append(self)
        panel.layoutIfNeeded()
        let size = panel.contentView?.fittingSize ?? NSSize(width: 380, height: 180)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(NSRect(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 16,
                              width: size.width, height: size.height), display: true)
        // Ordered in without activating Rain: the owner's app keeps the keyboard.
        panel.orderFrontRegardless()
        shownAt = ProcessInfo.processInfo.systemUptime
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, event.window === self.panel { self.lastMouseDown = event.timestamp }
            return event
        }
    }

    func dismiss() {
        guard !done else { return }
        done = true
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        panel.orderOut(nil)
        Self.showing.removeAll { $0 === self }
    }

    @objc private func choose(_ sender: NSButton) {
        // Only a real click, on this button, after the panel settled: nothing an agent or a
        // page sends can open a page in the owner's window.
        let settled = shownAt + AgentConsentPresenter.settle
        guard !done, lastMouseDown > settled, AgentRules.isClick(NSApp.currentEvent, on: sender, in: panel, after: settled) else {
            NSSound.beep()
            return
        }
        let opens = sender === open
        dismiss()
        answer(opens)
    }
}
