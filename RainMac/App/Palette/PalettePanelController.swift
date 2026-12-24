// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import SwiftUI

/// The palettes' state: what is listed, the query, the scope and the selection.
@MainActor
@Observable
final class PaletteState {
    var kind: PaletteKind = .sessionsAndTabs
    var query = "" { didSet { resetSelection() } }
    var scope: PaletteScope = .all { didSet { resetSelection() } }
    var sessions: [PaletteSession] = []
    var commands: [PaletteCommand] = []
    var nowPlaying: [PaletteNowPlaying] = []
    var selection = 0
    /// The person moved the selection with the arrow keys. Only then does Space play or pause
    /// a Now Playing row: a reported bug, where the first Space typed into a
    /// fresh ⌘P started a paused video.
    private(set) var movedSelection = false

    var sections: [PaletteSection] {
        PaletteModel.sections(kind: kind, scope: scope, query: query, sessions: sessions, commands: commands,
                              nowPlaying: nowPlaying)
    }
    var items: [PaletteItem] { sections.flatMap(\.items) }
    var selectedItem: PaletteItem? {
        let items = items
        return items.indices.contains(selection) ? items[selection] : nil
    }
    /// The selected row when it's a Now Playing row and the search is empty, so Space plays
    /// or pauses it.
    var selectedMedia: PaletteNowPlaying? {
        guard movedSelection, query.allSatisfy(\.isWhitespace), case let .nowPlaying(row)? = selectedItem else { return nil }
        return row
    }

    func move(_ offset: Int) {
        let count = items.count
        guard count > 0 else { return }
        selection = (selection + offset + count) % count
        movedSelection = true
    }

    /// The first row, but never a Now Playing row while the search is empty: ⌘P opens on the
    /// sessions and tabs, and Return keeps opening what it did before (mac-now-playing D2).
    func resetSelection() {
        movedSelection = false
        let items = items
        guard query.allSatisfy(\.isWhitespace) else { selection = 0; return }
        selection = items.firstIndex { if case .nowPlaying = $0 { return false }; return true } ?? 0
    }

    /// New media state while the palette is open (D2): rows keep their places, a new one
    /// goes on top, and the selection stays on the same row.
    func updateNowPlaying(_ rows: [PaletteNowPlaying]) {
        let selected = selectedItem?.id
        let fresh = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = nowPlaying.compactMap { fresh[$0.id] }
        let added = rows.filter { row in !nowPlaying.contains { $0.id == row.id } }
        nowPlaying = added + kept
        if let selected, let index = items.firstIndex(where: { $0.id == selected }) { selection = index }
        else { selection = min(selection, max(items.count - 1, 0)) }
    }

    /// ⇥ steps forward through the scopes, ⇧⇥ back.
    func cycleScope(backward: Bool = false) {
        guard kind == .sessionsAndTabs else { return }
        let all = PaletteScope.allCases
        let step = backward ? all.count - 1 : 1
        scope = all[((all.firstIndex(of: scope) ?? 0) + step) % all.count]
    }

    /// The Now Playing row ⌥P plays or pauses: the selected one, or the first one listed. A
    /// scope or search that hides the players leaves ⌥P to type.
    var playPauseTarget: PaletteNowPlaying? {
        guard kind == .sessionsAndTabs else { return nil }
        if case let .nowPlaying(row)? = selectedItem { return row }
        for item in items { if case let .nowPlaying(row) = item { return row } }
        return nil
    }
}

extension PaletteScope {
    /// The scope's ⌥ key in ⌘P (`mac-controls`).
    var surfaceKey: SurfaceKey {
        switch self {
        case .all: SurfaceKeys.scopeAll
        case .sessions: SurfaceKeys.scopeSessions
        case .tabs: SurfaceKeys.scopeTabs
        }
    }
}

/// ⌘P and ⇧⌘P (mac-sessions D2): one panel centred over the browser window, key while open.
@MainActor
final class PalettePanelController {
    static let shared = PalettePanelController()
    static let size = NSSize(width: 580, height: 460)

    let state = PaletteState()
    /// Runs the chosen item against the window the palette opened over.
    var onChoose: ((PaletteItem) -> Void)?
    /// ⇧⌘P over ⌘P (or the reverse): the window reopens the palette as the other kind, so the
    /// Command Palette's commands are found and validated afresh.
    var onSwitchKind: ((PaletteKind) -> Void)?
    /// ⌘P's media tabs, read again whenever a tab's media changes (D2).
    private var nowPlayingSource: (() -> [PaletteNowPlaying])?
    /// Plays or pauses a Now Playing row's tab.
    private var onToggleMedia: ((UUID) -> Void)?
    private var panel: PalettePanel?
    private var parentObservers: [NSObjectProtocol] = []

    var isShown: Bool { panel?.isVisible == true }
    var shownKind: PaletteKind? { isShown ? state.kind : nil }

    /// The open panel's search field (tests type into it as a user would).
    var searchField: NSTextField? { panel == nil ? nil : field }
    private weak var field: PaletteSearchField?

    func show(_ kind: PaletteKind, over window: NSWindow, sessions: [PaletteSession], commands: [PaletteCommand],
              nowPlaying: (() -> [PaletteNowPlaying])? = nil, onToggleMedia: ((UUID) -> Void)? = nil,
              onSwitchKind: ((PaletteKind) -> Void)? = nil, onChoose: @escaping (PaletteItem) -> Void) {
        close(refocus: false)
        state.kind = kind
        state.scope = .all
        state.sessions = sessions
        state.commands = commands
        state.nowPlaying = nowPlaying?() ?? []
        nowPlayingSource = nowPlaying
        self.onToggleMedia = onToggleMedia
        state.query = ""
        state.resetSelection()
        self.onChoose = onChoose
        self.onSwitchKind = onSwitchKind
        let panel = PalettePanel(contentRect: Self.frame(over: window), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isRestorable = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.setAccessibilityIdentifier("palette")
        panel.setAccessibilityLabel(kind == .commands ? "Command Palette" : "Find Session or Tab")
        panel.onClose = { [weak self] refocus in self?.close(refocus: refocus) }
        panel.onSurfaceKey = { [weak self] event in self?.handleSurfaceKey(event) ?? false }
        panel.onEscape = { [weak self] in self?.escape() }
        panel.toggleKind = { [weak self] pressed in
            guard let self else { return false }
            // ⌘P over ⌘P (or ⇧⌘P over ⇧⌘P) closes; the other switches.
            let switchKind = self.onSwitchKind
            self.close(refocus: true)
            if pressed != self.state.kind { switchKind?(pressed) }
            return true
        }

        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = ChromeTokens.Control.radiusPanel
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true
        let host = NSHostingView(rootView: PaletteView(state: state, onChoose: { [weak self] item in self?.choose(item) },
                                                       onToggleMedia: { [weak self] id in self?.onToggleMedia?(id) },
                                                       onClose: { [weak self] in self?.escape() }))
        host.translatesAutoresizingMaskIntoConstraints = false
        let field = PaletteSearchField(kind: kind)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.onQuery = { [weak self] text in self?.typed(text) }
        field.onCommand = { [weak self] command in
            guard let self else { return }
            switch command {
            case .up: self.state.move(-1)
            case .down: self.state.move(1)
            case .scope: self.state.cycleScope()
            case .scopeBack: self.state.cycleScope(backward: true)
            case .open: if let item = self.state.selectedItem { self.choose(item) }
            case .close: self.escape()
            }
        }
        self.field = field
        // The launcher field (`mac-controls`): the address field's surface, magnifier and type.
        let surface = LauncherFieldSurface()
        surface.translatesAutoresizingMaskIntoConstraints = false
        let glyph = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: ChromeTokens.Arc.fieldGlyph, weight: .regular)) ?? NSImage())
        glyph.contentTintColor = PaletteSearchField.ink(alpha: 0.55)
        glyph.setAccessibilityElement(false)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        for view in [surface, glyph, field, host] { backdrop.addSubview(view) }
        let inset: CGFloat = 10
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: inset),
            surface.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -inset),
            surface.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: inset),
            surface.heightAnchor.constraint(equalToConstant: ChromeTokens.Arc.fieldHeight),
            glyph.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: ChromeTokens.Arc.fieldPadding),
            glyph.centerYAnchor.constraint(equalTo: surface.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -ChromeTokens.Arc.fieldPadding),
            field.centerYAnchor.constraint(equalTo: surface.centerYAnchor),
            host.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            host.topAnchor.constraint(equalTo: surface.bottomAnchor, constant: 4),
            host.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
        ])
        panel.contentView = backdrop
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        self.panel = panel
        parentObservers = [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSWindow.didResizeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if note.name == NSWindow.didResizeNotification { self.panel?.setFrame(Self.frame(over: window), display: true) }
                    else { self.close(refocus: false) }
                }
            }
        }
    }

    /// The search field's text changed. Space in an empty field plays or pauses the selected
    /// Now Playing row and types nothing (D2). A stray space typed earlier counts as empty.
    func typed(_ text: String) {
        if !text.isEmpty, text.allSatisfy(\.isWhitespace), let row = state.selectedMedia {
            // The query keeps its stray space (it matches like an empty one), so the
            // selection stays where it is.
            searchField?.stringValue = ""
            onToggleMedia?(row.id)
            return
        }
        state.query = text
    }

    /// Escape, from the field, the list or the panel: it clears a search with something in it,
    /// as a search field does, and only then closes. A held Escape doesn't go on to close.
    func escape() {
        if let field, field.stringValue.contains(where: { !$0.isWhitespace }) {
            field.stringValue = ""
            typed("")
            return
        }
        if NSApp.currentEvent?.type == .keyDown, NSApp.currentEvent?.isARepeat == true { return }
        close(refocus: true)
    }

    /// ⌘P's ⌥ keys (`mac-controls` D6), taken before the search field: ⌥A ⌥S ⌥T show a scope,
    /// ⌥P plays or pauses a Now Playing row while there is one. A held key acts once.
    func handleSurfaceKey(_ event: NSEvent) -> Bool {
        guard state.kind == .sessionsAndTabs, !SurfaceKeys.isComposing(in: panel) else { return false }
        let action: (() -> Void)?
        if let scope = PaletteScope.allCases.first(where: { $0.surfaceKey.matches(event) }) {
            action = { [weak self] in
                guard let self, self.state.scope != scope else { return }
                self.state.scope = scope
            }
        } else if SurfaceKeys.playPause.matches(event), let row = state.playPauseTarget {
            action = { [weak self] in self?.onToggleMedia?(row.id) }
        } else {
            action = nil
        }
        guard let action else { return false }
        if !event.isARepeat { action() }
        return true
    }

    /// A tab's media changed: the open ⌘P follows it.
    func refreshNowPlaying() {
        guard isShown, let nowPlayingSource else { return }
        state.updateNowPlaying(nowPlayingSource())
    }

    /// Runs `item` as Return would. Tests and the views use this.
    func choose(_ item: PaletteItem) {
        let run = onChoose
        close(refocus: true)
        run?(item)
    }

    func close(refocus: Bool = true) {
        parentObservers.forEach(NotificationCenter.default.removeObserver)
        parentObservers = []
        // Nothing outlives the panel: the commands hold their receivers (a web view, say).
        onChoose = nil
        onSwitchKind = nil
        nowPlayingSource = nil
        onToggleMedia = nil
        state.commands = []
        state.sessions = []
        state.nowPlaying = []
        guard let panel else { return }
        self.panel = nil
        panel.onClose = nil
        panel.onSurfaceKey = nil
        panel.onEscape = nil
        let parent = panel.parent
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if refocus, let parent, parent.isVisible { parent.makeKey() }
    }

    /// Upper third of the window, like a spotlight, never taller than the window.
    static func frame(over window: NSWindow) -> NSRect {
        let bounds = window.frame
        let width = min(size.width, bounds.width - 48), height = min(size.height, bounds.height - 96)
        return NSRect(x: bounds.midX - width / 2, y: bounds.maxY - 72 - height,
                      width: max(width, 240), height: max(height, 160)).integral
    }
}

final class PalettePanel: NSPanel {
    var onClose: ((_ refocus: Bool) -> Void)?
    var toggleKind: ((PaletteKind) -> Bool)?
    /// ⌘P's ⌥ keys, seen before the search field's editor.
    var onSurfaceKey: ((NSEvent) -> Bool)?
    /// Escape outside the field (a chip with keyboard focus): it clears first, as in the field.
    var onEscape: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onSurfaceKey?(event) == true { return }
        super.sendEvent(event)
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    /// ⌘P and ⇧⌘P toggle; the search field keeps its editing keys; any other shortcut closes
    /// the palette and then acts on the browser window.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if SplitAwareWindow.isPaletteKey(event), flags == .command { return toggleKind?(.sessionsAndTabs) ?? false }
        if SplitAwareWindow.isPaletteKey(event), flags == [.command, .shift] { return toggleKind?(.commands) ?? false }
        // The search field keeps its editing keys (any layout).
        if SurfaceKeys.isFieldEditingKey(event) || flags.isDisjoint(with: [.command, .control]) { return super.performKeyEquivalent(with: event) }
        onClose?(true)
        return false
    }
    override func resignKey() {
        super.resignKey()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isKeyWindow else { return }
            self.onClose?(false)
        }
    }
}

/// The palette's search field: AppKit, so the field editor has the keyboard as soon as the
/// panel opens; ↑ ↓ ⇥ ⇧⇥ ↩ esc are the palette's. Borderless on the launcher surface, in the
/// address field's type (`mac-controls`).
final class PaletteSearchField: NSTextField, NSTextFieldDelegate {
    enum Command { case up, down, scope, scopeBack, open, close }
    override class var cellClass: AnyClass? {
        get { PaletteFieldCell.self }
        set { _ = newValue }
    }
    var onQuery: ((String) -> Void)?
    var onCommand: ((Command) -> Void)?
    var kind: PaletteKind {
        didSet { applyPlaceholder() }
    }

    /// The launcher field's ink at `alpha`, light or dark.
    static func ink(alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            ChromeTokens.Arc.ink.color(dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
                .withAlphaComponent(alpha)
        }
    }

    init(kind: PaletteKind) {
        self.kind = kind
        super.init(frame: .zero)
        delegate = self
        isBordered = false
        isBezeled = false
        drawsBackground = false
        font = .systemFont(ofSize: ChromeTokens.Control.fontField)
        textColor = Self.ink(alpha: 1)
        focusRingType = .none
        usesSingleLineMode = true
        cell?.isScrollable = true
        cell?.wraps = false
        applyPlaceholder()
        setAccessibilityRole(.textField)
        setAccessibilitySubrole(.searchField)
        setAccessibilityLabel("Search")
        setAccessibilityIdentifier("palette.search")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PaletteSearchField is created in code") }

    private func applyPlaceholder() {
        let text = kind == .commands ? "Search commands, sessions and tabs" : "Search sessions and tabs"
        placeholderAttributedString = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: ChromeTokens.Control.fontField),
            .foregroundColor: Self.ink(alpha: 0.42),
        ])
        setAccessibilityPlaceholderValue(text)
    }

    func controlTextDidChange(_ obj: Notification) { onQuery?(stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // During an input method's composition, its keys are its own.
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.moveUp(_:)): onCommand?(.up)
        case #selector(NSResponder.moveDown(_:)): onCommand?(.down)
        case #selector(NSResponder.insertTab(_:)): onCommand?(.scope)
        case #selector(NSResponder.insertBacktab(_:)): onCommand?(.scopeBack)
        case #selector(NSResponder.insertNewline(_:)): onCommand?(.open)
        case #selector(NSResponder.cancelOperation(_:)): onCommand?(.close)
        default: return false
        }
        return true
    }
}

/// The palette field's cell: its editor is the launcher field's, which never rewrites a query.
private final class PaletteFieldCell: NSTextFieldCell {
    private lazy var editor: NSTextView = {
        let editor = NSTextView(frame: .zero)
        LauncherFieldEditor.configure(editor)
        return editor
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
}
