// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Tab Activity's floating bar (mac-tab-activity D6, D8), built like the overview's picked-tabs
/// bar. With nothing selected it hints Select All; with a selection it offers Sleep, says
/// which tabs it keeps awake and why, and Clear.
final class TabActivityBar: ChromeCapsuleBar {
    var onSleep: (() -> Void)?
    var onSelectAll: (() -> Void)?
    var onClear: (() -> Void)?

    private let count = NSTextField(labelWithString: "")
    private let sleep = ChromeBarButton(title: "Sleep", key: SurfaceKeys.activitySleep.glyphs)
    private let kept = NSTextField(labelWithString: "")
    private let clear = ChromeBarButton(title: "Clear", key: "esc")
    private let selectAll = ChromeBarButton(title: "Select All", key: SurfaceKeys.activitySelectAll.glyphs)
    private let actions = NSStackView()
    private let hints = NSStackView()
    private(set) var showsActions = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    /// `glass: false` keeps the plain material on macOS 26 too.
    override init(glass: Bool) {
        super.init(glass: glass)
        setUp()
    }

    private func setUp() {
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityIdentifier("tabActivity.bar")
        count.font = .monospacedDigitSystemFont(ofSize: ChromeTokens.Control.fontLabel, weight: .medium)
        kept.font = .systemFont(ofSize: ChromeTokens.Control.fontLabel)
        kept.textColor = .secondaryLabelColor
        let buttons: [(ChromeBarButton, Selector, String, String)] = [
            (sleep, #selector(sleepTapped), "sleep", SurfaceKeys.activitySleep.tooltip),
            (clear, #selector(clearTapped), "clear", "Clear (esc)"),
            (selectAll, #selector(selectAllTapped), "selectAll", SurfaceKeys.activitySelectAll.tooltip),
        ]
        for (button, action, id, tooltip) in buttons {
            button.target = self
            button.action = action
            button.toolTip = tooltip
            button.setAccessibilityIdentifier("tabActivity.bar.\(id)")
        }
        sleep.isPrimary = true
        selectAll.isQuiet = true
        actions.setViews([count, sleep, kept, clear], in: .leading)
        actions.setCustomSpacing(10, after: count)
        hints.setViews([selectAll], in: .leading)
        let inset = ChromeTokens.Control.barInset
        actions.edgeInsets = NSEdgeInsets(top: 0, left: ChromeTokens.Control.labelInset, bottom: 0, right: inset)
        hints.edgeInsets = NSEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        for stack in [actions, hints] {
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
        update(selected: 0, sleeping: 0, kept: nil, canSelectAll: false)
    }

    required init?(coder: NSCoder) { fatalError("Created in code") }

    var preferredSize: NSSize {
        NSSize(width: (showsActions ? actions : hints).fittingSize.width, height: ChromeTokens.Control.bar)
    }

    /// `selected` rows, `sleeping` of them would sleep, `kept` says which stay awake and why.
    func update(selected: Int, sleeping: Int, kept keptText: String?, canSelectAll: Bool) {
        showsActions = selected > 0
        actions.isHidden = !showsActions
        hints.isHidden = showsActions
        count.stringValue = selected == 1 ? "1 tab" : "\(selected) tabs"
        sleep.title = sleeping > 0 && sleeping != selected ? "Sleep \(sleeping)" : "Sleep"
        sleep.isEnabled = sleeping > 0
        kept.stringValue = keptText ?? ""
        kept.isHidden = keptText == nil
        selectAll.isEnabled = canSelectAll
        setAccessibilityLabel(showsActions ? "Selected tabs" : "Tab Activity")
    }

    @objc private func sleepTapped() { onSleep?() }
    @objc private func clearTapped() { onClear?() }
    @objc private func selectAllTapped() { onSelectAll?() }
}
