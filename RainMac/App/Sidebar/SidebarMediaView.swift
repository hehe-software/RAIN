// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

@MainActor
final class SidebarMediaView: NSView, NSMenuItemValidation {
    private let titleLabel = NSTextField(labelWithString: "")
    private let favicon = NSImageView()
    private let monogram = MonogramView()
    private let iconSlot = NSView()
    private let spinner = NSProgressIndicator()
    private let titleRow = NSStackView()
    private let controls = NSStackView()
    private let column = NSStackView()
    private let play = ChromeButton()
    private let mute = ChromeButton()
    private let pip = ChromeButton()
    private let go = ChromeButton()
    private let dismiss = ChromeButton()
    private var height: NSLayoutConstraint!
    private var tracking: NSTrackingArea?
    private var wantsShown = false
    private var revealGeneration = MotionGeneration()
    private var playSymbol = ""
    private var muteSymbol = ""
    private var pipSymbol = ""
    private var showedSpinner = false
    private weak var session: BrowserSession?
    var onGoToTab: ((UUID) -> Void)?
    var onDismiss: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = ChromeTokens.Arc.tileRadius
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("sidebar.media")
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        favicon.symbolConfiguration = .init(pointSize: 16, weight: .regular)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        configure(play, symbol: "play.fill", label: "Play", action: #selector(playPause))
        // Transport is filled, as the system's players draw it; the three beside it are one
        // outline family (`mac-sidebar-details`).
        configure(mute, symbol: "speaker.wave.2", label: "Mute", action: #selector(toggleMute))
        configure(pip, symbol: "pip.enter", label: "Float Video", action: #selector(toggleFloat))
        configure(go, symbol: "arrow.right.circle", label: "Go to Tab", action: #selector(goToTab))
        configure(dismiss, symbol: "xmark", label: "Dismiss", action: #selector(dismissMedia), size: 11)
        dismiss.alphaValue = 0
        dismiss.wantsLayer = true
        // Unseen until the pointer is over the tile, so never a Tab stop: the tile's menu has Dismiss.
        dismiss.refusesFirstResponder = true
        favicon.wantsLayer = true
        spinner.wantsLayer = true
        titleRow.wantsLayer = true
        titleRow.orientation = .horizontal
        titleRow.spacing = 4
        iconSlot.translatesAutoresizingMaskIntoConstraints = false
        [favicon, monogram, spinner].forEach { view in
            view.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(view)
            NSLayoutConstraint.activate([
                view.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                view.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
                view.widthAnchor.constraint(equalToConstant: 16), view.heightAnchor.constraint(equalToConstant: 16)
            ])
        }
        // Dismiss takes the icon's place under the pointer, as a tab's close button does. Beside
        // the title it held its width while hidden, and cut the title short of an empty space.
        dismiss.translatesAutoresizingMaskIntoConstraints = false
        iconSlot.addSubview(dismiss)
        NSLayoutConstraint.activate([
            dismiss.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
            dismiss.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor)
        ])
        [iconSlot, titleLabel].forEach { titleRow.addArrangedSubview($0) }
        controls.orientation = .horizontal
        controls.spacing = 4
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        [play, spacer, mute, pip, go].forEach { controls.addArrangedSubview($0) }
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(titleRow)
        column.addArrangedSubview(controls)
        addSubview(column)
        height = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            height, column.centerYAnchor.constraint(equalTo: centerYAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            titleRow.widthAnchor.constraint(equalTo: column.widthAnchor),
            titleRow.heightAnchor.constraint(equalToConstant: 24),
            controls.heightAnchor.constraint(equalToConstant: 24),
            controls.widthAnchor.constraint(equalTo: column.widthAnchor),
            iconSlot.widthAnchor.constraint(equalToConstant: 24), iconSlot.heightAnchor.constraint(equalToConstant: 22),
            favicon.widthAnchor.constraint(equalToConstant: 16), favicon.heightAnchor.constraint(equalToConstant: 16),
            spinner.widthAnchor.constraint(equalToConstant: 16), spinner.heightAnchor.constraint(equalToConstant: 16)
        ])
        for view in [titleRow, controls, column, favicon, spinner, titleLabel, play, mute, pip, go, dismiss] {
            view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        // Widths are ideals, including while the compact overlay passes through
        // zero width. Stack minimums may never force the sidebar wider.
        for view in [self, titleRow, controls, column, favicon, spinner, play, mute, pip, go, dismiss] {
            for constraint in view.constraints where constraint.firstAttribute == .width ||
                constraint.firstAttribute == .leading || constraint.firstAttribute == .trailing {
                constraint.priority = .init(999)
            }
        }
        menu = SidebarMediaMenu.makeMenu(target: self)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        isHidden = true
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }

    private func configure(_ button: NSButton, symbol: String, label: String, action: Selector, size: CGFloat = ChromeTokens.symbolRow) {
        (button as? ChromeButton)?.zone = .column
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.symbolConfiguration = .init(pointSize: size, weight: .medium)
        button.imagePosition = .imageOnly
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = action
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier("media." + label)
        button.widthAnchor.constraint(equalToConstant: ChromeTokens.Control.small).isActive = true
        button.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.small).isActive = true
    }

    func apply(_ session: BrowserSession?, collapsed: Bool, favicon image: NSImage? = nil) {
        self.session = session
        guard let session, let state = session.sidebarMedia.current else {
            setShown(false)
            return
        }
        let title = SidebarMediaState.displayTitle(tab: session.title, media: state.title)
        if titleLabel.stringValue != title, wantsShown { Motion.crossFadeContents(of: titleRow, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade) }
        titleLabel.stringValue = title
        toolTip = title
        setAccessibilityLabel("Now Playing, " + title)
        // Pause while anything in the tab plays with sound, not only the followed element (D1).
        let playing = session.sidebarMedia.isPlaying
        setSymbol(play, name: playing ? "pause.fill" : "play.fill", stored: playSymbol)
        playSymbol = playing ? "pause.fill" : "play.fill"
        play.setAccessibilityLabel(playing ? "Pause" : "Play")
        play.toolTip = playing ? "Pause" : "Play"
        play.contentTintColor = playing ? .labelColor : .secondaryLabelColor
        setSymbol(mute, name: state.muted ? "speaker.slash" : "speaker.wave.2", stored: muteSymbol)
        muteSymbol = state.muted ? "speaker.slash" : "speaker.wave.2"
        mute.setAccessibilityLabel(state.muted ? "Unmute" : "Mute")
        mute.toolTip = state.muted ? "Unmute" : "Mute"
        // System Picture in Picture can't show from a sandboxed web view on macOS: the button
        // floats the video in Rain's own panel instead (mac-floating-videos).
        let floating = session.floatingVideo != nil
        setSymbol(pip, name: floating ? "pip.exit" : "pip.enter", stored: pipSymbol)
        pipSymbol = floating ? "pip.exit" : "pip.enter"
        pip.setAccessibilityLabel(floating ? "Return Video to Tab" : "Float Video")
        pip.toolTip = floating ? "Return Video to Tab" : "Float Video"
        updateWidthVisibility()
        let nextSpinner = session.isPageLoading
        if showedSpinner != nextSpinner, wantsShown {
            Motion.crossFadeContents(of: titleRow, duration: Motion.crossFades(titleRow) ? Motion.reduced : Motion.crossFade)
        }
        showedSpinner = nextSpinner
        if favicon.image !== image, wantsShown { Motion.crossFadeContents(of: iconSlot, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade) }
        monogram.monogram = session.committedURL?.absoluteString ?? title
        favicon.image = image
        let hasIcon = image != nil && image !== SidebarSiteIcon.globe
        favicon.isHidden = nextSpinner || !hasIcon
        monogram.isHidden = nextSpinner || hasIcon
        spinner.isHidden = !nextSpinner
        if nextSpinner { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        needsDisplay = true
        setShown(true)
    }

    private func setSymbol(_ button: NSButton, name: String, stored: String) {
        guard stored != name else { return }
        if wantsShown, !stored.isEmpty {
            button.wantsLayer = true
            Motion.crossFadeContents(of: button, duration: Motion.crossFades(button) ? Motion.reduced : Motion.crossFade)
        }
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    private func restingHeight() -> CGFloat { 56 }

    override func layout() {
        updateWidthVisibility()
        super.layout()
    }

    private var offersFloat: Bool {
        session.map { FloatingVideos.shared.offersFloat(for: $0) } ?? false
    }

    private func updateWidthVisibility() {
        let narrow = bounds.width < 120
        let hidden = [narrow, narrow, narrow || bounds.width < 146 || !offersFloat,
            narrow || bounds.width < 172, narrow]
        if [titleRow.isHidden, mute.isHidden, pip.isHidden, go.isHidden, dismiss.isHidden] != hidden {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        titleRow.isHidden = narrow
        mute.isHidden = narrow
        pip.isHidden = narrow || bounds.width < 146 || !offersFloat
        go.isHidden = narrow || bounds.width < 172
        dismiss.isHidden = narrow
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let session, !session.closed, session.webView != nil,
              let state = session.sidebarMedia.current,
              let action = menuItem.representedObject as? String else { return false }
        if action == "playPause" { menuItem.title = session.sidebarMedia.isPlaying ? "Pause" : "Play" }
        if action == "mute" { menuItem.title = state.muted ? "Unmute" : "Mute" }
        if action == "float" { menuItem.title = session.floatingVideo != nil ? "Return Video to Tab" : "Float Video" }
        return action != "float" || FloatingVideos.shared.offersFloat(for: session)
    }

    @objc func performMediaAction(_ sender: NSMenuItem) {
        guard validateMenuItem(sender) else { return }
        switch sender.representedObject as? String {
        case "playPause": playPause()
        case "mute": toggleMute()
        case "float": toggleFloat()
        case "go": goToTab()
        case "dismiss": dismissMedia()
        default: break
        }
    }

    private func setShown(_ shown: Bool) {
        let targetHeight = shown ? restingHeight() : 0
        if wantsShown == shown {
            if shown { springHeight(to: restingHeight()) }
            return
        }
        let finishLayout = Motion.crossFades(self) ? Motion.captureLayout(of: superview ?? self) : {}
        wantsShown = shown
        // A tile dismissed under the pointer gets no mouseExited: the next one starts with its icon.
        SidebarMotion.fade(dismiss, to: 0, duration: 0)
        for view in [favicon, monogram, spinner] as [NSView] { SidebarMotion.fade(view, to: 1, duration: 0) }
        let token = revealGeneration.next()
        if shown, isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            alphaValue = 0
            layer?.opacity = 0
            CATransaction.commit()
            isHidden = false
        }
        let finish = Motion.completion(after: Motion.crossFades(self) ? Motion.reduced : Motion.chrome.appKitDuration, token: token,
            isCurrent: { [weak self] token in self?.revealGeneration.isCurrent(token) == true }, run: { [weak self] in
            guard let self, self.revealGeneration.isCurrent(token), !self.wantsShown else { return }
            if Motion.crossFades(self), let parent = self.superview { Motion.crossFadeContents(of: parent, duration: Motion.reduced) }
            Motion.setConstant(self.height, 0)
            self.isHidden = true
        })
        if !Motion.animates(self) && !Motion.crossFades(self) {
            Motion.setConstant(height, shown ? restingHeight() : 0)
            alphaValue = shown ? 1 : 0
            layer?.opacity = shown ? 1 : 0
            isHidden = !shown
            return
        }
        if Motion.crossFades(self) {
            Motion.setConstant(height, targetHeight)
            SidebarMotion.fade(self, to: shown ? 1 : 0, duration: 0)
            isHidden = !shown
            superview?.layoutSubtreeIfNeeded()
            finishLayout()
            return
        }
        Motion.animate(.chrome, in: self, changes: {
            Motion.setConstant(self.height, targetHeight, animated: true)
        }, completion: shown ? nil : finish)
        SidebarMotion.fade(self, to: shown ? 1 : 0, duration: Motion.chrome.duration)
    }

    private func springHeight(to constant: CGFloat) {
        guard abs(height.constant - constant) > 0.5 else { return }
        if Motion.animates(self) {
            Motion.animate(.chrome, in: self, changes: {
                Motion.setConstant(self.height, constant, animated: true)
            })
            return
        }
        let finishLayout = Motion.crossFades(self) ? Motion.captureLayout(of: superview ?? self) : {}
        Motion.setConstant(height, constant)
        superview?.layoutSubtreeIfNeeded()
        finishLayout()
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        // A tile on the sidebar column: the column's opaque tile grey, as the pinned tiles beside
        // it (`mac-controls` D2, D6j).
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ChromeTokens.Arc.tileRest(dark: SidebarAppearance.isDark).cgColor
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self)
        tracking = area
        addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) {
        guard !dismiss.isHidden else { return }
        showDismiss(true)
    }
    override func mouseExited(with event: NSEvent) { showDismiss(false) }

    private func showDismiss(_ shown: Bool) {
        let duration = SidebarMotion.opacityDuration(for: dismiss, preferred: Motion.feedback)
        SidebarMotion.fade(dismiss, to: shown ? 1 : 0, duration: duration)
        for view in [favicon, monogram, spinner] as [NSView] {
            view.wantsLayer = true
            SidebarMotion.fade(view, to: shown ? 0 : 1, duration: duration)
        }
    }
    @objc private func playPause() {
        guard let session, !session.closed, let webView = session.webView else { return }
        // State changes arrive through the media events. A page may reject play.
        Task { @MainActor in await session.sidebarMedia.togglePlayback(in: webView) }
    }
    @objc private func toggleMute() { run("mute") }
    @objc private func toggleFloat() {
        guard let session, !session.closed else { return }
        let id = session.id
        FloatingVideos.shared.toggle(session) { [weak self] in self?.onGoToTab?(id) }
    }
    @objc private func goToTab() { if let session { onGoToTab?(session.id) } }
    @objc private func dismissMedia() { onDismiss?(); session?.sidebarMedia.dismiss() }
    private func run(_ action: String) {
        guard let session, !session.closed, let webView = session.webView else { return }
        Task { @MainActor in
            // State changes arrive through the media events. A page may reject play.
            _ = try? await session.sidebarMedia.command(action, in: webView)
        }
    }
}

/// Menu bar routing keeps all actions keyboard-accessible in collapsed chrome.
@MainActor
final class SidebarMediaMenu: NSObject, NSMenuItemValidation {
    static let shared = SidebarMediaMenu()

    static func makeMenu(target: AnyObject) -> NSMenu {
        let menu = NSMenu(title: "Now Playing")
        for (title, action) in [("Play", "playPause"), ("Mute", "mute"),
                                ("Float Video", "float"), ("Go to Tab", "go"), ("Dismiss", "dismiss")] {
            let item = NSMenuItem(title: title, action: #selector(SidebarMediaView.performMediaAction(_:)), keyEquivalent: "")
            item.representedObject = action
            item.target = target
            menu.addItem(item)
        }
        return menu
    }

    private var control: SidebarMediaView? {
        BrowserImportPrivacy.owningController(from: NSApp.keyWindow)?.sidebarMediaControl
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        control?.validateMenuItem(menuItem) == true
    }

    @objc func performMediaAction(_ sender: NSMenuItem) {
        control?.performMediaAction(sender)
    }
}
