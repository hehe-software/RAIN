// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The window's toast at the bottom of the page column (`mac-tab-selection` D6): a line of text
/// and one button, "Closed 12 tabs · Restore ⇧⌘T". Rain's capsule bar on its material, never
/// glass (glass vanished over white pages). It stays 8 s, held while the pointer is over it.
@MainActor
final class WindowToast: ChromeCapsuleBar {
    static let height: CGFloat = 40
    static let duration: TimeInterval = 8
    /// Left after the pointer leaves, at least.
    static let afterHover: TimeInterval = 4

    private let fill = ToastFill()
    private let label = NSTextField(labelWithString: "")
    private let button = ChromeBarButton(title: "", key: nil)
    private let stack = NSStackView()
    private var onAction: (() -> Void)?
    private var onEnd: (() -> Void)?
    private var timer: Timer?
    private var deadline = Date.distantFuture
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var generation = MotionGeneration()
    private(set) var isShown = false

    init() {
        super.init(glass: false)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("windowToast")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.isPrimary = true
        button.target = self
        button.action = #selector(act)
        button.setAccessibilityIdentifier("windowToast.action")
        stack.setViews([label, button], in: .leading)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = ChromeTokens.Control.gap + 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: ChromeTokens.Control.labelInset + 2, bottom: 0, right: ChromeTokens.Control.barInset + 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // An opaque ground under the material: over a white page the material alone read as a
        // faint grey with the page showing through.
        fill.autoresizingMask = [.width, .height]
        contentView.addSubview(fill)
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    var message: String { label.stringValue }
    var actionTitle: String { button.title }
    var preferredWidth: CGFloat { ceil(stack.fittingSize.width) }

    /// Shows the toast, or changes it in place when it already shows (the text cross-fades).
    /// `onEnd` runs once when it leaves: timed out, dismissed or replaced.
    func show(message: String, action: String, key: String?, onAction: @escaping () -> Void, onEnd: (() -> Void)? = nil) {
        let previousEnd = self.onEnd
        self.onEnd = nil
        previousEnd?()
        let replacing = isShown
        if replacing, Motion.animates(self) || Motion.crossFades(self) {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.overlayOut)
        }
        label.stringValue = message
        button.title = action
        button.key = key
        button.toolTip = key.map { "\(action) (\($0))" } ?? action
        setAccessibilityLabel(message)
        self.onAction = onAction
        self.onEnd = onEnd
        isShown = true
        superview?.needsLayout = true
        deadline = Date().addingTimeInterval(Self.duration)
        armTimer()
        if !replacing { appear() }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: key.map { "\(message). \(action) with \(Self.spoken($0))." } ?? message,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Leaves now. `animated` false hides at once (the window is closing).
    func dismiss(animated: Bool = true) {
        guard isShown else { return }
        isShown = false
        // A toast hidden under the pointer hears no exit: the next one starts unhovered.
        hovering = false
        timer?.invalidate()
        timer = nil
        let end = onEnd
        onEnd = nil
        onAction = nil
        end?()
        let token = generation.next()
        guard animated, let layer, Motion.animates(self) || Motion.crossFades(self) else {
            isHidden = true
            return
        }
        Motion.fade(layer, to: 0, duration: Motion.animates(self) ? Motion.overlayOut : Motion.reduced) { [weak self] in
            guard let self, self.generation.isCurrent(token) else { return }
            self.isHidden = true
            self.layer?.opacity = 1
        }
    }

    /// The action runs before the toast leaves: leaving ends what it offers (a private window
    /// forgets its closed batch), which would leave Restore nothing to restore.
    @objc private func act() {
        guard let action = onAction else { return }
        onAction = nil
        action()
        dismiss()
    }

    /// Runs the button's action, as a click does (⌘Z, ⇧⌘T and tests).
    func performAction() { act() }

    private func appear() {
        _ = generation.next()
        isHidden = false
        guard let layer, Motion.animates(self) || Motion.crossFades(self) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        if Motion.animates(self) {
            superview?.layoutSubtreeIfNeeded()
            ChromeTokens.centerScalePivot(self)
            let scale = ChromeTokens.previewStartScale
            let rise = CABasicAnimation(keyPath: "transform")
            let below = (superview?.isFlipped ?? false) ? ChromeTokens.Control.barRise : -ChromeTokens.Control.barRise
            rise.fromValue = CATransform3DTranslate(CATransform3DMakeScale(scale, scale, 1), 0, below, 0)
            rise.toValue = CATransform3DIdentity
            rise.duration = Motion.overlayIn
            rise.timingFunction = Motion.curve
            rise.preferredFrameRateRange = Motion.frameRate
            layer.add(rise, forKey: "rain.rise")
        }
        Motion.fade(layer, to: 1, duration: Motion.animates(self) ? Motion.overlayIn : Motion.reduced)
    }

    private func armTimer() {
        timer?.invalidate()
        guard !hovering else { timer = nil; return }
        let left = max(0.1, deadline.timeIntervalSinceNow)
        timer = Timer.scheduledTimer(withTimeInterval: left, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    override func layout() {
        super.layout()
        fill.frame = contentView.bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        timer?.invalidate()
        timer = nil
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        guard isShown else { return }
        deadline = max(deadline, Date().addingTimeInterval(Self.afterHover))
        armTimer()
    }

    private static func spoken(_ key: String) -> String {
        key.replacingOccurrences(of: "⇧", with: "Shift ").replacingOccurrences(of: "⌘", with: "Command ")
            .replacingOccurrences(of: "⌥", with: "Option ")
    }
}

/// The toast's ground: near the page card's white in light, a raised grey in dark.
private final class ToastFill: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = NSColor(white: dark ? 0.19 : 0.985, alpha: 1).cgColor
    }
}
