// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// What the sidebar's New Space page submits. An empty name is already the
/// fallback "Session N" for the chosen profile.
struct NewSpaceDraft: Equatable {
    var name: String
    var profileID: UUID
    var symbol: String
    var color: String
}

/// Sidebar page for a new space: symbol, name, colors, and Create. No window chrome.
@MainActor
final class SidebarNewSpacePage: NSView, NSTextFieldDelegate {
    var onCreate: ((NewSpaceDraft) -> Void)?
    var onCancel: (() -> Void)?

    private let symbolButton = SpaceKeyboardButton()
    private let nameField = ChromeBarField()
    private let colors: SpaceColorSwatchRow
    private let profilePopup = SpaceKeyboardPopUpButton()
    private let profileRow = NSStackView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    /// The pick bar's naming pair (`mac-controls` D6h): Return and Escape act from anywhere on
    /// the page (`SidebarViewController.handleEditorKey`), so the caps hold.
    private let createButton = ChromeBarButton(title: "Create", key: "↩")
    private let cancelButton = ChromeBarButton(title: "Cancel", key: "esc")
    private let buttons = KeyCapPairRow()
    private var symbolPopover: NSPopover?
    private var displayObserver: NSObjectProtocol?
    private var profiles: [BrowserProfile] = []
    private var profileIDs: [UUID] = []
    private var suggestedName: (UUID) -> String = { _ in "Session 1" }
    private var symbol = SpacePalette.defaultSymbol
    private var colorName = SpacePalette.defaultColor
    private var busy = false
    private var appliedMark = ""
    /// One token per profile-row or error-label fade, so an older hide cannot cover a newer show.
    private var chromeTargets: [ObjectIdentifier: Bool] = [:]
    private var chromeSerial = MotionGeneration()
    private var chromeTokens: [ObjectIdentifier: Int] = [:]

    override init(frame frameRect: NSRect) {
        colors = SpaceColorSwatchRow(selected: SpacePalette.defaultColor)
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityIdentifier("newSpace.page")
        setAccessibilityLabel("New Session")

        symbolButton.isBordered = false
        symbolButton.imagePosition = .imageOnly
        symbolButton.imageScaling = .scaleProportionallyDown
        symbolButton.target = self
        symbolButton.action = #selector(showSymbols(_:))
        symbolButton.identifier = NSUserInterfaceItemIdentifier("newSpace.symbol")
        symbolButton.setAccessibilityLabel("Symbol")
        symbolButton.toolTip = "Symbol"
        symbolButton.refusesFirstResponder = false
        symbolButton.wantsLayer = true
        symbolButton.layer?.cornerRadius = ChromeTokens.Control.radius
        symbolButton.layer?.cornerCurve = .continuous

        nameField.placeholderString = "Session name"
        nameField.stringValue = ""
        nameField.useSmallFieldLook()
        nameField.delegate = self
        nameField.usesSingleLineMode = true
        nameField.lineBreakMode = .byTruncatingTail
        nameField.cell?.wraps = false
        nameField.cell?.isScrollable = true
        nameField.identifier = NSUserInterfaceItemIdentifier("newSpace.name")
        nameField.setAccessibilityLabel("Session name")
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        colors.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        colors.setContentHuggingPriority(.defaultLow, for: .horizontal)
        colors.onPick = { [weak self] name in
            self?.pickColor(name)
        }
        let colorScroll = NSScrollView()
        colorScroll.drawsBackground = false
        colorScroll.borderType = .noBorder
        colorScroll.hasHorizontalScroller = true
        colorScroll.autohidesScrollers = true
        colorScroll.scrollerStyle = .overlay
        colorScroll.verticalScrollElasticity = .none
        colorScroll.documentView = colors
        colorScroll.contentView.drawsBackground = false
        colorScroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        colors.translatesAutoresizingMaskIntoConstraints = false
        let colorWidth = colors.widthAnchor.constraint(equalTo: colorScroll.contentView.widthAnchor)
        colorWidth.priority = .defaultLow
        NSLayoutConstraint.activate([
            colorWidth,
            colors.widthAnchor.constraint(greaterThanOrEqualToConstant:
                colors.intrinsicContentSize.height * CGFloat(colors.keyboardChoices.count)),
            colors.heightAnchor.constraint(equalTo: colorScroll.contentView.heightAnchor),
            colors.leadingAnchor.constraint(equalTo: colorScroll.contentView.leadingAnchor),
            colors.topAnchor.constraint(equalTo: colorScroll.contentView.topAnchor),
        ])

        profilePopup.target = self
        profilePopup.action = #selector(profileChanged(_:))
        profilePopup.identifier = NSUserInterfaceItemIdentifier("newSpace.profile")
        profilePopup.setAccessibilityLabel("Profile")
        profilePopup.cell?.lineBreakMode = .byTruncatingTail
        profilePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let profileLabel = NSTextField(labelWithString: "Profile")
        profileLabel.font = .systemFont(ofSize: ChromeTokens.Control.fontLabel)
        profileLabel.textColor = .secondaryLabelColor
        profileRow.orientation = .horizontal
        profileRow.alignment = .centerY
        profileRow.spacing = ChromeTokens.space8
        profileRow.addArrangedSubview(profileLabel)
        profileRow.addArrangedSubview(profilePopup)

        errorLabel.font = .systemFont(ofSize: ChromeTokens.Control.fontDetail)
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 3
        errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        errorLabel.isHidden = true
        errorLabel.identifier = NSUserInterfaceItemIdentifier("newSpace.error")

        createButton.isPrimary = true
        createButton.keyEquivalent = "\r"
        createButton.target = self
        createButton.action = #selector(create(_:))
        createButton.identifier = NSUserInterfaceItemIdentifier("newSpace.create")
        createButton.setAccessibilityLabel("Create Session")
        createButton.toolTip = "Create Session (↩)"

        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        cancelButton.identifier = NSUserInterfaceItemIdentifier("newSpace.cancel")
        cancelButton.setAccessibilityLabel("Cancel")
        cancelButton.toolTip = "Cancel (esc)"
        // The hidden page must not outvote the split item's width holding priority; a squeezed
        // button drops its cap.
        for button in [cancelButton, createButton] {
            button.takesKeyboardFocus = true
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }


        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = ChromeTokens.Control.gap
        buttons.distribution = .gravityAreas
        buttons.setViews([cancelButton, createButton], in: .trailing)
        buttons.pair = [cancelButton, createButton]
        for button in [cancelButton, createButton] { button.setContentHuggingPriority(.defaultHigh, for: .horizontal) }

        let top = NSStackView(views: [symbolButton, nameField])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = ChromeTokens.space8

        let heading = NSTextField(labelWithString: "New Session")
        heading.font = .systemFont(ofSize: ChromeTokens.Control.fontLabel, weight: .semibold)
        let stack = NSStackView(views: [heading, top, colorScroll, profileRow, errorLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = ChromeTokens.space12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let inset = ChromeTokens.Arc.rowInset
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: ChromeTokens.space16),

            symbolButton.widthAnchor.constraint(equalToConstant: ChromeTokens.formSwatch),
            symbolButton.heightAnchor.constraint(equalToConstant: ChromeTokens.formSwatch),
            nameField.heightAnchor.constraint(equalToConstant: ChromeTokens.formSwatch),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor),
            colorScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            colorScroll.heightAnchor.constraint(equalToConstant: ChromeTokens.formSwatch),
            profileRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        // Keep both actions in the native Tab chain.
        createButton.refusesFirstResponder = false
        cancelButton.refusesFirstResponder = false
        applyMark()
    }

    deinit {
        if let displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayObserver) }
    }

    override func draw(_ dirtyRect: NSRect) {
        if SidebarAppearance.reduceTransparency {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
        }
        super.draw(dirtyRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SidebarNewSpacePage is created in code")
    }

    func configure(
        profiles: [BrowserProfile],
        currentProfileID: UUID,
        suggestedName: @escaping (UUID) -> String
    ) {
        let listed = profiles.isEmpty
            ? [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")]
            : profiles
        self.profiles = listed
        self.suggestedName = suggestedName
        profileIDs = listed.map(\.id)
        profilePopup.removeAllItems()
        for profile in listed {
            profilePopup.addItem(withTitle: profile.name)
        }
        let current = profileIDs.firstIndex(of: currentProfileID) ?? 0
        profilePopup.selectItem(at: current)
        setChromeVisible(profileRow, listed.count >= 2)
        symbol = SpacePalette.defaultSymbol
        let profileColor = listed.indices.contains(current) ? listed[current].color : SpacePalette.defaultColor
        colorName = SpacePalette.colors.contains { $0.name == profileColor } ? profileColor : SpacePalette.defaultColor
        nameField.stringValue = ""
        errorLabel.stringValue = ""
        setChromeVisible(errorLabel, false)
        busy = false
        createButton.isEnabled = true
        applyMark()
    }

    func focusName() {
        guard let window else { return }
        let order: [NSView] = [nameField, symbolButton] + colors.keyboardChoices
            + (profiles.count > 1 ? [profilePopup] : []) + [cancelButton, createButton]
        for (index, control) in order.enumerated() {
            control.nextKeyView = order[(index + 1) % order.count]
        }
        window.makeFirstResponder(nameField)
    }

    func showError(_ error: Error) {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if !errorLabel.isHidden {
            Motion.crossFadeContents(of: errorLabel, duration: Motion.crossFades(errorLabel) ? Motion.reduced : Motion.crossFade)
        }
        errorLabel.stringValue = text
        setChromeVisible(errorLabel, true)
        busy = false
        createButton.isEnabled = true
    }

    func setBusy(_ busy: Bool) {
        self.busy = busy
        createButton.isEnabled = !busy
    }

    var isSymbolPopoverShown: Bool { symbolPopover?.isShown == true }

    func closeSymbolPopover() {
        guard let popover = symbolPopover else { return }
        symbolPopover = nil
        if Motion.reduceMotion, let content = popover.contentViewController?.view {
            SidebarMotion.fade(content, to: 0, duration: Motion.reduced) { popover.performClose(nil) }
        } else {
            popover.performClose(nil)
        }
    }

    func submitFromKeyboard() { create(nil) }

    func cancelFromKeyboard() { cancel(nil) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyMark()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        applyMark()
    }

    func controlTextDidChange(_ obj: Notification) {
        setChromeVisible(errorLabel, false)
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            create(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancel(nil)
            return true
        }
        return false
    }

    private func pickColor(_ name: String) {
        guard SpacePalette.colors.contains(where: { $0.name == name }) else { return }
        colorName = name
        applyMark()
    }

    private func applyMark() {
        let mark = symbol + "|" + colorName
        if !appliedMark.isEmpty, appliedMark != mark {
            Motion.crossFadeContents(of: symbolButton, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            Motion.crossFadeContents(of: colors, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        appliedMark = mark
        if colors.selected != colorName { colors.selected = colorName }
        let tint = SpaceTint.color(named: colorName)
        symbolButton.image = SidebarSymbol.image(symbol, pointSize: 16, description: "Symbol")
        symbolButton.contentTintColor = tint
        symbolButton.effectiveAppearance.performAsCurrentDrawingAppearance {
            symbolButton.layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor
        }
        // The default action follows the system accent; the space keeps its own mark.
    }

    private func selectedProfileID() -> UUID {
        let index = profilePopup.indexOfSelectedItem
        if profileIDs.indices.contains(index) { return profileIDs[index] }
        return profileIDs.first ?? BrowserProfile.personalID
    }

    /// Empty and whitespace names fall back to "Session N". A too-long name stays on the page.
    private func makeDraft() -> NewSpaceDraft? {
        let typed = (nameField.currentEditor()?.string ?? nameField.stringValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.count > BrowserLibraryStore.maximumTabGroupNameLength {
            showError(TabGroupError.invalidName)
            return nil
        }
        let profileID = selectedProfileID()
        let name = typed.isEmpty ? suggestedName(profileID) : typed
        return NewSpaceDraft(name: name, profileID: profileID, symbol: symbol, color: colorName)
    }

    @objc private func profileChanged(_ sender: Any?) {
        setChromeVisible(errorLabel, false)
    }

    @objc private func showSymbols(_ sender: Any?) {
        let grid = SpaceSymbolGrid(selected: symbol, tintName: colorName)
        grid.onPick = { [weak self] name in
            guard let self else { return }
            self.symbol = name
            self.applyMark()
            self.closeSymbolPopover()
        }
        let pad: CGFloat = ChromeTokens.space8
        let host = NSView()
        Motion.setFrame(host, NSRect(
            x: 0, y: 0,
            width: grid.intrinsicContentSize.width + pad * 2,
            height: grid.intrinsicContentSize.height + pad * 2
        ))
        Motion.setFrame(grid, Motion.inset(host.bounds, dx: pad, dy: pad))
        grid.autoresizingMask = [.width, .height]
        host.addSubview(grid)
        let controller = NSViewController()
        controller.view = host
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !Motion.reduceMotion
        popover.contentViewController = controller
        popover.contentSize = host.frame.size
        symbolPopover = popover
        popover.show(relativeTo: symbolButton.bounds, of: symbolButton, preferredEdge: .maxY)
        if Motion.reduceMotion {
            host.wantsLayer = true
            host.alphaValue = 0
            SidebarMotion.fade(host, to: 1, duration: Motion.reduced)
        }
    }

    private func setChromeVisible(_ view: NSView, _ visible: Bool) {
        let id = ObjectIdentifier(view)
        guard chromeTargets[id] != visible else { return }
        chromeTargets[id] = visible
        let token = chromeSerial.next()
        chromeTokens[id] = token
        let plays = Motion.animates(view) || Motion.crossFades(view)
        if !plays {
            view.isHidden = !visible
            view.alphaValue = 1
            return
        }
        view.wantsLayer = true
        if visible {
            let wasHidden = view.isHidden
            view.isHidden = false
            if wasHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                view.layer?.removeAnimation(forKey: "sidebarFade")
                view.layer?.opacity = 0
                view.alphaValue = 0
                CATransaction.commit()
            }
            SidebarMotion.fade(view, to: 1, duration: SidebarMotion.opacityDuration(for: view, preferred: Motion.crossFade))
            return
        }
        if view.isHidden { return }
        SidebarMotion.fade(view, to: 0, duration: SidebarMotion.opacityDuration(for: view, preferred: Motion.crossFade)) { [weak self, weak view] in
            guard let self, let view, self.chromeTokens[id] == token else { return }
            view.isHidden = true
            view.alphaValue = 1
        }
    }

    @objc private func cancel(_ sender: Any?) {
        guard !busy else { return }
        closeSymbolPopover()
        onCancel?()
    }

    @objc private func create(_ sender: Any?) {
        guard !busy, let draft = makeDraft() else { return }
        closeSymbolPopover()
        busy = true
        createButton.isEnabled = false
        onCreate?(draft)
    }
}

/// Cancel and Create, both caps or neither (`mac-controls` D6h): where the row has no room
/// for both, the pair drops them together, so neither title is cut (the sidebar's narrowest).
private final class KeyCapPairRow: NSStackView {
    var pair: [ChromeBarButton] = []

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let needed = pair.reduce(0) { $0 + $1.widthWithKey } + spacing * CGFloat(max(0, pair.count - 1))
        let hide = newSize.width > 0 && newSize.width < needed - 0.5
        for button in pair where button.hidesKey != hide { button.hidesKey = hide }
    }
}
