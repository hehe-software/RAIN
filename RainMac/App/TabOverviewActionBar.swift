// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Tab Overview's actions bar (`mac-tab-selection` D5), a capsule bar of capsule buttons that
/// show their keys (`mac-controls`). The count, then the primary, then the other actions in order
/// (Move, New, Split), a hairline, then Close and Clear:
/// - Nothing selected: "Double-click to open · Select All ⌥A"; with a search typed, the primary
///   "Select N Matches ⌥A".
/// - One card: "1 tab · Open ↩ · Move to Session… ⌥M · New Session… ⌥S │ Close ⌫ · Clear esc".
/// - Several: "3 tabs · Move to Session… ⌥M · New Session… ⌥S · Split View ⌥V │ Close 3 Tabs ⌫ ·
///   Clear esc". New Session… turns the bar into a name field.
final class TabOverviewActionBar: ChromeCapsuleBar, NSTextFieldDelegate {
    enum Mode: Equatable { case idle, one, many }

    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onSelectAll: (() -> Void)?
    var onNewSession: ((String) -> Void)?
    var onMove: ((SpaceKey) -> Void)?
    var onSplitView: (() -> Void)?
    var onClear: (() -> Void)?
    /// One row of Move to Session's menu: this profile's sessions in sidebar order, the current
    /// one included (checked, dimmed), each with its symbol (`mac-tab-selection` D7). A move
    /// names its session by key, never by a row index that could change while the menu is open.
    struct SessionChoice: Equatable {
        let key: SpaceKey
        let name: String
        let symbol: String
        let isCurrent: Bool
    }
    var sessionChoices: (() -> [SessionChoice])?

    private(set) var mode: Mode = .idle
    /// The selection can share a split: Split View is enabled only then.
    var canSplit = false { didSet { splitView.isEnabled = canSplit; splitView.isPrimary = mode == .many && !movesAllowed && canSplit } }

    private let count = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "Double-click to open")
    private let selectAll = ChromeBarButton(title: "Select All", key: SurfaceKeys.selectAll.glyphs)
    private let open = ChromeBarButton(title: "Open", key: "↩")
    private let close = ChromeBarButton(title: "Close", key: "⌫")
    private let move = ChromeBarButton(title: "Move to Session…", key: SurfaceKeys.moveToSession.glyphs)
    private let newSession = ChromeBarButton(title: "New Session…", key: SurfaceKeys.newSession.glyphs)
    private let splitView = ChromeBarButton(title: "Split View", key: SurfaceKeys.splitView.glyphs)
    private let clear = ChromeBarButton(title: "Clear", key: "esc")
    /// Sets Close and Clear apart from the actions before them.
    private let divider = BarDivider()
    private let name = ChromeBarField()
    private let create = ChromeBarButton(title: "Create", key: "↩")
    private let cancel = ChromeBarButton(title: "Cancel", key: "esc")
    private let idle = NSStackView()
    private let actions = NSStackView()
    private let naming = NSStackView()
    private(set) var isNaming = false
    /// Where the keyboard was before naming (Search Tabs or the overview); it goes back there.
    private weak var priorResponder: NSResponder?
    /// Move to Session has somewhere to go (a private window has nowhere).
    var canMove: Bool { movesAllowed && (sessionChoices?() ?? []).contains { !$0.isCurrent } }
    /// A private window: neither Move nor New Session.
    var movesAllowed = true { didSet { applyMode() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityIdentifier("tabOverview.actionBar")
        count.font = .monospacedDigitSystemFont(ofSize: ChromeTokens.Control.fontLabel, weight: .medium)
        count.textColor = .labelColor
        hint.font = .systemFont(ofSize: ChromeTokens.Control.fontLabel)
        hint.textColor = .tertiaryLabelColor
        let buttons: [(ChromeBarButton, Selector, String, String)] = [
            (selectAll, #selector(selectAllShown), "selectAll", SurfaceKeys.selectAll.tooltip),
            (open, #selector(openSelected), "open", "Open (↩)"),
            (close, #selector(closeSelected), "close", "Close (⌫)"),
            (move, #selector(showMoveMenu), "moveToSession", SurfaceKeys.moveToSession.tooltip),
            (newSession, #selector(beginNaming), "newSession", SurfaceKeys.newSession.tooltip),
            (splitView, #selector(splitSelected), "splitView", SurfaceKeys.splitView.tooltip),
            (clear, #selector(clearSelection), "clear", "Clear (esc)"),
            (create, #selector(commitName), "create", "Create (↩)"),
            (cancel, #selector(cancelNaming), "cancel", "Cancel (esc)"),
        ]
        for (button, action, id, tooltip) in buttons {
            button.target = self
            button.action = action
            button.toolTip = tooltip
            button.setAccessibilityIdentifier("tabOverview.actionBar.\(id)")
        }
        create.isPrimary = true
        name.placeholderString = "Session name"
        name.useSmallFieldLook()
        name.delegate = self
        name.setAccessibilityIdentifier("tabOverview.actionBar.name")
        name.translatesAutoresizingMaskIntoConstraints = false
        // A 28 pt capsule, so it nests in the bar like the buttons; it takes the width the
        // actions had, so the bar keeps its size between its two states.
        name.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.regular).isActive = true
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        idle.setViews([hint, selectAll], in: .leading)
        actions.setViews([count, open, move, newSession, splitView, divider, close, clear], in: .leading)
        actions.setCustomSpacing(10, after: count)
        naming.setViews([name, create, cancel], in: .leading)
        let inset = ChromeTokens.Control.barInset
        idle.edgeInsets = NSEdgeInsets(top: 0, left: ChromeTokens.Control.labelInset, bottom: 0, right: inset)
        actions.edgeInsets = NSEdgeInsets(top: 0, left: ChromeTokens.Control.labelInset, bottom: 0, right: inset)
        naming.edgeInsets = NSEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        for stack in [idle, actions, naming] {
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = ChromeTokens.Control.gap
            stack.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            ])
        }
        idle.setCustomSpacing(10, after: hint)
        naming.trailingAnchor.constraint(equalTo: contentView.trailingAnchor).isActive = true
        naming.isHidden = true
        applyMode()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    /// The bar's own width in its state; the actions never narrower than naming needs.
    var preferredSize: NSSize {
        if mode == .idle { return NSSize(width: idle.fittingSize.width, height: ChromeTokens.Control.bar) }
        let namingMinimum = naming.fittingSize.width - name.fittingSize.width + 180
        return NSSize(width: max(actions.fittingSize.width, namingMinimum), height: ChromeTokens.Control.bar)
    }

    /// The bar for a selection of `cards` cards holding `tabs` tabs; `matches` is the number
    /// of cards a search shows that can be selected (nil without a search), and `onlyMatches`
    /// whether those are all it shows (pinned tiles match a search but can't be selected).
    func update(cards: Int, tabs: Int, matches: Int?, onlyMatches: Bool = true) {
        mode = cards == 0 ? .idle : (cards == 1 ? .one : .many)
        count.stringValue = tabs == 1 ? "1 tab" : "\(tabs) tabs"
        close.title = mode == .many ? "Close \(tabs) Tabs" : "Close"
        // A five-card selection can't split.
        let splitShown = mode == .many && cards <= 4
        if let matches {
            let noun = onlyMatches ? (matches == 1 ? "Match" : "Matches") : (matches == 1 ? "Tab" : "Tabs")
            selectAll.title = "Select \(matches) \(noun)"
        } else {
            selectAll.title = "Select All"
        }
        selectAll.isPrimary = matches != nil
        selectAll.isQuiet = matches == nil
        // The primary: the first enabled action after the count, never Close.
        let movable = canMove
        open.isPrimary = mode == .one
        move.isPrimary = mode == .many && movable
        newSession.isPrimary = mode == .many && !movable && movesAllowed
        splitView.isPrimary = mode == .many && !movesAllowed && canSplit
        splitView.isHidden = !splitShown
        move.isHidden = !movesAllowed || !movable
        newSession.isHidden = !movesAllowed
        if mode == .idle { endNaming() }
        applyMode()
    }

    private func applyMode() {
        idle.isHidden = mode != .idle
        actions.isHidden = mode == .idle || isNaming
        naming.isHidden = mode == .idle || !isNaming
        open.isHidden = mode != .one
        if mode != .many { splitView.isHidden = true }
        if !movesAllowed { move.isHidden = true; newSession.isHidden = true }
        // The hairline shows only with an action before it.
        divider.isHidden = [open, move, newSession, splitView].allSatisfy(\.isHidden)
        setAccessibilityLabel(mode == .idle ? "Tab Overview" : "Selected tabs")
    }

    @objc private func selectAllShown() { onSelectAll?() }
    @objc private func openSelected() { onOpen?() }
    @objc private func closeSelected() { onClose?() }
    @objc private func splitSelected() { onSplitView?() }
    @objc private func clearSelection() { onClear?() }

    @objc func beginNaming() {
        guard movesAllowed, mode != .idle else { return }
        let responder = window?.firstResponder
        // Search Tabs' field editor stands for the field itself.
        priorResponder = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSResponder : nil } ?? responder
        isNaming = true
        applyMode()
        name.stringValue = ""
        window?.makeFirstResponder(name)
    }

    /// Escape while naming goes back to the actions, and the keyboard to where it was.
    func endNaming() {
        guard isNaming else { return }
        let responder = window?.firstResponder
        let hadKeyboard = (name.currentEditor().map { responder === $0 } ?? false)
            || ((responder as? NSView)?.isDescendant(of: naming) ?? false)
        isNaming = false
        applyMode()
        if hadKeyboard {
            let prior = (priorResponder as? NSView).flatMap { $0.window === window ? $0 : nil }
            window?.makeFirstResponder(prior ?? superview)
            // Back in Search Tabs, the caret goes to the end rather than selecting the query.
            if let field = prior as? NSTextField, let editor = field.currentEditor() {
                editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
            }
        }
        priorResponder = nil
    }

    @objc private func cancelNaming() { endNaming() }

    /// The name as typed; Return creates (tests use this too).
    func submit(name typed: String) {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { NSSound.beep(); return }
        onNewSession?(trimmed)
    }

    @objc private func commitName() { submit(name: name.stringValue) }

    /// Move to Session's menu (a click or ⌥M): this profile's sessions in sidebar order, each
    /// with its symbol, the current one checked and dimmed; then New Session… ⌥S. It opens above
    /// the bar, its bottom 6 pt clear of the bar's top, so it never covers the bar. Type-select finds a session by name.
    @objc func showMoveMenu() {
        guard movesAllowed else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for choice in sessionChoices?() ?? [] {
            let item = NSMenuItem(title: choice.name, action: #selector(moveChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MoveChoice(key: choice.key)
            let symbol = choice.symbol.isEmpty ? SpacePalette.defaultSymbol : choice.symbol
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: SpacePalette.defaultSymbol, accessibilityDescription: nil)
            image?.isTemplate = true
            item.image = image?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            if choice.isCurrent {
                item.state = .on
                item.isEnabled = false
            }
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let fresh = NSMenuItem(title: "New Session…", action: #selector(beginNaming), keyEquivalent: "")
        fresh.target = self
        menu.addItem(fresh)
        menu.minimumWidth = move.isHidden ? 0 : move.bounds.width
        menu.update()
        let top = isFlipped ? bounds.minY - 6 - menu.size.height : bounds.maxY + 6 + menu.size.height
        let x = move.convert(NSPoint.zero, to: self).x
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: top), in: self)
    }

    @objc private func moveChosen(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? MoveChoice else { return }
        onMove?(choice.key)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { commitName(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { endNaming(); return true }
        return false
    }
}

/// A menu row's session.
private final class MoveChoice: NSObject {
    let key: SpaceKey
    init(key: SpaceKey) { self.key = key }
}

/// A 1 × 16 pt hairline between the bar's actions and Close (`mac-tab-selection` D5).
private final class BarDivider: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 5, height: 16) }
    override var wantsUpdateLayer: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }
    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let line = CALayer()
        line.backgroundColor = ChromeTokens.Arc.hairline.color(dark: dark).cgColor
        line.frame = CGRect(x: (bounds.width - 1) / 2, y: 0, width: 1, height: bounds.height)
        layer?.sublayers = [line]
    }
    override func layout() { super.layout(); needsDisplay = true }
}
