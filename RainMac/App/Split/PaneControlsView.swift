// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// What a pane's hover control does (mac-pane-controls D3).
/// In capsule order: Close leads, away from the corner where pages put their own buttons.
enum PaneControl: CaseIterable {
    case close, newPane, zoom, float
}

/// The capsule of controls shown over a pane's top-trailing corner while the pointer is near
/// the pane's top edge. It never draws a bar across the pane (the card has no top line).
/// The shared capsule bar with Rain's icon buttons (`mac-controls` slice 4).
final class PaneControlsView: ChromeCapsuleBar {
    static let height: CGFloat = 28
    static let inset: CGFloat = 8
    /// The band under a pane's top edge that shows its controls.
    static let hoverBand: CGFloat = 44

    var onControl: ((PaneControl) -> Void)?
    /// The pane these controls belong to while shown.
    var paneID: UUID?
    private var buttons: [PaneControl: ChromeButton] = [:]
    private let stack = NSStackView()

    init() {
        super.init(glass: false)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pane controls")
        setAccessibilityIdentifier("paneControls")
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        // The capsule's width is set from the stack's fitting width; the stack only hangs
        // from the leading edge, so a capsule laid out at zero width never conflicts.
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
        for control in PaneControl.allCases {
            let button = ChromeButton()
            button.target = self
            button.action = #selector(pressButton(_:))
            button.contentTintColor = .secondaryLabelColor
            // Shown only while the pointer is in a pane's top band, so keyboard focus would be
            // stranded when it hides; the menus carry New Pane ⌘↩ and Zoom ⇧⌘↩.
            button.refusesFirstResponder = true
            button.nestsInCapsule = true
            button.tag = PaneControl.allCases.firstIndex(of: control) ?? 0
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
                button.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
            ])
            buttons[control] = button
            stack.addArrangedSubview(button)
        }
        setZoomed(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PaneControlsView is created in code") }

    /// Zoom reads Exit Zoom while the pane is zoomed. Tooltips name the menu commands' keys.
    func setZoomed(_ zoomed: Bool) {
        configure(.newPane, "New Pane", "plus.rectangle.on.rectangle", "paneControls.newPane",
                  key: #selector(BrowserWindowController.newSplit(_:)))
        configure(.zoom, zoomed ? "Exit Zoom" : "Zoom Pane",
                  zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", "paneControls.zoom",
                  key: #selector(BrowserWindowController.toggleZoomPane(_:)))
        configure(.float, "Float Pane", "macwindow.on.rectangle", "paneControls.float",
                  key: #selector(BrowserWindowController.floatPane(_:)))
        configure(.close, "Close Pane", "xmark", "paneControls.close", key: nil)
    }

    func setEnabled(_ enabled: Bool, for control: PaneControl) { buttons[control]?.isEnabled = enabled }
    /// A control that doesn't apply here is left out of the capsule.
    func setAvailable(_ available: Bool, for control: PaneControl) { buttons[control]?.isHidden = !available }
    func isEnabled(_ control: PaneControl) -> Bool { buttons[control]?.isEnabled == true }
    /// Presses a control as a click would. Tests and accessibility use this.
    func press(_ control: PaneControl) { buttons[control]?.performClick(nil) }

    var preferredWidth: CGFloat { stack.fittingSize.width }

    private func configure(_ control: PaneControl, _ title: String, _ symbol: String, _ identifier: String, key: Selector?) {
        guard let button = buttons[control] else { return }
        button.image = SidebarSymbol.image(symbol, size: .row, description: title)
        button.setToolTip(title: title, shortcutAction: key)
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier(identifier)
    }

    @objc private func pressButton(_ sender: NSButton) {
        onControl?(PaneControl.allCases[sender.tag])
    }

    /// Clicks on the capsule's padding go nowhere, never to the page under it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        return super.hitTest(point) ?? (frame.contains(point) ? self : nil)
    }

    override func mouseDown(with event: NSEvent) {}
}
