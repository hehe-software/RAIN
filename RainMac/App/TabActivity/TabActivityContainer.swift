// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

/// Tab Activity inside the Library's card: the SwiftUI list, and the AppKit bar floating over
/// its bottom edge. It owns the model while shown; `stop()` releases its watching.
@MainActor
final class TabActivityContainer: NSView {
    let model: TabActivityModel
    let bar = TabActivityBar(glass: false)
    private let list: NSHostingView<TabActivityView>
    private var barWidth: NSLayoutConstraint?
    private var barObservation: LibrarySourceObservation?
    /// The filter changed, for the header's control.
    var onFilter: ((TabActivityModel.Filter) -> Void)?

    init(model: TabActivityModel) {
        self.model = model
        list = NSHostingView(rootView: TabActivityView(model: model))
        // The card sizes the table, never the reverse: with its defaults the hosting view asked
        // the window for the table's ideal height, one row per tab, and the window grew past the
        // screen.
        list.sizingOptions = []
        super.init(frame: .zero)
        setAccessibilityIdentifier("tabActivity")
        for view in [list, bar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let width = bar.widthAnchor.constraint(equalToConstant: bar.preferredSize.width)
        barWidth = width
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: topAnchor), list.bottomAnchor.constraint(equalTo: bottomAnchor),
            list.leadingAnchor.constraint(equalTo: leadingAnchor), list.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            bar.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.bar),
            width,
        ])
        bar.onSleep = { [weak model] in model?.sleepSelected() }
        bar.onSelectAll = { [weak model] in model?.selectAll() }
        bar.onClear = { [weak model] in _ = model?.clearSelection() }
    }

    required init?(coder: NSCoder) { fatalError("Created in code") }

    func start() {
        model.start()
        barObservation = LibrarySourceObservation(read: { [weak self] in
            guard let model = self?.model else { return }
            _ = model.selection; _ = model.rows; _ = model.filter; _ = model.query
        }, changed: { [weak self] in self?.updateBar() })
        updateBar()
    }

    /// Gives the list the keyboard, so arrows, Return and ⌥ keys work at once. SwiftUI builds
    /// its table on layout, so this waits for the window and a turn of the run loop.
    func focusList() {
        guard window != nil else { focusWhenShown = true; return }
        focusWhenShown = false
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.layoutSubtreeIfNeeded()
            guard let table = Self.firstTable(in: self.list) else { return }
            window.makeFirstResponder(table)
        }
    }

    private var focusWhenShown = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, focusWhenShown { focusList() }
    }

    private static func firstTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews { if let table = firstTable(in: child) { return table } }
        return nil
    }

    func stop() {
        barObservation?.cancel()
        barObservation = nil
        model.stop()
    }

    func updateBar() {
        let plan = model.sleepPlan
        bar.update(selected: model.selection.count, sleeping: plan.sleep.count, kept: model.keptSummary,
                   canSelectAll: model.canSelectAll)
        barWidth?.constant = bar.preferredSize.width
        onFilter?(model.filter)
    }
}
