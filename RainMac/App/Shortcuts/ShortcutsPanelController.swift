// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation
import SwiftUI

/// The Keyboard Shortcuts panel (⌘/): a floating panel centred over the browser window that
/// lists the menus' shortcuts with a search field (mac-panes; read-only phase of mac-keyboard).
/// The header is AppKit, so the search field takes focus as the panel opens (`mac-controls` D6g).
@MainActor
final class ShortcutsPanelController: NSObject, NSSearchFieldDelegate {
    static let shared = ShortcutsPanelController()

    static let preferredSize = NSSize(width: 640, height: 520)

    private var panel: ShortcutsPanel?
    private weak var parent: NSWindow?
    private var parentObservers: [NSObjectProtocol] = []
    let model = ShortcutsPanelModel()
    /// The panel's search field while it is open; tests type into it.
    private(set) var searchField: NSSearchField?

    var isShown: Bool { panel?.isVisible == true }

    func show(over window: NSWindow, menu: NSMenu?) {
        close()
        model.catalog = ShortcutCatalog.make(from: menu)
        model.query = ""
        let panel = ShortcutsPanel(
            contentRect: Self.frame(over: window),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isRestorable = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.setAccessibilityIdentifier("keyboardShortcuts")
        panel.setAccessibilityLabel("Keyboard Shortcuts")
        panel.onClose = { [weak self] refocus in self?.close(refocus: refocus) }
        panel.onEscape = { [weak self] in self?.escape() }

        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = ChromeTokens.Control.radiusPanel
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true
        let field = makeSearchField()
        let header = makeHeader(field: field, menu: menu)
        let divider = NSBox()
        divider.boxType = .custom
        divider.borderWidth = 0
        divider.fillColor = .separatorColor
        divider.alphaValue = 0.5
        let host = NSHostingView(rootView: ShortcutsPanelView(model: model))
        for view in [header, divider, host] {
            view.translatesAutoresizingMaskIntoConstraints = false
            backdrop.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 18),
            header.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -18),
            header.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 14),
            divider.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            divider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            divider.heightAnchor.constraint(equalToConstant: 1),
            host.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            host.topAnchor.constraint(equalTo: divider.bottomAnchor),
            host.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
        ])
        panel.contentView = backdrop

        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        self.panel = panel
        searchField = field
        parent = window
        // The panel follows its window and leaves with it.
        parentObservers = [NSWindow.didResizeNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification]
            .map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if note.name == NSWindow.didResizeNotification, let parent = self.parent {
                            self.panel?.setFrame(Self.frame(over: parent), display: true)
                        } else {
                            self.close()
                        }
                    }
                }
            }
    }

    /// `refocus` gives the window back its keyboard focus; a panel closing because another
    /// window took focus leaves that window key.
    func close(refocus: Bool = true) {
        parentObservers.forEach(NotificationCenter.default.removeObserver)
        parentObservers = []
        guard let panel else { return }
        self.panel = nil
        searchField?.delegate = nil
        searchField?.target = nil
        searchField = nil
        panel.onClose = nil
        panel.onEscape = nil
        let parent = panel.parent
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if refocus, let parent, parent.isVisible { parent.makeKey() }
    }

    /// The stock search field a size up, with the system ring, like Search Tabs.
    private func makeSearchField() -> NSSearchField {
        let field = NSSearchField()
        field.controlSize = .large
        field.placeholderString = "Search Shortcuts"
        field.setAccessibilityLabel("Search Shortcuts")
        field.setAccessibilityIdentifier("keyboardShortcuts.search")
        field.sendsSearchStringImmediately = true
        field.delegate = self
        // The action also hears the field's clear button, which sends no text change.
        field.target = self
        field.action = #selector(searchChanged(_:))
        return field
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        guard sender === searchField else { return }
        model.query = sender.stringValue
    }

    /// "Keyboard Shortcuts" with its own key from the menu, and the search field at the trailing edge.
    private func makeHeader(field: NSSearchField, menu: NSMenu?) -> NSView {
        let title = NSTextField(labelWithString: "Keyboard Shortcuts")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        var leading: [NSView] = [title]
        if let keys = MenuShortcut.glyphs(action: #selector(AppDelegate.showKeyboardShortcuts(_:)), in: menu) {
            let cap = NSHostingView(rootView: KeycapLabel(keys: keys))
            cap.setAccessibilityElement(false)
            leading.append(cap)
            title.setAccessibilityLabel("Keyboard Shortcuts, \(keys)")
        }
        let titleRow = NSStackView(views: leading)
        titleRow.orientation = .horizontal
        titleRow.spacing = 8
        titleRow.alignment = .centerY
        let header = NSView()
        for view in [titleRow, field] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.regular),
            titleRow.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titleRow.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            field.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            field.widthAnchor.constraint(equalToConstant: 240),
            field.leadingAnchor.constraint(greaterThanOrEqualTo: titleRow.trailingAnchor, constant: 12),
        ])
        return header
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField, field === searchField else { return }
        model.query = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // During an input method's composition, its keys are its own.
        guard control === searchField, selector == #selector(NSResponder.cancelOperation(_:)),
              !textView.hasMarkedText() else { return false }
        escape()
        return true
    }

    /// Escape, from the field or elsewhere in the panel, as in the palettes: it clears a search
    /// with something in it, and only then closes. A held Escape doesn't go on to close.
    func escape() {
        if let field = searchField, field.stringValue.contains(where: { !$0.isWhitespace }) {
            field.stringValue = ""
            model.query = ""
            return
        }
        if NSApp.currentEvent?.type == .keyDown, NSApp.currentEvent?.isARepeat == true { return }
        close(refocus: true)
    }

    /// Centred over the window: the preferred size, or the window less 48 pt on each axis.
    static func frame(over window: NSWindow) -> NSRect {
        let bounds = window.frame
        let size = NSSize(width: min(preferredSize.width, bounds.width - 48),
                          height: min(preferredSize.height, bounds.height - 48))
        return NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: max(size.width, 200), height: max(size.height, 160)).integral
    }
}

@MainActor
@Observable
final class ShortcutsPanelModel {
    var catalog = ShortcutCatalog(sections: [])
    var query = ""
    var shown: ShortcutCatalog { catalog.filtered(by: query) }
}

final class ShortcutsPanel: NSPanel {
    var onClose: ((_ refocus: Bool) -> Void)?
    /// Escape outside the field: it clears first, as in the field.
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    /// ⌘/ closes the panel. The search field keeps its editing keys; any other shortcut closes
    /// the panel and then acts on the browser window, as if the panel had not been open.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags == .command, key == "/" || event.keyCode == 44 {
            onClose?(true)
            return true
        }
        // The search field keeps its editing keys (any layout).
        if SurfaceKeys.isFieldEditingKey(event) || flags.isDisjoint(with: [.command, .control]) { return super.performKeyEquivalent(with: event) }
        onClose?(true)
        return false
    }
    override func resignKey() {
        super.resignKey()
        // Clicking back into the window, or another app, puts the panel away.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isKeyWindow else { return }
            self.onClose?(false)
        }
    }
}
