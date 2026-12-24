// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
#if DEBUG
import os
#endif

/// The window's one address field (`mac-card-chrome` D4): a capsule centred over the
/// active pane, raised on demand or resting on a blank New Tab. `AddressOverlayView`
/// owns where it is; this view owns editing. The suggestions panel never owns focus.
@MainActor
final class ToolbarAddressView: NSView, NSTextFieldDelegate {
    let field = ToolbarAddressField(string: "")
    private let surface = LauncherFieldSurface()
    private let editingIndicator = NSTextField(labelWithString: "")
    let shieldsButton = ChromeButton()
    let readerButton = ChromeButton()
    let passwordButton = ChromeButton()
    private weak var passwordController: PasswordPageController?
    private weak var session: BrowserSession?
    var boundSession: BrowserSession? { session }
    private var editingOriginalURL: URL?
    private var shieldsPresentation: Bool?
    private var pendingFocus = false
    private var pendingSelectAll = true
    private var appliedFocusToken = 0
    private var focusScheduled = false
    private(set) var editing = false
    private var lastPanelAnchor: NSRect?
    private var displayObserver: NSObjectProtocol?
    var onQueryChange: ((String) -> Void)?
    /// A command from the field editor, with the key that sent it (nil when no key did).
    var onCommand: ((Selector, NSEvent?) -> Bool)?
    /// The field lost keyboard focus (a click elsewhere, a sheet): not a put-away.
    var onEndEditing: (() -> Void)?
    /// `endEditing()` ran: the window puts a raised field away.
    var onExplicitEnd: (() -> Void)?
    var onLayout: (() -> Void)?
    var allowsShields: (() -> Bool)?
    /// Whether Reader can be shown or hidden for the bound page.
    var readerAvailable: (() -> Bool)?
    var query: String { field.stringValue }
    /// The field's ink, on its own ground. Page theme colours never reach it (D9).
    var chromeForeground: NSColor {
        var color = NSColor.labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = ChromeTokens.Arc.ink.color(dark: SidebarAppearance.isDark)
        }
        return color
    }
    var containerFillColor: NSColor {
        var color = NSColor.textBackgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = ChromeTokens.Arc.cardGround.color(dark: SidebarAppearance.isDark)
        }
        return color
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Address and Page Controls")
        setAccessibilityIdentifier("toolbar.addressCapsule")
        wantsLayer = true
        addSubview(surface)
        field.registerForDraggedTypes(BrowserDrop.types)
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: ChromeTokens.Arc.fieldFont)
        field.lineBreakMode = .byTruncatingHead
        field.focusRingType = .none
        field.alignment = .left
        // NSTextField configures completion again when it installs its editor.
        field.isAutomaticTextCompletionEnabled = false
        if #available(macOS 15.2, *) { field.allowsWritingTools = false }
        field.capsule = self
        field.delegate = self
        field.cell?.sendsActionOnEndEditing = false
        field.setAccessibilityIdentifier("addressField")
        field.setAccessibilityLabel("Address")
        field.onWindowReady = { [weak self] in self?.scheduleFocus() }
        field.onWillBecomeFirstResponder = { [weak self] in self?.beginEditing() }
        editingIndicator.isSelectable = false
        editingIndicator.setAccessibilityElement(false)
        shieldsButton.identifier = NSUserInterfaceItemIdentifier("toolbar.shields")
        shieldsButton.setAccessibilityIdentifier("toolbar.shields")
        shieldsButton.setAccessibilityLabel("Shields")
        shieldsButton.setAccessibilityHelp("Shows connection info and site protection settings.")
        shieldsButton.isBordered = false
        shieldsButton.imagePosition = .imageOnly
        shieldsButton.focusRingType = .default
        shieldsButton.refusesFirstResponder = false
        shieldsButton.isHidden = true
        readerButton.isBordered = false
        readerButton.imagePosition = .imageOnly
        readerButton.setAccessibilityIdentifier("toolbar.reader")
        readerButton.isHidden = true
        passwordButton.isBordered = false
        passwordButton.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "Password to save")
        passwordButton.toolTip = "Review password to save"
        passwordButton.setAccessibilityIdentifier("toolbar.passwordSave")
        passwordButton.setAccessibilityLabel("Review password to save")
        passwordButton.target = self
        passwordButton.action = #selector(reopenPasswordPrompt(_:))
        passwordButton.isHidden = true
        for child in [editingIndicator, field, passwordButton, readerButton, shieldsButton] as [NSView] {
            addSubview(child)
        }
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.surface.needsDisplay = true }
        }
        refresh()
    }

    deinit {
        if let displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayObserver) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ToolbarAddressView is created in code") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ChromeTokens.Arc.fieldWidth, height: ChromeTokens.Arc.fieldHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tintAddressEditor()
        refresh()
    }

    /// Trailing controls in order from the field's end: password key, Reader, Shields.
    private var trailingControls: [NSButton] {
        [passwordButton, readerButton, shieldsButton].filter { !$0.isHidden }
    }

    override func layout() {
        super.layout()
        surface.frame = bounds
        let padding = ChromeTokens.Arc.fieldPadding
        let glyph = ChromeTokens.Arc.fieldGlyph
        let control = ChromeTokens.Arc.fieldControl
        var right = bounds.width - padding + (control - glyph) / 2
        for button in trailingControls.reversed() {
            right -= control
            button.frame = NSRect(x: right, y: (bounds.height - control) / 2, width: control, height: control)
            right -= 2
        }
        let indicatorWidth = max(glyph, ceil(editingIndicator.cell?.cellSize.width ?? glyph))
        let indicatorHeight = ceil(editingIndicator.cell?.cellSize.height ?? glyph)
        editingIndicator.frame = NSRect(x: padding, y: (bounds.height - indicatorHeight) / 2,
                                        width: indicatorWidth, height: indicatorHeight)
        let textX = padding + indicatorWidth + 10
        let height = field.intrinsicContentSize.height
        field.frame = NSRect(x: textX, y: (bounds.height - height) / 2,
                             width: max(0, right - 6 - textX), height: height)
        // The child window anchors to final geometry, never to compositor samples.
        let anchor = convert(bounds, to: nil)
        if lastPanelAnchor != anchor { lastPanelAnchor = anchor; onLayout?() }
    }

    func bindPasswordPrompt(_ controller: PasswordPageController?) {
        passwordController = controller
        let hidden = controller?.hasSaveIndicator != true
        guard passwordButton.isHidden != hidden else { return }
        passwordButton.isHidden = hidden
        needsLayout = true
    }

    @objc private func reopenPasswordPrompt(_ sender: Any?) {
        passwordController?.reopenSavePrompt()
    }

    /// Binds the field to the window's current tab. The new tab is bound before editing ends,
    /// so the window's `onExplicitEnd` sees it (a New Tab's resting field focuses at once).
    func bind(_ session: BrowserSession) {
        let changed = self.session !== session
        self.session = session
        if changed {
            endEditing()
            appliedFocusToken = session.addressFocusToken
        }
        refresh()
    }

    private func setEnabled(_ enabled: Bool, on button: NSButton) {
        guard button.isEnabled != enabled else { return }
        fadeControlContents(button)
        button.isEnabled = enabled
    }

    func refresh() {
        field.placeholderAttributedString = NSAttributedString(string: "Search or enter address", attributes: [
            .font: NSFont.systemFont(ofSize: ChromeTokens.Arc.fieldFont),
            .foregroundColor: chromeForeground.withAlphaComponent(0.42),
        ])
        if !editing { field.textColor = chromeForeground }
        updateEditingIndicator()
        guard let session else {
            shieldsButton.isHidden = true
            readerButton.isHidden = true
            return
        }
        let pageURL = session.committedURL.flatMap { SessionTab.isCommittedWebURL($0) ? $0 : nil }
        let shieldsOn = pageURL.map {
            SiteShields.resolved(for: $0, context: session.browsingContext).shieldsEnabled
        } ?? false
        let shieldsHidden = pageURL == nil || !session.showingPage
        let readerHidden = readerAvailable?() != true
        if shieldsPresentation != shieldsOn {
            fadeControlContents(shieldsButton)
            shieldsPresentation = shieldsOn
        }
        if shieldsButton.isHidden != shieldsHidden || readerButton.isHidden != readerHidden {
            shieldsButton.isHidden = shieldsHidden
            readerButton.isHidden = readerHidden
            needsLayout = true
        }
        shieldsButton.image = ChromeButton.symbol(shieldsOn ? "shield" : "shield.slash", label: "Shields",
                                                         pointSize: ChromeTokens.Arc.fieldGlyph)
        shieldsButton.contentTintColor = shieldsOn ? chromeForeground : chromeForeground.withAlphaComponent(0.55)
        shieldsButton.toolTipTitle = "Shields"
        shieldsButton.setAccessibilityValue(shieldsOn ? "On" : "Off")
        readerButton.contentTintColor = chromeForeground
        passwordButton.contentTintColor = chromeForeground
        setEnabled(allowsShields?() ?? (pageURL != nil), on: shieldsButton)
        if session.addressFocusToken > appliedFocusToken {
            pendingFocus = true
            scheduleFocus()
        }
    }

    /// Cross-fades a control's glyph when its state changes.
    func fadeControlContents(_ button: NSButton) {
        guard Motion.animates(self) || Motion.crossFades(self) else { return }
        Motion.crossFadeContents(of: button, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
    }

    /// Focuses the field with `text` (the address by default). Synchronous when the field is
    /// on screen, so keys typed right after ⌘T land in it; otherwise on the next turn.
    func focusAddress(text: String? = nil, selectAll: Bool = true) {
        pendingFocus = true
        pendingSelectAll = selectAll
        editingOriginalURL = session?.committedURL
        editing = true
        setQuery(text ?? session?.addressText ?? "")
        if !applyPendingFocus() { scheduleFocus() }
    }

    @discardableResult
    private func applyPendingFocus() -> Bool {
        guard pendingFocus, let window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return false }
        field.focusArmed = true
        let made = window.makeFirstResponder(field)
        guard made, let editor = field.currentEditor() else { return false }
        editing = true
        if pendingSelectAll { editor.selectAll(nil) }
        else { editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0) }
        pendingFocus = false
        appliedFocusToken = session?.addressFocusToken ?? 0
        #if DEBUG
        AddressFocusDiagnostics.applyPendingFocus(token: appliedFocusToken, windowKey: window.isKeyWindow,
            madeFirstResponder: made, editorExists: true, applied: appliedFocusToken)
        #endif
        refresh()
        return true
    }

    private func scheduleFocus() {
        guard pendingFocus, !focusScheduled else { return }
        focusScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focusScheduled = false
            guard self.pendingFocus, let window = self.window, window.attachedSheet == nil else { return }
            if !window.isKeyWindow { WindowOrdering.makeKeyAndOrderFront(window) }
            self.applyPendingFocus()
        }
    }

    func setQuery(_ text: String) {
        if text != editingOriginalURL?.absoluteString { editingOriginalURL = nil }
        // Reassigning identical text reset the selection: the suggestions panel echoes the
        // query back when it opens, which turned the click's select-all into a caret at the
        // end, so typing appended to the URL.
        if field.stringValue != text { field.stringValue = text }
        if let editor = field.currentEditor(), editor.string != text { editor.string = text }
        updateEditingIndicator()
    }

    /// Ends editing on purpose: the window puts a raised field away (`onExplicitEnd`).
    func endEditing() {
        appliedFocusToken = session?.addressFocusToken ?? 0
        pendingFocus = false
        if field.currentEditor() != nil { window?.makeFirstResponder(nil) }
        editing = false
        field.focusArmed = false
        onExplicitEnd?()
        refresh()
    }

    private func beginEditing() {
        // A click that starts editing shows the page's whole address; a blank New Tab keeps
        // its draft.
        if !editing, let url = session?.committedURL {
            editingOriginalURL = url
            setQuery(url.absoluteString)
        }
        editing = true
        field.textColor = chromeForeground
        tintAddressEditor()
    }

    private func updateEditingIndicator() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = URLComponents(string: text)
        let location = !text.contains(where: \.isWhitespace) &&
            (components?.scheme != nil || text.contains(".") || text.hasPrefix("localhost"))
        let value = NSMutableAttributedString(string: "")
        let committed = editingOriginalURL != nil && editingOriginalURL == session?.committedURL
            && field.stringValue == editingOriginalURL?.absoluteString
        let isFile = components?.scheme?.lowercased() == "file"
        let security = committed && !isFile ? session?.connectionSecurity : nil
        let ink = chromeForeground.withAlphaComponent(0.55)
        if security == .notSecure {
            value.append(NSAttributedString(string: "Not Secure", attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: ink,
            ]))
        } else if let image = NSImage(systemSymbolName: security == .secure ? "lock.fill" :
            (isFile ? "doc" : (location || committed ? "globe" : "magnifyingglass")), accessibilityDescription: nil) {
            let glyph = ChromeTokens.Arc.fieldGlyph
            let attachment = NSTextAttachment()
            attachment.image = image.withSymbolConfiguration(.init(pointSize: glyph, weight: .regular)
                .applying(.init(paletteColors: [ink])))
            attachment.bounds = NSRect(x: 0, y: -2, width: glyph, height: glyph)
            value.append(NSAttributedString(attachment: attachment))
        }
        appendCaptureIndicators(to: value)
        editingIndicator.setAccessibilityLabel(session?.captureLabels.joined(separator: ", "))
        if editingIndicator.attributedStringValue != value {
            editingIndicator.attributedStringValue = value
            needsLayout = true
        }
    }

    private func appendCaptureIndicators(to value: NSMutableAttributedString) {
        guard let session else { return }
        for (symbol, label) in zip(session.captureSymbols, session.captureLabels) {
            value.append(NSAttributedString(string: "  "))
            let attachment = NSTextAttachment()
            attachment.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular).applying(.init(paletteColors: [.systemGreen])))
            attachment.bounds = NSRect(x: 0, y: -1, width: 13, height: 13)
            value.append(NSAttributedString(attachment: attachment))
        }
    }

    private func tintAddressEditor() {
        guard editing, let editor = field.currentEditor() as? NSTextView else { return }
        tintAddressEditor(editor)
    }

    fileprivate func tintAddressEditor(_ editor: NSTextView) {
        let ink = chromeForeground
        editor.drawsBackground = false
        editor.appearance = effectiveAppearance
        editor.textColor = ink
        editor.insertionPointColor = ink
        editor.font = .systemFont(ofSize: ChromeTokens.Arc.fieldFont)
        var selection = NSColor.clear
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selection = Self.selectionBackground(strip: containerFillColor, fill: containerFillColor,
                                                 accent: .controlAccentColor, foreground: ink)
        }
        editor.selectedTextAttributes = [
            .backgroundColor: selection,
            .foregroundColor: ink,
        ]
    }

    static func composite(_ overlay: NSColor, over background: NSColor) -> NSColor {
        let top = overlay.usingColorSpace(.sRGB) ?? .clear
        let base = background.usingColorSpace(.sRGB) ?? .white
        let alpha = top.alphaComponent
        return NSColor(srgbRed: top.redComponent * alpha + base.redComponent * (1 - alpha),
                       green: top.greenComponent * alpha + base.greenComponent * (1 - alpha),
                       blue: top.blueComponent * alpha + base.blueComponent * (1 - alpha), alpha: 1)
    }

    static func contrastRatio(_ first: NSColor, _ second: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            let rgb = color.usingColorSpace(.sRGB) ?? .black
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    static func themedFill(strip: NSColor, foreground: NSColor, step: CGFloat) -> NSColor {
        let fill = composite(foreground.withAlphaComponent(step), over: strip)
        guard contrastRatio(foreground, fill) < 4.5 else { return fill }
        let opposite: NSColor = contrastRatio(foreground, .black) > contrastRatio(foreground, .white) ? .black : .white
        return composite(opposite.withAlphaComponent(step), over: strip)
    }

    static func secondaryForeground(_ foreground: NSColor, over background: NSColor) -> NSColor {
        for step in 60...100 {
            let candidate = foreground.withAlphaComponent(CGFloat(step) / 100)
            if contrastRatio(composite(candidate, over: background), background) >= 4.5 { return candidate }
        }
        return foreground
    }

    static func selectionBackground(strip: NSColor, fill: NSColor, accent: NSColor,
                                    foreground: NSColor, startingAlpha: Int = 35) -> NSColor {
        let base = composite(fill, over: strip)
        // Prefer the accent wash, reducing its opacity before trying a neutral wash.
        for (color, start) in [(accent, startingAlpha), (foreground, min(22, startingAlpha))] {
            for step in stride(from: start, through: 0, by: -1) {
                let candidate = color.withAlphaComponent(CGFloat(step) / 100)
                if contrastRatio(foreground, composite(candidate, over: base)) >= 4.5 { return candidate }
            }
        }
        // Near the foreground crossover, even the capsule fill can reduce contrast.
        // Shade toward the opposite neutral until the selected text is readable.
        let neutral: NSColor = contrastRatio(foreground, .black) > contrastRatio(foreground, .white) ? .black : .white
        for step in 22...100 {
            let candidate = neutral.withAlphaComponent(CGFloat(step) / 100)
            if contrastRatio(foreground, composite(candidate, over: base)) >= 4.5 { return candidate }
        }
        return neutral
    }

    func controlTextDidBeginEditing(_ obj: Notification) { beginEditing() }
    func controlTextDidChange(_ obj: Notification) {
        editingOriginalURL = nil
        updateEditingIndicator()
        onQueryChange?(field.stringValue)
    }
    /// Focus left the field. A raised field stays up; the window decides (`onEndEditing`).
    func controlTextDidEndEditing(_ obj: Notification) {
        editing = false
        onEndEditing?()
        refresh()
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        onCommand?(selector, (textView as? ToolbarAddressEditor)?.keyInFlight) ?? false
    }
}



private final class ToolbarAddressCell: NSTextFieldCell {
    private lazy var addressEditor: ToolbarAddressEditor = {
        let editor = ToolbarAddressEditor(frame: .zero)
        LauncherFieldEditor.configure(editor)
        return editor
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        addressEditor.browser = controlView.window?.windowController as? BrowserWindowController
        addressEditor.addressField = controlView as? ToolbarAddressField
        return addressEditor
    }

    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let editor = super.setUpFieldEditorAttributes(textObj)
        if let textView = editor as? NSTextView,
           let field = controlView as? ToolbarAddressField,
           let addressView = field.capsule as? ToolbarAddressView {
            // AppKit can reset attributes before currentEditor() is available.
            addressView.tintAddressEditor(textView)
        }
        return editor
    }
}

final class ToolbarAddressField: NSTextField {
    override class var cellClass: AnyClass? {
        get { ToolbarAddressCell.self }
        set { }
    }

    override func accessibilityFrame() -> NSRect {
        let frame = super.accessibilityFrame()
        guard let capsule else { return frame }
        let clipped = frame.intersection(capsule.accessibilityFrame())
        return clipped.isEmpty ? .zero : clipped
    }

    var onDropText: ((String) -> Bool)?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        BrowserDrop.text(from: sender.draggingPasteboard) != nil ? .copy : []
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        acceptDrop(from: sender.draggingPasteboard)
    }
    @discardableResult
    func acceptDrop(from pasteboard: NSPasteboard) -> Bool {
        guard let text = BrowserDrop.text(from: pasteboard) else { return false }
        return onDropText?(text) ?? false
    }

    var onWindowReady: (() -> Void)?
    var onWillBecomeFirstResponder: (() -> Void)?
    /// Set by an explicit Open Location or New Tab. A window becoming key must not edit the field.
    var focusArmed = false
    private var keyObserver: NSObjectProtocol?

    weak var capsule: NSView?
    override func becomeFirstResponder() -> Bool {
        if !focusArmed, !Self.userIsMovingFocus { return false }
        onWillBecomeFirstResponder?()
        let became = super.becomeFirstResponder()
        if became {
            currentEditor()?.selectAll(nil)
            // AppKit makes a clicked view first responder before it sends the click.
            if NSApp.currentEvent?.type == .leftMouseDown { clickStartedEditing = true }
        }
        return became
    }

    /// Set when this click is the one that started editing; its mouseDown then keeps the
    /// select-all instead of letting AppKit place the caret where the click landed.
    private var clickStartedEditing = false

    /// The first click on the field selects all of it, as in Safari. AppKit's own
    /// tracking placed the caret where the click landed and later updates left it at the
    /// end, so typing appended to the URL. Clicks while editing are
    /// AppKit's, so the caret can still be placed.
    override func mouseDown(with event: NSEvent) {
        let wasEditing = currentEditor() != nil
        focusArmed = true
        if clickStartedEditing {
            clickStartedEditing = false
            currentEditor()?.selectAll(nil)
            return
        }
        super.mouseDown(with: event)
        if !wasEditing { currentEditor()?.selectAll(nil) }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusArmed = false }
        return resigned
    }

    /// Click and Tab may focus the field. Anything else waits for `focusArmed`.
    private static var userIsMovingFocus: Bool {
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown:
            return true
        default:
            return false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        guard let window else { return }
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.onWindowReady?()
        }
        onWindowReady?()
    }

    deinit {
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
        }
    }
}

#if DEBUG
/// Temporary Open Location diagnostics. Silent unless launched with `--rain-focus-diagnostics`.
enum AddressFocusDiagnostics {
    static let enabled = ProcessInfo.processInfo.arguments.contains("--rain-focus-diagnostics")
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "AddressFocus")

    static func focusAddress(token: Int) {
        guard enabled else { return }
        logger.notice("phase=focusAddress token=\(token, privacy: .public)")
    }

    static func updateNSView(focusToken: Int, applied: Int) {
        guard enabled else { return }
        logger.notice(
            "phase=updateNSView focusToken=\(focusToken, privacy: .public) applied=\(applied, privacy: .public)"
        )
    }

    static func applyPendingFocus(
        token: Int,
        windowKey: Bool,
        madeFirstResponder: Bool,
        editorExists: Bool,
        applied: Int
    ) {
        guard enabled else { return }
        let appActive = NSApp.isActive
        logger.notice(
            "phase=applyPendingFocus token=\(token, privacy: .public) appActive=\(appActive, privacy: .public) windowKey=\(windowKey, privacy: .public) madeFirstResponder=\(madeFirstResponder, privacy: .public) editorExists=\(editorExists, privacy: .public) applied=\(applied, privacy: .public)"
        )
    }
}
#endif

/// Only the address field uses this editor; page and other text menus stay native.
final class ToolbarAddressEditor: NSTextView {
    weak var addressField: ToolbarAddressField?

    override func accessibilityFrame() -> NSRect {
        let frame = super.accessibilityFrame()
        guard let capsule = addressField?.capsule else { return frame }
        let clipped = frame.intersection(capsule.accessibilityFrame())
        return clipped.isEmpty ? .zero : clipped
    }

    weak var browser: BrowserWindowController?

    /// Selection moves reach the window, which takes a caret move or a click as accepting a
    /// completion (`mac-address-suggestions` D7).
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !stillSelecting { browser?.addressSelectionChanged(self) }
    }

    /// The key this editor is handling. A command it sends (Return) reads its modifiers from
    /// this key: `NSApp.currentEvent` is the app's last dequeued event, which a key the window
    /// is handed never replaces, so it can be an older event with ⌘ held.
    private(set) var keyInFlight: NSEvent?

    override func keyDown(with event: NSEvent) {
        let outer = keyInFlight
        keyInFlight = event
        defer { keyInFlight = outer }
        // AppKit binds no command to ⌘Return or ⌥⌘Return, so the field would only beep. Send
        // them as Return; the window reads the modifiers from this key and opens the address in
        // a new pane or the floating pane. While an input method is composing, the key stays its own.
        if Self.isCommandReturn(event), !hasMarkedText() {
            doCommand(by: #selector(NSResponder.insertNewline(_:)))
            return
        }
        super.keyDown(with: event)
    }

    /// ⌘Return or ⌥⌘Return (Return or the keypad's Enter).
    static func isCommandReturn(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        return flags == .command || flags == [.command, .option]
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { enabledTextCheckingTypes = 0 }
        return became
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
    }

    override init(frame: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        registerForDraggedTypes(BrowserDrop.types)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes(BrowserDrop.types)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        BrowserDrop.text(from: sender.draggingPasteboard) != nil ? .copy : []
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let text = BrowserDrop.text(from: sender.draggingPasteboard) else { return false }
        return browser?.navigateDroppedAddress(text) ?? false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event) else { return nil }
        if let index = menu.items.firstIndex(where: { $0.action == #selector(NSText.paste(_:)) }) {
            let item = NSMenuItem(title: "Paste and Go", action: #selector(BrowserWindowController.pasteAndGo(_:)), keyEquivalent: "")
            item.target = browser
            menu.insertItem(item, at: index + 1)
        }
        return menu
    }
}
