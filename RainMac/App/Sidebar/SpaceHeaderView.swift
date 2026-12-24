// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The current space name, with a menu chevron on hover.
/// Double-click and the menu rename the space.
@MainActor
final class SpaceHeaderView: NSView {
    var onCommitRename: ((String) -> Void)?
    var menuProvider: (() -> NSMenu)?

    private let nameField = NSTextField(labelWithString: "")
    private let editor = ChromeBarField()
    private let chevron = ChromeButton()
    private var heightLock: NSLayoutConstraint!
    private var hovering = false
    private var keyboardFocused = false
    private var accessibilityFocused = false
    private var showsMenu = true
    private var canRename = false
    private var isPrivate = false
    private var editing = false
    private var appliedAppearance = ""
    /// Commit's resign and Escape both end editing. Either one must not commit twice.
    private var suppressEndEditing = false

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: ChromeTokens.Arc.headerRow)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        nameField.font = .systemFont(ofSize: ChromeTokens.Arc.headerFontSize, weight: .semibold)
        nameField.textColor = .secondaryLabelColor
        nameField.lineBreakMode = .byTruncatingTail
        nameField.drawsBackground = false
        // The small field in the header's own type, so the name keeps its size (`mac-controls` D6h).
        editor.useSmallFieldLook(font: .systemFont(ofSize: ChromeTokens.Arc.headerFontSize, weight: .semibold))
        editor.isHidden = true
        editor.delegate = self
        editor.identifier = NSUserInterfaceItemIdentifier("spaceHeader.rename")
        editor.setAccessibilityLabel("Session name")
        chevron.zone = .column
        chevron.isBordered = false
        chevron.setButtonType(.momentaryPushIn)
        chevron.image = SidebarSymbol.image("chevron.down", size: .inline, description: "Session Menu")
        chevron.imagePosition = .imageOnly
        chevron.imageScaling = .scaleProportionallyDown
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.target = self
        chevron.action = #selector(openMenu(_:))
        chevron.toolTip = "Session Menu"
        chevron.setAccessibilityLabel("Session Menu")
        chevron.identifier = NSUserInterfaceItemIdentifier("spaceHeader.menu")
        chevron.refusesFirstResponder = false
        chevron.onFocusChange = { [weak self] in self?.updateChevronVisibility() }
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameField)
        addSubview(editor)
        addSubview(chevron)
        setAccessibilityIdentifier("spaceHeader")
        setAccessibilityElement(true)
        if #available(macOS 26, *) {
            setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        } else {
            setAccessibilityRole(.group)
            setAccessibilityRoleDescription("Heading")
        }
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        heightLock = heightAnchor.constraint(equalToConstant: ChromeTokens.Arc.headerRow)
        heightLock.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SpaceHeaderView is created in code")
    }

    func apply(
        name: String,
        symbol: String,
        colorName: String,
        collapsed: Bool,
        canRename: Bool,
        isPrivate: Bool = false,
        showsMenu: Bool = true
    ) {
        let nextAppearance = [name, symbol, colorName, String(isPrivate)].joined(separator: "|")
        if !appliedAppearance.isEmpty, appliedAppearance != nextAppearance {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        appliedAppearance = nextAppearance
        self.showsMenu = showsMenu
        self.canRename = canRename
        self.isPrivate = isPrivate
        setAccessibilityIdentifier(isPrivate ? "privateHeader" : "spaceHeader")
        if !editing {
            editor.stringValue = name
        }
        nameField.stringValue = name
        nameField.textColor = isPrivate ? ChromeTokens.privateTint : (showsMenu ? SpaceTint.color(named: colorName) : .labelColor)
        nameField.isHidden = editing
        updateChevronVisibility()
        setAccessibilityLabel(name)
        toolTip = name
        if heightLock.constant != ChromeTokens.Arc.headerRow {
            heightLock.constant = ChromeTokens.Arc.headerRow
            invalidateIntrinsicContentSize()
        }
        needsLayout = true
        needsDisplay = true
    }

    override var isOpaque: Bool { false }

    override func layout() {
        super.layout()
        let side = ChromeTokens.Arc.rowControlHit
        let titleX = ChromeTokens.Arc.headerTextX - 2 // NSTextField adds two points of text padding.
        let labelHeight = nameField.intrinsicContentSize.height
        let titleFrame = NSRect(x: titleX, y: (bounds.height - labelHeight) / 2,
            width: max(0, bounds.width - titleX - 36), height: labelHeight)
        nameField.frame = titleFrame
        // The field fills the 24 pt row, its text where the label's is, and runs to the row inset
        // as a folder's does (the chevron hides while editing).
        let labelTextX = titleFrame.minX + (nameField.cell?.drawingRect(forBounds: nameField.bounds).minX ?? 2)
        let editorX = editor.frameX(forDrawingRectAt: labelTextX, height: bounds.height)
        editor.frame = NSRect(x: editorX, y: 0, width: max(0, bounds.width - ChromeTokens.Arc.rowInset - editorX),
                              height: bounds.height)
        updateChevronVisibility()
        chevron.frame = NSRect(x: min(titleX + (nameField.cell?.cellSize.width ?? 0) + 4, bounds.width - 32),
            y: (bounds.height - side) / 2, width: side, height: side)
        if nameField.isHidden != editing { nameField.isHidden = editing }
        if editor.isHidden != !editing { editor.isHidden = !editing }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }

    private func updateChevronVisibility() {
        let focused = keyboardFocused || chevron.hasKeyboardFocus || accessibilityFocused
        chevron.isHidden = isPrivate || !showsMenu || editing || !(hovering || focused)
    }

    override var acceptsFirstResponder: Bool { !isPrivate && showsMenu && !editing }

    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder else { return false }
        keyboardFocused = true
        updateChevronVisibility()
        return true
    }

    override func resignFirstResponder() -> Bool {
        keyboardFocused = false
        updateChevronVisibility()
        return true
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        accessibilityFocused = focused
        super.setAccessibilityFocused(focused)
        updateChevronVisibility()
    }

    override func accessibilityPerformPress() -> Bool {
        guard !isPrivate, showsMenu else { return false }
        openMenu(chevron)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            openMenu(chevron)
            return
        }
        super.keyDown(with: event)
    }

    func beginEditing() {
        guard canRename else { return }
        editing = true
        editor.stringValue = nameField.stringValue
        swapRenameChrome(editing: true)
        window?.makeFirstResponder(editor)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            beginEditing()
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isPrivate, showsMenu else { return nil }
        return menuProvider?()
    }

    @objc private func openMenu(_ sender: NSButton) {
        guard !isPrivate, showsMenu, let menu = menuProvider?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    private func commitEditing() {
        guard editing else { return }
        let name = editor.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        suppressEndEditing = true
        editing = false
        editor.stringValue = nameField.stringValue
        swapRenameChrome(editing: false)
        window?.makeFirstResponder(nil)
        suppressEndEditing = false
        guard !name.isEmpty else { return }
        onCommitRename?(name)
    }

    func cancelEditing() {
        guard editing else { return }
        suppressEndEditing = true
        editing = false
        editor.stringValue = nameField.stringValue
        swapRenameChrome(editing: false)
        window?.makeFirstResponder(nil)
        suppressEndEditing = false
    }

    /// Model visibility flips immediately so callers can read `isHidden`. The pixels cross-fade.
    private func swapRenameChrome(editing: Bool) {
        let changed = nameField.isHidden != editing || editor.isHidden == editing
        if changed {
            wantsLayer = true
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        nameField.isHidden = editing
        editor.isHidden = !editing
        needsLayout = true
    }
}

extension SpaceHeaderView: NSTextFieldDelegate {
    func controlTextDidEndEditing(_ obj: Notification) {
        guard editing, !suppressEndEditing else { return }
        commitEditing()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitEditing()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelEditing()
            return true
        }
        return false
    }
}
