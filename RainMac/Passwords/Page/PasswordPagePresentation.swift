// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Native transient surfaces. Owns no credential values beyond visible field labels.
@MainActor
final class PasswordPagePresentation {
    private var popover: NSPopover?
    private var panel: NSPanel?
    private var monitor: Any?
    private var confirmation: Task<Void, Never>?
    /// Between the field and the suggestions under (or over) it.
    private static let fieldGap: CGFloat = 4
    /// The offer the panel shows and where its field was, so the same offer again leaves it in
    /// place, and a field that moved gets the panel placed again.
    private var shownFor: (documentID: String, token: Int, rect: CGRect)?

    func dismiss() {
        popover?.close(); popover = nil
        hidePanel()
        confirmation?.cancel()
    }
    func hidePanel() {
        if let panel { panel.parent?.removeChildWindow(panel); panel.close() }
        panel = nil
        shownFor = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
    // MARK: The save prompt (`mac-controls` D6i)

    /// What the prompt says for a model: its title, the reason a save failed, and its default button.
    struct PromptWords: Equatable {
        let title: String
        let reason: String?
        let primary: String

        init(_ model: PasswordPageController.Prompt) {
            if let error = model.errorMessage {
                self.init(title: "Couldn’t Save Password", reason: error, primary: "Retry")
            } else if model.isUpdate {
                self.init(title: "Update Password?", reason: nil, primary: "Update")
            } else {
                self.init(title: "Save Password?", reason: nil, primary: "Save")
            }
        }
        init(title: String, reason: String?, primary: String) {
            self.title = title
            self.reason = reason
            self.primary = primary
        }
    }

    struct PromptActions {
        var save: () -> Void = {}
        var copy: () -> Void = {}
        var never: () -> Void = {}
        var notNow: () -> Void = {}
    }

    /// Wide enough for Never for This Website, Not Now and Update in one row.
    private static let promptWidth: CGFloat = 340
    private static let promptInset: CGFloat = 16
    private static let promptIcon: CGFloat = 24
    private static let promptIconGap: CGFloat = 10

    /// `icon` is the site's, from the favicon cache, given only when the login is the tab's own site.
    func showPrompt(_ model: PasswordPageController.Prompt?, controller: PasswordPageController, anchor: NSView,
                    icon: NSImage? = nil) {
        popover?.close(); popover = nil
        guard let model, anchor.window != nil else { return }
        hidePanel()
        let login = model.candidate.login
        let p = NSPopover()
        p.behavior = .transient
        p.animates = Motion.animates(anchor)
        p.contentViewController = Self.prompt(PromptWords(model), site: login.origin.displayHost, username: login.username,
                                              icon: icon, actions: PromptActions(
            save: { [weak controller] in Task { await controller?.savePrompt() } },
            copy: { [weak controller] in controller?.copyPassword() },
            never: { [weak controller] in controller?.neverForSite() },
            notNow: { [weak controller] in controller?.notNow() }))
        popover = p
        p.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    func saved(anchor: NSView) {
        guard anchor.window != nil else { return }
        popover?.close()
        let p = NSPopover()
        p.behavior = .transient
        p.animates = Motion.animates(anchor)
        p.contentViewController = Self.savedContent()
        popover = p
        p.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        confirmation?.cancel()
        confirmation = Task { [weak self, weak p] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            p?.close()
            self?.confirmation = nil
        }
    }

    /// The site's icon (or a key) beside the title and the site; under them the login, with
    /// Copy Password; then one row of buttons, Save (or Update, or Retry) the default.
    private static func prompt(_ words: PromptWords, site: String, username: String, icon: NSImage?,
                               actions: PromptActions) -> NSViewController {
        let textWidth = promptWidth - 2 * promptInset - promptIcon - promptIconGap

        let mark = NSImageView()
        if let icon, let sized = icon.copy() as? NSImage {
            // At the sidebar's size, so a 32 px icon stays sharp; centred in the column.
            sized.size = NSSize(width: 16, height: 16)
            mark.image = sized
            mark.imageScaling = .scaleNone
        } else {
            mark.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
            mark.contentTintColor = .secondaryLabelColor
            mark.imageScaling = .scaleNone
        }
        mark.setAccessibilityElement(false)
        mark.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([mark.widthAnchor.constraint(equalToConstant: promptIcon),
                                     mark.heightAnchor.constraint(equalToConstant: promptIcon)])

        var column: [NSView] = [label(words.title, style: .headline, wrapWidth: textWidth),
                                label(site, style: .subheadline, color: .secondaryLabelColor)]
        if let reason = words.reason {
            column.append(label(reason, style: .subheadline, color: .secondaryLabelColor, wrapWidth: textWidth))
        }
        let siteLabel = column[1]
        let loginStart = column.count
        if !username.isEmpty {
            // Truncated at the end, so the "@" stays; the whole name is in the tooltip.
            let name = label(username, style: .body)
            name.lineBreakMode = .byTruncatingTail
            name.toolTip = username
            column.append(name)
        }
        // Eight dots whatever the password's length.
        let dots = label(String(repeating: "•", count: 8), style: .body, color: .secondaryLabelColor)
        dots.setAccessibilityElement(false)
        let copy = PasswordPromptButton(symbol: "doc.on.doc", label: "Copy Password", perform: {})
        copy.perform = { [weak copy] in
            actions.copy()
            copy?.showCopied()
        }
        let secret = NSStackView(views: [dots, copy])
        secret.orientation = .horizontal
        secret.spacing = 2
        column.append(secret)
        let text = NSStackView(views: column)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        if words.reason != nil { text.setCustomSpacing(6, after: siteLabel) }
        text.setCustomSpacing(10, after: column[loginStart - 1])
        text.translatesAutoresizingMaskIntoConstraints = false
        text.widthAnchor.constraint(equalToConstant: textWidth).isActive = true

        let header = NSStackView(views: [mark, text])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = promptIconGap

        let never = PasswordPromptButton(title: "Never for This Website", perform: actions.never)
        never.bezelStyle = .accessoryBarAction
        never.showsBorderOnlyWhileMouseInside = true
        never.controlSize = .small
        never.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        let notNow = PasswordPromptButton(title: "Not Now", perform: actions.notNow)
        notNow.keyEquivalent = "\u{1b}"
        let primary = PasswordPromptButton(title: words.primary, perform: actions.save)
        primary.keyEquivalent = "\r"
        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.addView(never, in: .leading)
        buttons.addView(notNow, in: .trailing)
        buttons.addView(primary, in: .trailing)
        // Never's title starts on the prompt's inset; its hover bezel reaches into the margin.
        let titleWidth = never.font.map { (never.title as NSString).size(withAttributes: [.font: $0]).width } ?? 0
        let bezelPadding = max(0, (never.intrinsicContentSize.width - titleWidth) / 2).rounded()
        // Tab starts at the default button, then goes in reading order.
        primary.nextKeyView = copy
        copy.nextKeyView = never
        never.nextKeyView = notNow
        notNow.nextKeyView = primary

        let body = NSView()
        for view in [header, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: body.topAnchor),
            header.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            header.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            buttons.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: -bezelPadding),
            buttons.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        let controller = surface(body, width: promptWidth,
                                 inset: NSEdgeInsets(top: promptInset, left: promptInset, bottom: promptInset, right: promptInset))
        controller.firstButton = primary
        return controller
    }

    /// Password saved: one row, a checkmark and the words.
    private static func savedContent() -> NSViewController {
        let check = NSImageView()
        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        check.contentTintColor = .systemGreen
        check.setAccessibilityElement(false)
        let row = NSStackView(views: [check, label("Password saved", style: .body)])
        row.orientation = .horizontal
        row.spacing = 6
        return surface(row, width: nil, inset: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 16))
    }

    private static func label(_ text: String, style: NSFont.TextStyle, color: NSColor = .labelColor,
                              wrapWidth: CGFloat? = nil) -> NSTextField {
        let field = wrapWidth == nil ? NSTextField(labelWithString: text) : NSTextField(wrappingLabelWithString: text)
        field.font = .preferredFont(forTextStyle: style)
        field.textColor = color
        field.isSelectable = false
        if let wrapWidth {
            field.preferredMaxLayoutWidth = wrapWidth
        } else {
            // A long address or host truncates in the middle and never widens the prompt.
            field.lineBreakMode = .byTruncatingMiddle
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        return field
    }

    /// The popover's content, sized to `body` (it was a fixed height per view).
    private static func surface(_ body: NSView, width: CGFloat?, inset: NSEdgeInsets) -> PasswordPromptViewController {
        let ground = PasswordSurfaceView()
        body.translatesAutoresizingMaskIntoConstraints = false
        ground.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: ground.leadingAnchor, constant: inset.left),
            body.trailingAnchor.constraint(equalTo: ground.trailingAnchor, constant: -inset.right),
            body.topAnchor.constraint(equalTo: ground.topAnchor, constant: inset.top),
            body.bottomAnchor.constraint(equalTo: ground.bottomAnchor, constant: -inset.bottom),
        ])
        if let width { ground.widthAnchor.constraint(equalToConstant: width).isActive = true }
        let size = ground.fittingSize
        ground.setFrameSize(size)
        let controller = PasswordPromptViewController()
        controller.view = ground
        controller.preferredContentSize = size
        return controller
    }
    func showSuggestions(controller: PasswordPageController, webView: WKWebView) {
        if let shown = shownFor, panel?.isVisible == true, controller.focus?.documentID == shown.documentID,
           controller.focus?.token == shown.token, controller.focus?.rect == shown.rect { return }
        hidePanel()
        guard let focus = controller.focus, let window = webView.window, window.isKeyWindow,
              !controller.suggestions.isEmpty || focus.isNew else { return }
        Task { [weak self, weak controller, weak webView] in
            guard let self, let controller, let webView else { return }
            var css = focus.rect
            if !focus.topCoordinates {
                // Public WebKit exposes no embedding rectangle on WKFrameInfo. Measure a
                // unique direct iframe by its request URL, without crossing its DOM boundary.
                let geometry = try? await webView.callAsyncJavaScript("""
                const frames = [...document.querySelectorAll('iframe,frame')].filter(f => f.src === url);
                if(frames.length !== 1) return null;
                const f = frames[0], r = f.getBoundingClientRect();
                return {x:r.x, y:r.y, left:f.clientLeft, top:f.clientTop,
                        sx:f.offsetWidth ? r.width/f.offsetWidth : 1, sy:f.offsetHeight ? r.height/f.offsetHeight : 1};
                """, arguments: ["url": focus.frame.request.url?.absoluteString ?? ""], in: nil,
                    contentWorld: BrowserScripts.passwordsWorld) as? [String: Double]
                if let g = geometry, let x = g["x"], let y = g["y"], let left = g["left"], let top = g["top"],
                   let sx = g["sx"], let sy = g["sy"] {
                    css = CGRect(x: x + (css.minX + left) * sx, y: y + (css.minY + top) * sy,
                                 width: css.width * sx, height: css.height * sy)
                } else {
                    // Ambiguous/nested cross-origin frames get a stable page-card anchor.
                    css = CGRect(x: 0, y: 0, width: 1, height: 1)
                }
            }
            guard controller.focus?.documentID == focus.documentID, controller.focus?.token == focus.token,
                  webView.window === window, window.isKeyWindow else { return }
            self.presentSuggestions(controller: controller, webView: webView, css: css)
        }
    }

    private func presentSuggestions(controller: PasswordPageController, webView: WKWebView, css: CGRect) {
        guard let window = webView.window, let field = controller.focus else { return }
        let scale = webView.pageZoom * webView.magnification
        guard scale.isFinite, scale > 0,
              [css.minX, css.minY, css.width, css.height].allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) else { return }
        let fieldRect = NSRect(x: css.minX * scale, y: css.minY * scale, width: css.width * scale, height: css.height * scale)
        let viewport = NSRect(origin: .zero, size: webView.bounds.size)
        guard fieldRect.intersects(viewport) else { return }
        // Each login shows the site it was saved for under its username, as the Mac's own
        // AutoFill menu does; a login from another host of the site shows that host.
        var items: [PasswordChoiceList.Item] = controller.suggestions.map { login in
            .login(login.username.isEmpty ? "(No username)" : login.username, site: login.origin.displayHost) { [weak controller] in
                Task { await controller?.choose(login) }
            }
        }
        if let preview = controller.generatedPreview {
            items.append(.strongPassword(preview: preview) { [weak controller] in Task { await controller?.useStrongPassword() } })
        }
        items.append(.choice("Passwords…") { [weak self, weak controller] in
            self?.hidePanel(); controller?.hideSuggestions(); PasswordPageSettings.open()
        })
        // As wide as the field, within reason.
        let list = PasswordChoiceList(items, width: min(max(fieldRect.width, PasswordChoiceList.minimumWidth), PasswordChoiceList.maximumWidth))
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: list.frame.size),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.hasShadow = true
        // The list draws its own opaque, rounded ground (`mac-controls` D6i).
        p.isOpaque = false
        p.backgroundColor = .clear
        p.contentView = list
        // Viewport CSS coordinates are top-down; AppKit's unflipped views are bottom-up.
        let rect = NSRect(x: css.minX * scale,
                          y: webView.isFlipped ? css.maxY * scale : webView.bounds.height - css.maxY * scale,
                          width: css.width * scale, height: 0)
        let local = webView.convert(rect, to: nil)
        let screen = window.convertToScreen(local)
        // A left click in the offered field keeps the suggestions (the page offers the same again).
        let fieldInWindow = webView.convert(NSRect(x: fieldRect.minX,
            y: webView.isFlipped ? fieldRect.minY : webView.bounds.height - fieldRect.maxY,
            width: fieldRect.width, height: fieldRect.height), to: nil)
        // Under the field, or over it when only that side has room, or on the roomier side, kept
        // on screen either way.
        let gap = Self.fieldGap
        var origin = NSPoint(x: screen.minX, y: screen.minY - gap - p.frame.height)
        if let visible = window.screen?.visibleFrame {
            let top = window.convertToScreen(fieldInWindow).maxY + gap
            let below = screen.minY - gap - visible.minY, above = visible.maxY - top
            if p.frame.height > below && (p.frame.height <= above || above > below) { origin.y = top }
            origin.y = min(max(origin.y, visible.minY), visible.maxY - p.frame.height)
            origin.x = min(max(origin.x, visible.minX), visible.maxX - p.frame.width)
        }
        p.setFrameOrigin(origin)
        window.addChildWindow(p, ordered: .above)
        panel = p
        shownFor = (field.documentID, field.token, field.rect)
        p.orderFront(nil)
        list.flashScroller()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self, weak controller, weak p, weak webView, weak list] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                if event.type == .keyDown {
                    guard let webView, window.firstResponder === webView,
                          self?.panel === p, p?.isVisible == true,
                          controller?.focus?.documentID == field.documentID,
                          controller?.focus?.token == field.token else {
                        self?.hidePanel()
                        controller?.hideSuggestions()
                        return false
                    }
                    if event.modifierFlags.contains(.command) {
                        self?.hidePanel()
                        controller?.hideSuggestions()
                        return false
                    }
                }
                if event.type == .keyDown, event.window === window,
                   event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                    if event.keyCode == 125 || event.keyCode == 126 {
                        if let list, let next = list.moveChoice(by: event.keyCode == 125 ? 1 : -1) {
                            NSAccessibility.post(element: list.choices[next], notification: .focusedUIElementChanged)
                        }
                        return true
                    }
                    if (event.keyCode == 36 || event.keyCode == 76), list?.pressChoice() == true {
                        return true
                    }
                }
                let inField = event.type == .leftMouseDown && event.window === window && fieldInWindow.contains(event.locationInWindow)
                // Scrolling the list itself scrolls it; scrolling anywhere else closes it.
                if (event.type == .scrollWheel && event.window !== p) || (event.type == .keyDown && event.keyCode == 53) ||
                    ((event.type == .leftMouseDown || event.type == .rightMouseDown) && event.window !== p && !inField) {
                    self?.hidePanel()
                    controller?.hideSuggestions()
                }
                return false
            }
            return consumed ? nil : event
        }
    }
}

/// The save prompt's content: its default button has keyboard focus first.
@MainActor
private final class PasswordPromptViewController: NSViewController {
    weak var firstButton: NSButton?
    override func viewDidAppear() {
        super.viewDidAppear()
        if let firstButton { view.window?.makeFirstResponder(firstButton) }
    }
}

/// A stock button that runs a closure (`mac-controls` D1).
@MainActor
private final class PasswordPromptButton: NSButton {
    /// As the prompt's buttons always did: Tab reaches them, and the popover has a first
    /// responder for Return and Esc, with or without Full Keyboard Access.
    override var acceptsFirstResponder: Bool { true }
    var perform: () -> Void
    private var restoring: Task<Void, Never>?
    private var resting: NSImage?

    init(title: String, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        target = self
        action = #selector(run)
    }

    /// An icon button, named for VoiceOver and in its tooltip.
    init(symbol: String, label: String, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(frame: .zero)
        title = ""
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        resting = image
        imagePosition = .imageOnly
        bezelStyle = .accessoryBarAction
        showsBorderOnlyWhileMouseInside = true
        controlSize = .small
        toolTip = label
        setAccessibilityLabel(label)
        target = self
        action = #selector(run)
    }

    required init?(coder: NSCoder) { fatalError("PasswordPromptButton is created in code") }

    @objc private func run() { perform() }

    /// A checkmark for a moment after copying, and VoiceOver hears it.
    func showCopied() {
        image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: "Password copied", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        restoring?.cancel()
        restoring = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            image = resting
        }
    }
}

/// An opaque native ground, which also keeps the prompt's text legible under Reduce Transparency.
@MainActor
private final class PasswordSurfaceView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }
}

/// The login choices under a page's field (`mac-controls` D6i), read like the Mac's own AutoFill
/// menu. It is as wide as the field, on an opaque
/// radius-14 ground with the shared hairline.
/// - Each saved login is a two-line row: a key, the username, and the site below. Seven show
///   whole; with more, six show, the seventh is cut through its site line, and the rest scroll.
/// - A hairline comes next, then the actions: Use Strong Password (with its preview as a second
///   line) and Passwords…. Every title starts in one column.
/// - The page's field keeps the keyboard. One row is chosen, by ↑ ↓ or the pointer, as in the
///   address list. It takes the selected wash and a ↩ keycap, since Return presses it.
/// - ↑ ↓ scroll the chosen login into view. Rows sliding under a resting pointer don't take the
///   choice, and after the person scrolls, the choice is the row under the pointer, or none.
@MainActor
final class PasswordChoiceList: NSView {
    enum Item {
        /// A saved login: its username, and the site it was saved for.
        case login(String, site: String, () -> Void)
        case choice(String, () -> Void)
        /// Use Strong Password, with the password on offer as its second line.
        case strongPassword(preview: String, () -> Void)
    }

    static let minimumWidth: CGFloat = 260
    static let maximumWidth: CGFloat = 420
    static let loginRow = ChromeTokens.Control.listRowDouble
    /// Logins shown whole before the list scrolls.
    static let visibleLogins = 6
    /// How much of the next login shows when they scroll: through its site line.
    static let cutRow: CGFloat = 0.7
    private static let inset = ChromeTokens.Control.gap

    private(set) var choices: [PasswordChoiceRow] = []
    private(set) var chosen: Int?
    private var separator: NSView?
    /// The logins' scroll view, when there are more than fit.
    private(set) var loginScroll: NSScrollView?
    private var loginCount = 0
    /// Set while ↑ ↓ scroll a row into view, so the scroll isn't taken for the person's.
    private var revealing = false
    /// Where the pointer was when ↑ ↓ last scrolled, in screen points: a row sliding under a
    /// pointer that hasn't moved since doesn't take the choice.
    private var pointerAtReveal: NSPoint?

    init(_ items: [Item], width: CGFloat = 300) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = ChromeTokens.Control.radiusField
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        setAccessibilityLabel("Password suggestions")
        let inset = Self.inset
        let rowWidth = width - 2 * inset
        var y = inset
        let logins: [(String, String, () -> Void)] = items.compactMap {
            if case let .login(name, site, perform) = $0 { return (name, site, perform) } else { return nil }
        }
        loginCount = logins.count
        if !logins.isEmpty {
            let column = PasswordLoginColumn()
            var rowY: CGFloat = 0
            for (name, site, perform) in logins {
                let row = PasswordChoiceRow(title: name, detail: site, style: .login, perform: perform)
                row.frame = NSRect(x: 0, y: rowY, width: rowWidth, height: Self.loginRow)
                column.addSubview(row)
                add(row)
                rowY += Self.loginRow
            }
            column.frame = NSRect(x: 0, y: 0, width: rowWidth, height: rowY)
            // Seven fit whole; with more, at least a row and a half are out of view.
            if logins.count > Self.visibleLogins + 1 {
                let shown = (CGFloat(Self.visibleLogins) + Self.cutRow) * Self.loginRow
                let scroll = NSScrollView(frame: NSRect(x: inset, y: y, width: rowWidth, height: shown))
                scroll.drawsBackground = false
                scroll.hasVerticalScroller = true
                scroll.scrollerStyle = .overlay
                scroll.autohidesScrollers = true
                scroll.horizontalScrollElasticity = .none
                scroll.documentView = column
                scroll.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                                       name: NSView.boundsDidChangeNotification, object: scroll.contentView)
                addSubview(scroll)
                loginScroll = scroll
                y += shown
            } else {
                column.frame.origin = NSPoint(x: inset, y: y)
                addSubview(column)
                y += rowY
            }
            if items.contains(where: { if case .login = $0 { return false } else { return true } }) {
                let padding = ChromeTokens.Control.gap
                let line = NSView(frame: NSRect(x: inset + PasswordChoiceRow.textInset, y: y + padding,
                                                width: rowWidth - 2 * PasswordChoiceRow.textInset, height: 1))
                line.wantsLayer = true
                addSubview(line)
                separator = line
                y += 2 * padding + 1
            }
        }
        for item in items {
            let row: PasswordChoiceRow
            let height: CGFloat
            switch item {
            case .login:
                continue
            case let .choice(title, perform):
                row = PasswordChoiceRow(title: title, detail: nil, style: .action, perform: perform)
                height = ChromeTokens.Control.listRow
            case let .strongPassword(preview, perform):
                row = PasswordChoiceRow(title: "Use Strong Password", detail: preview, style: .preview, perform: perform)
                height = Self.loginRow
            }
            row.frame = NSRect(x: inset, y: y, width: rowWidth, height: height)
            addSubview(row)
            add(row)
            y += height
        }
        setFrameSize(NSSize(width: width, height: y + inset))
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PasswordChoiceList is created in code") }

    override var isFlipped: Bool { true }

    /// Shows the scroller briefly, so a list that scrolls says so.
    func flashScroller() { loginScroll?.flashScrollers() }

    private func add(_ row: PasswordChoiceRow) {
        let index = choices.count
        row.onHover = { [weak self] in self?.pointerEntered(index) }
        choices.append(row)
    }

    /// ↑ (−1) or ↓ (+1) from the page's field: from nothing, ↓ picks the first row and ↑ the
    /// last; after that they wrap. Only the chosen row is selected and shows ↩.
    @discardableResult
    func moveChoice(by delta: Int) -> Int? {
        guard !choices.isEmpty else { return nil }
        let next = chosen.map { ($0 + delta % choices.count + choices.count) % choices.count } ?? (delta > 0 ? 0 : choices.count - 1)
        choose(next)
        if next < loginCount, loginScroll != nil {
            pointerAtReveal = NSEvent.mouseLocation
            revealing = true
            choices[next].scrollToVisible(choices[next].bounds)
            revealing = false
        }
        return next
    }

    /// Return from the page's field: it presses the chosen row and is taken; with nothing
    /// chosen it isn't, and goes on to the page (a form's own Return).
    func pressChoice() -> Bool {
        guard let chosen else { return false }
        choices[chosen].performClick(nil)
        return true
    }

    private func pointerEntered(_ index: Int) {
        if let pointerAtReveal, NSEvent.mouseLocation == pointerAtReveal { return }
        pointerAtReveal = nil
        choose(index)
    }

    /// The person scrolled the logins: the choice is the login under the pointer, if any, and a
    /// login scrolled out of view stops being chosen, so Return never presses a hidden row.
    @objc private func scrolled() {
        guard !revealing, let scroll = loginScroll else { return }
        let visible = scroll.contentView.documentVisibleRect
        if let window, let column = scroll.documentView {
            let point = column.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            if visible.contains(point), let index = choices.prefix(loginCount).firstIndex(where: { $0.frame.contains(point) }) {
                pointerAtReveal = nil
                choose(index)
                return
            }
        }
        if let chosen, chosen < loginCount, !visible.intersects(choices[chosen].frame.insetBy(dx: 0, dy: Self.loginRow / 4)) {
            clearChoice()
        }
    }

    private func choose(_ index: Int) {
        guard choices.indices.contains(index) else { return }
        chosen = index
        for (row, choice) in choices.enumerated() {
            choice.isChosen = row == index
            choice.setAccessibilitySelected(row == index)
        }
    }

    private func clearChoice() {
        chosen = nil
        for choice in choices {
            choice.isChosen = false
            choice.setAccessibilitySelected(false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ChromeTokens.Arc.cardGround.color(dark: dark).cgColor
            layer?.borderColor = ChromeTokens.Arc.hairline.color(dark: dark).cgColor
            separator?.layer?.backgroundColor = ChromeTokens.Arc.hairline.color(dark: dark).cgColor
        }
    }
}

/// The logins' column, top-down, inside or outside the scroll view.
@MainActor
private final class PasswordLoginColumn: NSView {
    override var isFlipped: Bool { true }
}

/// A row of `PasswordChoiceList`. A login shows a key, its username at 13 pt and its site at
/// 11 pt below; Use Strong Password shows its password below, monospaced; an action shows its
/// title alone. Every title starts in one column, and every row keeps room for the ↩ keycap,
/// so a title doesn't truncate anew as the choice moves. Once chosen, a row takes the selected
/// wash and the keycap. The pointer chooses it; its hover tracks always, as the panel is never
/// key.
@MainActor
final class PasswordChoiceRow: NSButton {
    enum Style { case login, preview, action }
    static let textInset = ChromeTokens.Control.padChip
    static let keyColumn: CGFloat = 16
    /// Where every title starts: after the key's column.
    static let titleX: CGFloat = textInset + keyColumn + ChromeTokens.Control.gap
    let detail: String?
    let style: Style
    var isChosen = false { didSet { if isChosen != oldValue { needsDisplay = true } } }
    var onHover: (() -> Void)?
    private var hoverArea: NSTrackingArea?
    private let perform: () -> Void

    init(title: String, detail: String?, style: Style, perform: @escaping () -> Void) {
        self.perform = perform
        self.detail = detail
        self.style = style
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        setAccessibilityLabel(style == .login ? detail.map { "\(title), \($0)" } ?? title : title)
        target = self
        action = #selector(run)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PasswordChoiceRow is created in code") }

    @objc private func run() { perform() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?() }
    override func highlight(_ flag: Bool) { super.highlight(flag); needsDisplay = true }
    override var isFlipped: Bool { true }

    private func aligned(_ value: CGFloat) -> CGFloat {
        let scale = window?.backingScaleFactor ?? 2
        return (value * scale).rounded() / scale
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let radius = ChromeTokens.Control.radius
        if isHighlighted || isChosen {
            ChromeTokens.Control.wash(.pressed, dark: dark).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: radius, yRadius: radius).fill()
        }
        let cap = Keycap.size("↩")
        let capRect = NSRect(x: bounds.width - ChromeTokens.Control.keyInset - cap.width, y: aligned((bounds.height - cap.height) / 2),
                             width: cap.width, height: cap.height)
        if isChosen { Keycap.draw("↩", in: capRect, dark: dark) }
        let width = max(0, capRect.minX - ChromeTokens.Control.gap - Self.titleX)
        // An address truncates in the middle, so both its name and its domain stay.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: ChromeTokens.Control.fontLabel),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let titleHeight = (title as NSString).size(withAttributes: titleAttributes).height
        guard let detail else {
            (title as NSString).draw(in: NSRect(x: Self.titleX, y: aligned((bounds.height - titleHeight) / 2), width: width, height: titleHeight),
                                     withAttributes: titleAttributes)
            return
        }
        let detailFont: NSFont = style == .preview
            ? .monospacedSystemFont(ofSize: ChromeTokens.Control.fontCaption, weight: .regular)
            : .systemFont(ofSize: ChromeTokens.Control.fontCaption)
        let detailAttributes: [NSAttributedString.Key: Any] = [
            .font: detailFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let detailHeight = (detail as NSString).size(withAttributes: detailAttributes).height
        let top = aligned((bounds.height - titleHeight - detailHeight) / 2)
        (title as NSString).draw(in: NSRect(x: Self.titleX, y: top, width: width, height: titleHeight), withAttributes: titleAttributes)
        (detail as NSString).draw(in: NSRect(x: Self.titleX, y: top + titleHeight, width: width, height: detailHeight),
                                  withAttributes: detailAttributes)
        guard style == .login else { return }
        let configuration = NSImage.SymbolConfiguration(pointSize: ChromeTokens.Control.fontLabel, weight: .regular)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .secondaryLabelColor))
        if let key = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
            let size = key.size
            key.draw(in: NSRect(x: aligned(Self.textInset + (Self.keyColumn - size.width) / 2), y: aligned((bounds.height - size.height) / 2),
                                width: size.width, height: size.height),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}

#if DEBUG
extension PasswordPagePresentation {
    /// The suggestions list from titles, for the capture tour. Titles other than "Use Strong
    /// Password" and "Passwords…" are logins; "name — host" gives a login its own host, and the
    /// rest take `site`. `note` is the strong password on offer, and `chosen` is the row picked
    /// with ↓.
    static func suggestionListForCapture(titles: [String], note: String?, chosen: Int?, site: String = "example.com",
                                         width: CGFloat = 300) -> NSView {
        let list = PasswordChoiceList(titles.flatMap { title -> [PasswordChoiceList.Item] in
            switch title {
            case "Use Strong Password": return note.map { [.strongPassword(preview: $0, {})] } ?? [.choice(title, {})]
            case "Passwords…": return [.choice(title, {})]
            default:
                let parts = title.components(separatedBy: " — ")
                return [.login(parts[0], site: parts.count > 1 ? parts[1] : site, {})]
            }
        }, width: width)
        if let chosen { for _ in 0...chosen { list.moveChoice(by: 1) } }
        return list
    }

    /// The save prompt's content for the capture tour, laid out at its own size: saving, updating,
    /// a failed save, or (`saved`) the confirmation. `icon` stands in for the site's.
    static func promptForCapture(update: Bool = false, failed: Bool = false, saved: Bool = false,
                                 username: String = "alex@example.com", site: String = "example.com",
                                 icon: NSImage? = nil) -> NSView {
        if saved { return savedContent().view }
        let words = failed ? PromptWords(title: "Couldn’t Save Password",
                                         reason: "Retry, or copy the password before you leave this page. (OSStatus -25308)",
                                         primary: "Retry")
            : update ? PromptWords(title: "Update Password?", reason: nil, primary: "Update")
            : PromptWords(title: "Save Password?", reason: nil, primary: "Save")
        return prompt(words, site: site, username: username, icon: icon, actions: PromptActions()).view
    }
}
#endif
