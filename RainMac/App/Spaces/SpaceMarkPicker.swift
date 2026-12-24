// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Eight colors and the symbol grid. Used by New Space and by the profile editor.
/// The state lives here; the controls are two rows (`colorControl`, `symbolControl`)
/// that a form can lay out under its own labels (spec 3.15).
@MainActor
final class SpaceMarkPicker: NSView {
    private(set) var symbol: String
    private(set) var colorName: String
    let colorControl: SpaceColorSwatchRow
    let symbolControl: SpaceSymbolGrid
    private let colorLabel = NSTextField(labelWithString: "Color")
    private let symbolLabel = NSTextField(labelWithString: "Symbol")

    init(symbol: String, colorName: String) {
        self.symbol = symbol
        self.colorName = SpacePalette.colors.contains { $0.name == colorName } ? colorName : SpacePalette.defaultColor
        colorControl = SpaceColorSwatchRow(selected: self.colorName)
        symbolControl = SpaceSymbolGrid(selected: self.symbol, tintName: self.colorName)
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: Self.preferredHeight))
        colorControl.onPick = { [weak self] name in
            self?.pickColor(name)
        }
        symbolControl.onPick = { [weak self] name in
            self?.pickSymbol(name)
        }
        colorLabel.font = .systemFont(ofSize: 13)
        symbolLabel.font = .systemFont(ofSize: 13)
        for view in [colorLabel, colorControl, symbolLabel, symbolControl] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            colorLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            colorLabel.topAnchor.constraint(equalTo: topAnchor),
            colorControl.leadingAnchor.constraint(equalTo: leadingAnchor),
            colorControl.topAnchor.constraint(equalTo: colorLabel.bottomAnchor, constant: ChromeTokens.space4),
            symbolLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            symbolLabel.topAnchor.constraint(equalTo: colorControl.bottomAnchor, constant: ChromeTokens.space8),
            symbolControl.leadingAnchor.constraint(equalTo: leadingAnchor),
            symbolControl.topAnchor.constraint(equalTo: symbolLabel.bottomAnchor, constant: ChromeTokens.space4),
        ])
        setAccessibilityIdentifier("spaceMarkPicker")
        setAccessibilityLabel("Color and symbol")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SpaceMarkPicker is created in code")
    }

    static let preferredHeight: CGFloat = 176

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.preferredHeight)
    }

    func setMark(symbol: String, colorName: String) {
        self.symbol = symbol
        if SpacePalette.colors.contains(where: { $0.name == colorName }) {
            self.colorName = colorName
        }
        refreshControls()
    }

    func pickColor(_ name: String) {
        guard SpacePalette.colors.contains(where: { $0.name == name }) else { return }
        colorName = name
        refreshControls()
    }

    func pickSymbol(_ name: String) {
        guard SpacePalette.symbols.contains(where: { $0.name == name }) else { return }
        symbol = name
        refreshControls()
    }

    private func refreshControls() {
        colorControl.selected = colorName
        symbolControl.selected = symbol
        symbolControl.tintName = colorName
    }
}

/// Twenty-point swatches, eight points apart, with a two-point selection ring.
@MainActor
final class SpaceColorSwatchRow: NSView {
    var keyboardChoices: [NSView] { buttons }
    var selected: String {
        didSet {
            refreshSelection()
            needsDisplay = true
        }
    }
    var onPick: ((String) -> Void)?

    private static let swatchSize: CGFloat = 20
    private static let spacing: CGFloat = 8
    private static var rowWidth: CGFloat {
        CGFloat(SpacePalette.colors.count) * swatchSize + CGFloat(max(0, SpacePalette.colors.count - 1)) * spacing
    }
    private var buttons: [NSButton] = []

    init(selected: String) {
        self.selected = selected
        super.init(frame: NSRect(x: 0, y: 0, width: Self.rowWidth, height: Self.swatchSize))
        for entry in SpacePalette.colors {
            let button = SpaceKeyboardButton()
            button.setButtonType(.pushOnPushOff)
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(pick(_:))
            button.tag = buttons.count
            button.identifier = NSUserInterfaceItemIdentifier("space.color.\(entry.name)")
            button.setAccessibilityLabel(entry.title)
            button.toolTip = entry.title
            button.refusesFirstResponder = false
            addSubview(button)
            buttons.append(button)
        }
        setAccessibilityIdentifier("spaceColorRow")
        refreshSelection()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SpaceColorSwatchRow is created in code")
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.rowWidth, height: Self.swatchSize)
    }

    override func layout() {
        super.layout()
        let side = Self.swatchSize
        let gaps = CGFloat(max(1, buttons.count - 1))
        let spacing = min(Self.spacing, max(0, (bounds.width - CGFloat(buttons.count) * side) / gaps))
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: CGFloat(index) * (side + spacing), y: (bounds.height - side) / 2, width: side, height: side)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, button) in buttons.enumerated() {
            let name = SpacePalette.colors[index].name
            SpaceTint.color(named: name).setFill()
            NSBezierPath(ovalIn: button.frame).fill()
            if name == selected {
                let outer = button.frame.insetBy(dx: 1, dy: 1)
                let ring = NSBezierPath(ovalIn: outer)
                ring.lineWidth = 2
                NSColor.controlAccentColor.setStroke()
                ring.stroke()
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func refreshSelection() {
        for (index, button) in buttons.enumerated() {
            button.state = SpacePalette.colors[index].name == selected ? .on : .off
            button.setAccessibilitySelected(button.state == .on)
        }
    }

    @objc private func pick(_ sender: NSButton) {
        guard SpacePalette.colors.indices.contains(sender.tag) else { return }
        onPick?(SpacePalette.colors[sender.tag].name)
    }
}

/// The 8 × 3 symbol grid at 28 pt. The selected symbol is tinted on the controls' selected
/// wash at radius 9 (`mac-controls` D6j; was spec 3.15's `quaternaryLabelColor` at 6), the same
/// drawing in the New Session popover and the Edit Session and Profiles windows.
@MainActor
final class SpaceSymbolGrid: NSView {
    var selected: String {
        didSet { refresh() }
    }
    var tintName: String {
        didSet { refresh() }
    }
    var onPick: ((String) -> Void)?

    private var buttons: [NSButton] = []

    init(selected: String, tintName: String) {
        self.selected = selected
        self.tintName = tintName
        super.init(frame: NSRect(x: 0, y: 0, width: 8 * ChromeTokens.formSwatch,
                                 height: 3 * ChromeTokens.formSwatch))
        for entry in SpacePalette.symbols {
            let button = SpaceKeyboardButton()
            button.setButtonType(.pushOnPushOff)
            button.isBordered = false
            button.image = SidebarSymbol.image(entry.name, pointSize: 14, description: entry.title)
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(pick(_:))
            button.tag = buttons.count
            button.identifier = NSUserInterfaceItemIdentifier("space.symbol.\(entry.name)")
            button.setAccessibilityLabel(entry.title)
            button.toolTip = entry.title
            button.refusesFirstResponder = false
            addSubview(button)
            buttons.append(button)
        }
        setAccessibilityIdentifier("spaceSymbolGrid")
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SpaceSymbolGrid is created in code")
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 8 * ChromeTokens.formSwatch, height: 3 * ChromeTokens.formSwatch)
    }

    override func layout() {
        super.layout()
        let side = ChromeTokens.formSwatch
        let columns = 8
        for (index, button) in buttons.enumerated() {
            let column = index % columns
            let row = index / columns
            button.frame = NSRect(
                x: CGFloat(column) * side,
                y: CGFloat(row) * side,
                width: side,
                height: side
            )
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // The chosen cell takes the controls' selected wash (`mac-controls` D6j).
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        for (index, button) in buttons.enumerated() where SpacePalette.symbols[index].name == selected {
            ChromeTokens.Control.wash(.pressed, dark: dark).setFill()
            NSBezierPath(
                roundedRect: button.frame.insetBy(dx: 1, dy: 1),
                xRadius: ChromeTokens.Control.radius,
                yRadius: ChromeTokens.Control.radius
            ).fill()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func refresh() {
        Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        for (index, button) in buttons.enumerated() {
            let isSelected = SpacePalette.symbols[index].name == selected
            button.state = isSelected ? .on : .off
            button.setAccessibilitySelected(isSelected)
            button.contentTintColor = isSelected ? SpaceTint.color(named: tintName) : .secondaryLabelColor
        }
        needsDisplay = true
    }

    @objc private func pick(_ sender: NSButton) {
        guard SpacePalette.symbols.indices.contains(sender.tag) else { return }
        onPick?(SpacePalette.symbols[sender.tag].name)
    }
}

/// Keep space form choices in the Tab chain regardless of Full Keyboard Access.
@MainActor
class SpaceKeyboardButton: NSButton {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
final class SpaceKeyboardPopUpButton: NSPopUpButton {
    override var acceptsFirstResponder: Bool { true }
}
