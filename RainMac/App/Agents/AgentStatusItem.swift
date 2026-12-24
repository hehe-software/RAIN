// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation

/// The menu-bar item that shows while an agent is connected or asking, or a page an agent
/// handed over waits (mac-agent-bridge D11, D19): reachable while Rain is in the background,
/// with Stop for each agent and Pages for You.
@MainActor
final class AgentStatusItem: NSObject, NSMenuDelegate {
    private let bridge: AgentBridge
    private let openActivity: () -> Void
    private var item: NSStatusItem?

    init(bridge: AgentBridge, openActivity: @escaping () -> Void) {
        self.bridge = bridge
        self.openActivity = openActivity
        super.init()
        observe()
    }

    private func observe() {
        withObservationTracking {
            for connection in bridge.admitted { _ = connection.running }
            _ = bridge.asking
            _ = bridge.handOvers
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observe() }
        }
        update()
    }

    private func update() {
        let admitted = bridge.admitted
        let waiting = !bridge.waitingHandOvers.isEmpty
        guard !admitted.isEmpty || bridge.asking != nil || waiting else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let made = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu()
            menu.delegate = self
            made.menu = menu
            made.button?.setAccessibilityLabel("Agents using Rain")
            item = made
        }
        let busy = admitted.contains { $0.running > 0 }
        let symbol = waiting ? "bolt.badge.clock.fill" : busy ? "bolt.circle.fill" : "bolt.circle"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: waiting ? "A page is waiting for you" : "Agents using Rain")
            ?? NSImage(systemSymbolName: busy ? "bolt.circle.fill" : "bolt.circle", accessibilityDescription: "Agents using Rain")
        image?.isTemplate = true
        item?.button?.image = image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // A page closed meanwhile leaves the list.
        bridge.pruneHandOvers()
        for connection in bridge.admitted {
            guard let registration = bridge.registration(connection.registrationID) else { continue }
            let state = connection.running > 0 ? "working" : "connected"
            let reach = connection.mayUseOwnerTabs ? "its own session and your tabs" : "its own session"
            let header = NSMenuItem(title: "\(registration.label) — \(reach), \(state)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            // Its test tabs (D28), which nobody sees: where and how many.
            if let bench = connection.bench, !bench.tabs.isEmpty {
                let count = bench.tabs.count == 1 ? "1 test tab" : "\(bench.tabs.count) test tabs"
                let line = NSMenuItem(title: "Testing \(bench.host ?? "a local site") — \(count)", action: nil, keyEquivalent: "")
                line.isEnabled = false
                line.indentationLevel = 1
                menu.addItem(line)
            }
            if connection.mayUseOwnerTabs {
                let limit = NSMenuItem(title: "Limit \(registration.label) to Its Own Session", action: #selector(limitOne(_:)), keyEquivalent: "")
                limit.target = self
                limit.representedObject = NSNumber(value: connection.id)
                menu.addItem(limit)
            }
            let stop = NSMenuItem(title: "Stop \(registration.label)", action: #selector(stopOne(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = NSNumber(value: connection.id)
            menu.addItem(stop)
        }
        if bridge.asking != nil {
            let waiting = NSMenuItem(title: "An agent is waiting for your answer", action: nil, keyEquivalent: "")
            waiting.isEnabled = false
            menu.addItem(waiting)
        }
        let pages = bridge.waitingHandOvers
        if !pages.isEmpty {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            let header = NSMenuItem(title: "Pages for You", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for page in pages {
                let open = NSMenuItem(title: "Open Beside: \(page.host.isEmpty ? "a page" : page.host) — \(page.agent)",
                                      action: #selector(openPage(_:)), keyEquivalent: "")
                open.target = self
                open.representedObject = page.id
                if !page.note.isEmpty { open.toolTip = "\(page.agent) says: “\(page.note)”" }
                menu.addItem(open)
            }
        }
        menu.addItem(.separator())
        let all = NSMenuItem(title: "Stop All Agents", action: #selector(stopAll), keyEquivalent: "")
        all.target = self
        menu.addItem(all)
        let activity = NSMenuItem(title: "Agent Activity…", action: #selector(showActivity), keyEquivalent: "")
        activity.target = self
        menu.addItem(activity)
    }

    @objc private func limitOne(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? NSNumber)?.uint64Value else { return }
        bridge.limitToOwnSession(id)
    }

    @objc private func stopOne(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? NSNumber)?.uint64Value else { return }
        bridge.stop(id)
    }

    @objc private func openPage(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        bridge.openHandOver(id)
    }

    @objc private func stopAll() {
        bridge.stopAll()
    }

    @objc private func showActivity() {
        openActivity()
    }
}
