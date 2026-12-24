// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Where a Reader web view navigation goes. The document load is the one HTML string
/// we just handed the view. Any later http(s) navigation opens in the originating tab.
enum ReaderLinkDecision: Equatable {
    case showDocument
    case openInTab(URL)
    case cancel
}

/// Content rules copied from the originating tab before the Reader web view exists.
/// An empty list with `requiresRules` means Shields are on but nothing could be attached,
/// so the document is rendered without remote images.
struct ReaderContentRules {
    var lists: [WKContentRuleList]
    var requiresRules: Bool

    static let blockingUnavailable = ReaderContentRules(lists: [], requiresRules: true)

    var allowRemoteImages: Bool {
        !lists.isEmpty || !requiresRules
    }
}

/// One navigation the Reader delegate decided. Tests read this; production does not branch on it.
struct ReaderNavigationRecord: Equatable {
    var url: String
    var action: String
}

enum ReaderNavigationPolicy {
    /// `acceptingDocument` is the load started by `loadHTMLString`. WebKit's navigation type for that load varies, so the flag alone keeps the article in the reader. Every later http(s) navigation opens in the originating tab.
    static func decide(type _: WKNavigationType, url: URL?, acceptingDocument: Bool) -> ReaderLinkDecision {
        if acceptingDocument {
            return .showDocument
        }
        if let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return .openInTab(url)
        }
        return .cancel
    }
}

/// Article page. JavaScript stays off and the data store is nonpersistent, so the
/// sanitized document cannot run script or touch the profile's website data.
/// Content rules from the originating tab are installed before the web view exists.
/// Later generations are swapped in place, new lists first, and every rerender refreshes
/// them. Remote images stay out of the document until a generation is attached.
@MainActor
final class ReaderViewController: NSViewController, WKNavigationDelegate, LiveContentRulesApplying, NSPopoverDelegate {
    let webView: WKWebView
    var onOpenLink: (URL) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onSettings: (BrowserReaderSettings) -> Void = { _ in }
    /// Decisions from `decidePolicyFor`, including the document load.
    private(set) var decidedNavigations: [ReaderNavigationRecord] = []

    private(set) var displayedArticle: ReaderArticle?
    private var settings = BrowserReaderSettings()
    private var pendingDocumentLoad = false
    private var awaitingDocumentFade = false
    private var documentNavigation: WKNavigation?
    private var renderedID: UUID?
    private var renderedSettings: BrowserReaderSettings?
    private var renderedDark: Bool?
    private var renderedAutomaticColors: String?
    private var closingSettings = false
    private var allowRemoteImages: Bool
    private var attachedLists: [WKContentRuleList] = []
    private var baselineRules: ReaderContentRules
    private var currentContentRules: () -> ReaderContentRules
    private let chrome = NSVisualEffectView()
    private let titleField = NSTextField(labelWithString: "Reader")
    private let settingsButton = ChromeButton()
    private let doneButton = ChromeButton()
    private let popover = NSPopover()
    private var settingsController: ReaderSettingsController?

    private(set) var backgroundColor: NSColor = .textBackgroundColor

    init(contentRules: ReaderContentRules = .blockingUnavailable) {
        let configuration = BrowserRuntime.makeWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = false
        configuration.defaultWebpagePreferences = preferences
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        for list in contentRules.lists {
            configuration.userContentController.add(list)
        }
        attachedLists = contentRules.lists
        allowRemoteImages = contentRules.allowRemoteImages
        baselineRules = contentRules
        currentContentRules = { contentRules }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        self.webView = webView
        super.init(nibName: nil, bundle: nil)
        webView.navigationDelegate = self
        currentContentRules = { [weak self] in
            self?.baselineRules ?? .blockingUnavailable
        }
        LiveContentRules.shared.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ReaderViewController is created in code")
    }

    deinit {
        MainActor.assumeIsolated {
            LiveContentRules.shared.remove(self)
            webView.navigationDelegate = nil
            webView.stopLoading()
        }
    }

    /// The overlay points this at the originating tab so a rerender sees that tab's Shields,
    /// including a generation published after the Reader opened.
    func bindContentRules(_ provider: @escaping () -> ReaderContentRules) {
        currentContentRules = provider
    }

    var isShowingSettings: Bool { popover.isShown }

    override func loadView() {
        let root = ReaderRootView()
        root.wantsLayer = true
        root.onAppearanceChange = { [weak self] in
            guard let self, let article = self.displayedArticle else { return }
            self.render(article: article, settings: self.settings)
        }
        view = root
        chrome.material = .headerView
        chrome.blendingMode = .withinWindow
        chrome.state = .followsWindowActiveState
        chrome.wantsLayer = true
        chrome.translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        configure(settingsButton, title: "Appearance", symbol: "textformat.size", key: nil, action: #selector(showSettings(_:)))
        settingsButton.setAccessibilityLabel("Reader Settings")
        settingsButton.setAccessibilityIdentifier("reader-settings")
        configure(doneButton, title: "Done", symbol: "xmark", key: "esc", action: #selector(closeReader(_:)))
        doneButton.setAccessibilityIdentifier("reader-done")
        root.addSubview(chrome)
        root.addSubview(webView)
        chrome.addSubview(titleField)
        chrome.addSubview(settingsButton)
        chrome.addSubview(doneButton)
        NSLayoutConstraint.activate([
            chrome.topAnchor.constraint(equalTo: root.topAnchor),
            chrome.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            chrome.heightAnchor.constraint(equalToConstant: ChromeTokens.headerStrip),
            titleField.leadingAnchor.constraint(equalTo: chrome.leadingAnchor, constant: 16),
            titleField.centerYAnchor.constraint(equalTo: chrome.centerYAnchor),
            doneButton.trailingAnchor.constraint(equalTo: chrome.trailingAnchor, constant: -12),
            doneButton.centerYAnchor.constraint(equalTo: chrome.centerYAnchor),
            settingsButton.trailingAnchor.constraint(equalTo: doneButton.leadingAnchor, constant: -8),
            settingsButton.centerYAnchor.constraint(equalTo: chrome.centerYAnchor),
            webView.topAnchor.constraint(equalTo: chrome.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = true
        applyChrome()
    }

    func render(article: ReaderArticle, settings: BrowserReaderSettings) {
        let settings = settings.clamped()
        let dark = isDark
        let resolvedColors = automaticColors
        let colorKey = settings.theme == .automatic ? resolvedColors.background + resolvedColors.text : nil
        displayedArticle = article
        self.settings = settings
        let imagesBefore = allowRemoteImages
        install(rulesToInstall(liveFallback: nil))
        guard renderedID != article.id || renderedSettings != settings || renderedDark != dark || renderedAutomaticColors != colorKey || imagesBefore != allowRemoteImages else {
            return
        }
        applyChrome()
        renderedID = article.id
        renderedSettings = settings
        renderedDark = dark
        renderedAutomaticColors = colorKey
        pendingDocumentLoad = true
        let document = article.document(settings: settings, dark: dark, allowRemoteImages: allowRemoteImages, automaticColors: resolvedColors)
        awaitingDocumentFade = true
        let load: () -> Void = { [weak self] in
            guard let self else { return }
            self.awaitingDocumentFade = false
            self.documentNavigation = self.webView.loadHTMLString(document, baseURL: article.url)
            if self.documentNavigation == nil {
                self.pendingDocumentLoad = false
                self.revealDocument()
            }
        }
        if !webView.isHidden {
            Motion.crossFadeContents(of: view,
                duration: Motion.crossFades(view) ? Motion.reduced : Motion.crossFade)
            webView.isHidden = true
        }
        load()
    }

    /// Adds lists the Reader does not have yet, then removes lists the new generation dropped.
    /// A new object for an identifier already attached is left in place so removing the previous
    /// object cannot drop that identifier.
    func replaceContentRules(_ lists: [WKContentRuleList]) {
        install(rulesToInstall(liveFallback: lists))
    }

    func detach() {
        awaitingDocumentFade = false
        pendingDocumentLoad = false
        webView.isHidden = false
        LiveContentRules.shared.remove(self)
        popover.close()
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    /// Shields-off keeps images and installs nothing. Shields-on with no list yet omits images.
    /// A live push supplies the generation when the tab's own lookup is still empty.
    private func rulesToInstall(liveFallback: [WKContentRuleList]?) -> ReaderContentRules {
        let provided = currentContentRules()
        guard provided.requiresRules else { return provided }
        if !provided.lists.isEmpty { return provided }
        let published = liveFallback ?? LiveContentRules.shared.publishedLists
        if let published, !published.isEmpty {
            return ReaderContentRules(lists: published, requiresRules: true)
        }
        return provided
    }

    private func install(_ rules: ReaderContentRules) {
        if !rules.requiresRules || rules.lists.isEmpty {
            removeAttachedLists()
            allowRemoteImages = rules.allowRemoteImages
            return
        }
        applyInstalledLists(rules.lists)
        allowRemoteImages = true
    }

    private func applyInstalledLists(_ lists: [WKContentRuleList]) {
        let controller = webView.configuration.userContentController
        let incomingIDs = Set(lists.map(\.identifier))
        var attachedByID: [String: WKContentRuleList] = [:]
        for list in attachedLists {
            attachedByID[list.identifier] = list
        }
        for list in lists where attachedByID[list.identifier] == nil {
            controller.add(list)
            attachedByID[list.identifier] = list
        }
        for list in attachedLists where !incomingIDs.contains(list.identifier) {
            controller.remove(list)
        }
        attachedLists = lists.map { attachedByID[$0.identifier] ?? $0 }
    }

    private func removeAttachedLists() {
        guard !attachedLists.isEmpty else { return }
        let controller = webView.configuration.userContentController
        for list in attachedLists {
            controller.remove(list)
        }
        attachedLists = []
    }

    override func cancelOperation(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }
        onClose()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let accepting = pendingDocumentLoad
        let url = navigationAction.request.url
        switch ReaderNavigationPolicy.decide(
            type: navigationAction.navigationType,
            url: url,
            acceptingDocument: accepting
        ) {
        case .showDocument:
            record(url, action: "show")
            pendingDocumentLoad = false
            decisionHandler(.allow)
        case .openInTab(let url):
            record(url, action: "open")
            decisionHandler(.cancel)
            onOpenLink(url)
        case .cancel:
            record(url, action: "cancel")
            decisionHandler(.cancel)
        }
    }

    private func record(_ url: URL?, action: String) {
        decidedNavigations.append(ReaderNavigationRecord(url: url?.absoluteString ?? "", action: action))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !awaitingDocumentFade, navigation === documentNavigation else { return }
        pendingDocumentLoad = false
        revealDocument()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !awaitingDocumentFade, navigation === documentNavigation else { return }
        pendingDocumentLoad = false
        revealDocument()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !awaitingDocumentFade, navigation === documentNavigation else { return }
        pendingDocumentLoad = false
        revealDocument()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        awaitingDocumentFade = false
        pendingDocumentLoad = false
        revealDocument()
    }

    private func revealDocument() {
        if webView.isHidden {
            Motion.crossFadeContents(of: view,
                duration: Motion.crossFades(view) ? Motion.reduced : (Motion.animates(view) ? Motion.crossFade : 0))
            webView.isHidden = false
        }
    }

    private var isDark: Bool {
        let appearance = view.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var automaticColors: (background: String, text: String) {
        var result = (background: "#ffffff", text: "#000000")
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            func hex(_ color: NSColor) -> String {
                guard let rgb = color.usingColorSpace(.sRGB) else { return "#000000" }
                return String(format: "#%02x%02x%02x", Int((rgb.redComponent * 255).rounded()),
                              Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
            }
            result = (hex(.textBackgroundColor), hex(.labelColor))
        }
        return result
    }

    private func applyChrome() {
        Motion.crossFadeContents(of: view, duration: Motion.crossFades(view) ? Motion.reduced : Motion.crossFade)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let colors = settings.theme == .automatic ? automaticColors : settings.theme.colors(dark: isDark)
            backgroundColor = NSColor(readerHex: colors.background)
            let text = NSColor(readerHex: colors.text)
            view.layer?.backgroundColor = backgroundColor.cgColor
            chrome.layer?.backgroundColor = SidebarAppearance.reduceTransparency ? backgroundColor.cgColor : nil
            titleField.textColor = .secondaryLabelColor
            webView.underPageBackgroundColor = backgroundColor
            settingsButton.contentTintColor = text
            doneButton.contentTintColor = text
        }
    }

    /// Rain's icon button (`mac-controls` slice 4); `key` is one Reader handles itself (Escape).
    private func configure(_ button: ChromeButton, title: String, symbol: String?, key: String?, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.target = self
        button.action = action
        button.setAccessibilityLabel(title)
        button.setToolTip(title: key.map { "\(title) (\($0))" } ?? title, shortcutAction: nil)
        button.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: title) }?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
            button.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
        ])
    }

    @objc private func showSettings(_ sender: Any?) {
        let controller = settingsController ?? ReaderSettingsController { [weak self] settings in
            guard let self else { return }
            self.settings = settings
            self.onSettings(settings)
        }
        settingsController = controller
        controller.sync(settings, dark: isDark)
        popover.contentViewController = controller
        closingSettings = false
        popover.animates = !Motion.reduceMotion
        if Motion.reduceMotion {
            controller.loadViewIfNeeded()
            controller.view.wantsLayer = true
            controller.view.layer?.opacity = 0
        }
        popover.show(relativeTo: settingsButton.bounds, of: settingsButton, preferredEdge: .minY)
        if Motion.reduceMotion, let layer = controller.view.layer {
            Motion.fade(layer, to: 1, duration: Motion.reduced)
        }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        guard let content = popover.contentViewController?.view,
              Motion.crossFades(content), let layer = content.layer else { return true }
        guard !closingSettings else { return false }
        closingSettings = true
        Motion.fade(layer, to: 0, duration: Motion.reduced) { [weak self, weak popover] in
            popover?.close()
            self?.closingSettings = false
        }
        return false
    }

    @objc private func closeReader(_ sender: Any?) {
        onClose()
    }
}

@MainActor
private final class ReaderRootView: NSView {
    var onAppearanceChange: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onAppearanceChange?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

@MainActor
private final class ReaderSettingsController: NSViewController {
    private var settings: BrowserReaderSettings
    private let onChange: (BrowserReaderSettings) -> Void
    private let fontPopup = NSPopUpButton()
    private let percentLabel = NSTextField(labelWithString: "")
    private let systemButton = NSButton(checkboxWithTitle: "System Background", target: nil, action: nil)
    private var swatches: [ThemeSwatch] = []
    private var dark = false

    init(onChange: @escaping (BrowserReaderSettings) -> Void) {
        self.settings = BrowserReaderSettings()
        self.onChange = onChange
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ReaderSettingsController is created in code")
    }

    func sync(_ settings: BrowserReaderSettings, dark: Bool) {
        self.settings = settings.clamped()
        self.dark = dark
        guard isViewLoaded else { return }
        reflect()
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 148))
        view = root
        let fontLabel = NSTextField(labelWithString: "Font")
        fontLabel.font = .systemFont(ofSize: 12)
        fontLabel.translatesAutoresizingMaskIntoConstraints = false
        fontPopup.translatesAutoresizingMaskIntoConstraints = false
        fontPopup.target = self
        fontPopup.action = #selector(fontChanged(_:))
        fontPopup.setAccessibilityIdentifier("reader-font")
        for font in ReaderFont.allCases {
            fontPopup.addItem(withTitle: font.title)
            fontPopup.lastItem?.representedObject = font.rawValue
        }
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.distribution = .equalSpacing
        row.translatesAutoresizingMaskIntoConstraints = false
        for theme in [ReaderTheme.white, .sepia, .gray, .black] {
            let swatch = ThemeSwatch(theme: theme)
            swatch.target = self
            swatch.action = #selector(selectTheme(_:))
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatch.widthAnchor.constraint(equalToConstant: 28).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 28).isActive = true
            swatches.append(swatch)
            row.addArrangedSubview(swatch)
        }
        let smaller = sizeButton("A−", action: #selector(decreaseSize(_:)), identifier: "reader-text-smaller")
        smaller.setAccessibilityLabel("Decrease Text Size")
        let larger = sizeButton("A+", action: #selector(increaseSize(_:)), identifier: "reader-text-larger")
        larger.setAccessibilityLabel("Increase Text Size")
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        percentLabel.alignment = .center
        percentLabel.translatesAutoresizingMaskIntoConstraints = false
        systemButton.translatesAutoresizingMaskIntoConstraints = false
        systemButton.target = self
        systemButton.action = #selector(toggleSystem(_:))
        systemButton.font = .systemFont(ofSize: 12)
        let sizeRow = NSStackView(views: [smaller, percentLabel, larger])
        sizeRow.orientation = .horizontal
        sizeRow.spacing = 8
        sizeRow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(fontLabel)
        root.addSubview(fontPopup)
        root.addSubview(row)
        root.addSubview(sizeRow)
        root.addSubview(systemButton)
        NSLayoutConstraint.activate([
            fontLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            fontLabel.centerYAnchor.constraint(equalTo: fontPopup.centerYAnchor),
            fontPopup.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            fontPopup.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            fontPopup.leadingAnchor.constraint(greaterThanOrEqualTo: fontLabel.trailingAnchor, constant: 8),
            row.topAnchor.constraint(equalTo: fontPopup.bottomAnchor, constant: 12),
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            sizeRow.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 12),
            sizeRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            systemButton.centerYAnchor.constraint(equalTo: sizeRow.centerYAnchor),
            systemButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            systemButton.leadingAnchor.constraint(greaterThanOrEqualTo: sizeRow.trailingAnchor, constant: 8),
            percentLabel.widthAnchor.constraint(equalToConstant: 44),
        ])
        preferredContentSize = root.frame.size
        reflect()
    }

    private func reflect() {
        percentLabel.stringValue = "\(Int((settings.scale * 100).rounded()))%"
        let raw = settings.font.rawValue
        if let index = fontPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == raw }) {
            fontPopup.selectItem(at: index)
        }
        systemButton.state = settings.theme == .automatic ? .on : .off
        let implied: ReaderTheme = dark ? .black : .white
        for swatch in swatches {
            let selected = settings.theme == swatch.theme || (settings.theme == .automatic && swatch.theme == implied)
            swatch.state = selected ? .on : .off
            swatch.needsDisplay = true
        }
    }

    private func commit() {
        settings = settings.clamped()
        reflect()
        onChange(settings)
    }

    private func sizeButton(_ title: String, action: Selector, identifier: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.setAccessibilityIdentifier(identifier)
        return button
    }

    @objc private func fontChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let font = ReaderFont(rawValue: raw) else { return }
        settings.font = font
        commit()
    }

    @objc private func selectTheme(_ sender: ThemeSwatch) {
        settings.theme = sender.theme
        commit()
    }

    @objc private func toggleSystem(_ sender: NSButton) {
        settings.theme = sender.state == .on ? .automatic : (dark ? .black : .white)
        commit()
    }

    @objc private func decreaseSize(_ sender: Any?) {
        settings.scale = ((settings.scale * 10).rounded() - 1) / 10
        commit()
    }

    @objc private func increaseSize(_ sender: Any?) {
        settings.scale = ((settings.scale * 10).rounded() + 1) / 10
        commit()
    }
}

@MainActor
private final class ThemeSwatch: NSButton {
    let theme: ReaderTheme

    init(theme: ReaderTheme) {
        self.theme = theme
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        setAccessibilityLabel(theme.title)
        setAccessibilityIdentifier("reader-theme-\(theme.rawValue)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ThemeSwatch is created in code")
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colors = theme.colors(dark: dark)
        let circle = bounds.insetBy(dx: 4, dy: 4)
        NSColor(readerHex: colors.background).setFill()
        NSBezierPath(ovalIn: circle).fill()
        NSColor.labelColor.withAlphaComponent(0.28).setStroke()
        let outline = NSBezierPath(ovalIn: circle)
        outline.lineWidth = 1
        outline.stroke()
        guard state == .on else { return }
        NSColor(readerHex: colors.text).setStroke()
        let mark = NSBezierPath()
        let mid = NSPoint(x: bounds.midX, y: bounds.midY)
        mark.move(to: NSPoint(x: mid.x - 5, y: mid.y - 1))
        mark.line(to: NSPoint(x: mid.x - 1.5, y: mid.y - 4.5))
        mark.line(to: NSPoint(x: mid.x + 5.5, y: mid.y + 4))
        mark.lineWidth = 1.6
        mark.lineCapStyle = .round
        mark.lineJoinStyle = .round
        mark.stroke()
    }
}

private extension NSColor {
    convenience init(readerHex hex: String) {
        var value: UInt64 = 0
        let body = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        Scanner(string: body).scanHexInt64(&value)
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xff) / 255,
            green: CGFloat((value >> 8) & 0xff) / 255,
            blue: CGFloat(value & 0xff) / 255,
            alpha: 1
        )
    }
}
