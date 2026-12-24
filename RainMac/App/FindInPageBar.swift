// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import QuartzCore

/// Per-tab find query. Navigation replaces the value with an empty one.
struct PageFind: Equatable {
    var query = ""
    var matchIndex = 0
    var matchCount = 0
    var isPresented = false

    var countLabel: String {
        guard !query.isEmpty else { return "" }
        guard matchCount > 0, matchIndex > 0 else { return "Not found" }
        return "\(matchIndex) of \(matchCount)"
    }
}

/// Compact find bar at the top of the page card. Match movement uses `WKWebView.find`.
@MainActor
final class FindInPageBar: NSView, NSSearchFieldDelegate {
    /// The card's own neutral ground (`mac-card-chrome` D7): no page or theme colour.
    private let ground = ChromeTokens.Arc.cardGround.dynamic

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { applyGround() }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        hairline.needsDisplay = true
    }
    private let hairline = FindBarHairline()
    private let field = NSSearchField()
    private let countLabel = NSTextField(labelWithString: "")
    private let previousButton = ChromeButton()
    private let nextButton = ChromeButton()
    private let doneButton = ChromeBarButton(title: "Done", key: "esc")
    private let row = NSStackView()
    private var heightLock: NSLayoutConstraint!
    /// What the slide animation last moved to; `pull()` animates only on a change.
    private var barShown = false
    private var barGeneration = MotionGeneration()
    private weak var session: BrowserSession?
    private var generation = 0
    var keyMonitoringSuspended = false
    private var escapeMonitor: Any?
    /// The page card sets this while a preview covers the page. Escape closes that card
    /// and leaves find open on the page underneath.
    var previewConsumesEscape: () -> Bool = { false }

    /// The session and document a search started from. Rebind, unbind, and navigation
    /// make this stale so a late callback cannot write into another tab or restore a cleared query.
    private struct SearchTicket {
        weak var session: BrowserSession?
        let epoch: Int
        let token: Int
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true
        setAccessibilityIdentifier("findBar")
        setAccessibilityLabel("Find")

        hairline.translatesAutoresizingMaskIntoConstraints = false

        field.wantsLayer = true
        field.placeholderString = "Find"
        field.font = .systemFont(ofSize: ChromeTokens.Control.fontLabel)
        // The small field (`mac-controls`): stock, a size up, the system's ring.
        field.controlSize = .large
        field.delegate = self
        field.identifier = NSUserInterfaceItemIdentifier("findBar.query")
        field.setAccessibilityLabel("Find")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        countLabel.wantsLayer = true
        row.wantsLayer = true
        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        countLabel.identifier = NSUserInterfaceItemIdentifier("findBar.count")
        countLabel.setAccessibilityLabel("Matches")
        countLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configure(previousButton, symbol: "chevron.left", label: "Find Previous", identifier: "findBar.previous", action: #selector(previous(_:)))
        configure(nextButton, symbol: "chevron.right", label: "Find Next", identifier: "findBar.next", action: #selector(next(_:)))
        // Their tooltips name the menu commands' keys, read when the pointer comes.
        previousButton.setToolTip(title: "Find Previous", shortcutAction: #selector(AppDelegate.findPrevious(_:)))
        nextButton.setToolTip(title: "Find Next", shortcutAction: #selector(AppDelegate.findNext(_:)))
        doneButton.target = self
        doneButton.action = #selector(done(_:))
        doneButton.identifier = NSUserInterfaceItemIdentifier("findBar.done")
        doneButton.setAccessibilityLabel("Done")
        doneButton.toolTip = "Done (esc)"

        for control in [field, countLabel, previousButton, nextButton, doneButton] {
            control.setContentHuggingPriority(.defaultLow, for: .horizontal)
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(control)
        }
        // Done keeps its title and key apart; the field gives way first.
        doneButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        row.setHuggingPriority(.defaultLow, for: .horizontal)
        row.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        row.insertArrangedSubview(spacer, at: 4)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        addSubview(hairline)
        heightLock = heightAnchor.constraint(equalToConstant: 0)
        heightLock.priority = NSLayoutConstraint.Priority(999)
        // Cards are briefly zero-width while mounting. The horizontal edge can
        // yield during that pass instead of conflicting with stack spacing.
        let trailing = row.trailingAnchor.constraint(equalTo: trailingAnchor)
        trailing.priority = .defaultHigh
        let countMinimum = countLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
        countMinimum.priority = .defaultLow
        let fieldWidth = field.widthAnchor.constraint(equalToConstant: ChromeTokens.findFieldWidth)
        fieldWidth.priority = .defaultHigh
        let previousWidth = previousButton.widthAnchor.constraint(equalToConstant: ChromeTokens.Control.small)
        let nextWidth = nextButton.widthAnchor.constraint(equalToConstant: ChromeTokens.Control.small)
        previousWidth.priority = .defaultHigh
        nextWidth.priority = .defaultHigh
        updateHorizontalLayout(width: bounds.width)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailing,
            row.topAnchor.constraint(equalTo: topAnchor),
            // Keep content full-height while the bar's animated height clips it.
            row.heightAnchor.constraint(equalToConstant: ChromeTokens.headerStrip - 1),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.topAnchor.constraint(equalTo: row.bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1),
            heightLock,
            countMinimum,
            fieldWidth,
            previousWidth,
            nextWidth,
            previousButton.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
            nextButton.heightAnchor.constraint(equalToConstant: ChromeTokens.Control.small),
        ])
        applyGround()
        isHidden = true
        installEscapeMonitor()
    }


    override func setFrameSize(_ newSize: NSSize) {
        updateHorizontalLayout(width: newSize.width)
        super.setFrameSize(newSize)
    }

    override func layout() {
        updateHorizontalLayout(width: bounds.width)
        super.layout()
    }

    private func updateHorizontalLayout(width: CGFloat) {
        // Below this the count, arrows and Done would squeeze the field (or Done its own key).
        let narrow = width < 480
        for control in [countLabel, previousButton, nextButton, doneButton] {
            if control.isHidden != narrow {
                Motion.crossFadeContents(of: row, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
                control.isHidden = narrow
            }
        }
        let inset: CGFloat = narrow ? 0 : 12
        if row.edgeInsets.left != inset {
            row.edgeInsets = NSEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        }
    }

    /// The card's ground, resolved in the bar's appearance.
    private func applyGround() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ground.cgColor
        }
        CATransaction.commit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("FindInPageBar is created in code")
    }

    deinit {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
        }
    }

    func bind(_ session: BrowserSession) {
        if self.session !== session {
            generation += 1
        }
        self.session = session
        pull()
    }

    /// Drops the session before the page card leaves the window, so a closing
    /// window does not keep a find query pointed at a web view WebKit still holds.
    func unbind() {
        generation += 1
        session = nil
    }

    func pull() {
        guard let session else { return }
        if field.stringValue != session.pageFind.query {
            Motion.crossFadeContents(of: field, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            field.stringValue = session.pageFind.query
        }
        if countLabel.stringValue != session.pageFind.countLabel {
            Motion.crossFadeContents(of: countLabel, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            countLabel.stringValue = session.pageFind.countLabel
        }
        moveBar(presented: session.pageFind.isPresented)
        let canStep = !session.pageFind.query.isEmpty
        for button in [previousButton, nextButton] {
            if button.isEnabled != canStep {
                Motion.crossFadeContents(of: button, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
                button.isEnabled = canStep
            }
        }
    }

    /// The live page reflow is confined to this native spring (measured by MotionTour).
    private func moveBar(presented shown: Bool) {
        // Observation pulls during search must not finish an in-flight height change.
        guard shown != barShown else { return }
        barShown = shown

        let token = barGeneration.next()
        let target: CGFloat = shown ? ChromeTokens.headerStrip : 0
        if Motion.crossFades(self) {
            Motion.crossFadeContents(of: self, duration: Motion.reduced)
        }
        isHidden = false
        let plays = Motion.animates(self)
        Motion.animate(Motion.chrome, in: self, changes: {
            if plays { self.heightLock.animator().constant = target }
            else { self.heightLock.constant = target }
        }, completion: Motion.completion(after: Motion.chrome.appKitDuration, token: token,
            isCurrent: { [weak self] in self?.barGeneration.isCurrent($0) == true }, run: { [weak self] in
            guard let self, self.barGeneration.isCurrent(token) else { return }
            self.isHidden = !shown
            if !plays { self.superview?.layoutSubtreeIfNeeded() }
        }))
    }

    func present() {
        guard let session else { return }
        session.pageFind.isPresented = true
        pull()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        if !session.pageFind.query.isEmpty {
            search(restart: true, backwards: false)
        }
    }

    func findNext() {
        step(backwards: false)
    }

    func findPrevious() {
        step(backwards: true)
    }

    func useSelectionForFind() {
        guard let session, let webView = session.webView else { return }
        let ticket = SearchTicket(session: session, epoch: session.findEpoch, token: generation)
        webView.evaluateJavaScript("window.getSelection() ? window.getSelection().toString() : ''") { [weak self] result, _ in
            let raw = result as? String ?? ""
            Task { @MainActor in
                guard let self, self.ticketIsCurrent(ticket), let origin = ticket.session else { return }
                self.storeSelection(raw, in: origin)
            }
        }
    }

    func dismiss() {
        generation += 1
        let page = session?.webView
        let hostWindow = window
        let editor = field.currentEditor()
        let returnFocus = hostWindow?.firstResponder === field || hostWindow?.firstResponder === editor
        session?.pageFind.isPresented = false
        clearHighlight()
        pull()
        guard returnFocus, let hostWindow, let page else { return }
        returnFocusToPage(page, in: hostWindow)
    }

    /// Escape leaves the query field. AppKit refuses `makeFirstResponder` from inside
    /// the key monitor, so a failed attempt is retried on the next turn.
    private func returnFocusToPage(_ page: WKWebView, in window: NSWindow) {
        if field.currentEditor() != nil {
            field.abortEditing()
        }
        if adoptPageFocus(page, in: window) { return }
        Task { @MainActor [weak self, weak window, weak page] in
            guard let self, let window, let page else { return }
            _ = self.adoptPageFocus(page, in: window)
        }
    }

    private func adoptPageFocus(_ page: WKWebView, in window: NSWindow) -> Bool {
        if !window.isKeyWindow {
            WindowOrdering.makeKeyAndOrderFront(window)
        }
        if window.makeFirstResponder(page) { return true }
        for subview in page.subviews where subview.acceptsFirstResponder {
            if window.makeFirstResponder(subview) { return true }
        }
        return false
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let session else { return }
        session.pageFind.query = field.stringValue
        session.pageFind.isPresented = true
        search(restart: true, backwards: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            findNext()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if previewConsumesEscape() { return false }
            dismiss()
            return true
        }
        return false
    }

    private func step(backwards: Bool) {
        guard let session else { return }
        if !session.pageFind.isPresented {
            session.pageFind.isPresented = true
            pull()
            if session.pageFind.query.isEmpty {
                window?.makeFirstResponder(field)
                return
            }
        }
        search(restart: session.pageFind.matchIndex == 0, backwards: backwards)
    }

    private func storeSelection(_ raw: String, in origin: BrowserSession) {
        let line = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let query = String(line.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        origin.pageFind.query = query
        pull()
        if origin.pageFind.isPresented, session === origin {
            search(restart: true, backwards: false)
        }
    }

    private func search(restart: Bool, backwards: Bool) {
        guard let session, let webView = session.webView else { return }
        let query = session.pageFind.query
        generation += 1
        let ticket = SearchTicket(session: session, epoch: session.findEpoch, token: generation)
        guard !query.isEmpty else {
            session.pageFind.matchIndex = 0
            session.pageFind.matchCount = 0
            pull()
            clearHighlight()
            return
        }
        countLabel.stringValue = ""
        let encoded = jsonString(query)
        let countScript = """
        (function() {
          const needle = \(encoded).toLowerCase();
          if (!needle) return 0;
          const hay = (document.body ? document.body.innerText : "").toLowerCase();
          let count = 0;
          let index = 0;
          while (index <= hay.length) {
            const found = hay.indexOf(needle, index);
            if (found < 0) break;
            count += 1;
            index = found + Math.max(needle.length, 1);
          }
          return count;
        })()
        """
        let begin = restart ? collapseToStartScript : ""
        webView.evaluateJavaScript(begin.isEmpty ? countScript : begin) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.ticketIsCurrent(ticket) else { return }
                if restart {
                    webView.evaluateJavaScript(countScript) { [weak self] result, _ in
                        let total = Self.integer(result)
                        Task { @MainActor in
                            self?.runFind(
                                webView: webView,
                                query: query,
                                total: total,
                                restart: true,
                                backwards: backwards,
                                ticket: ticket
                            )
                        }
                    }
                } else {
                    self.runFind(
                        webView: webView,
                        query: query,
                        total: -1,
                        restart: false,
                        backwards: backwards,
                        ticket: ticket
                    )
                }
            }
        }
    }

    private func ticketIsCurrent(_ ticket: SearchTicket) -> Bool {
        guard ticket.token == generation, let origin = ticket.session else { return false }
        return session === origin && origin.findEpoch == ticket.epoch
    }

    private func runFind(
        webView: WKWebView,
        query: String,
        total: Int,
        restart: Bool,
        backwards: Bool,
        ticket: SearchTicket
    ) {
        guard ticketIsCurrent(ticket) else { return }
        let configuration = WKFindConfiguration()
        configuration.caseSensitive = false
        configuration.wraps = true
        configuration.backwards = backwards
        webView.find(query, configuration: configuration) { [weak self] result in
            let matched = result.matchFound
            Task { @MainActor in
                guard let self, self.ticketIsCurrent(ticket), let origin = ticket.session else { return }
                if total < 0 {
                    self.publish(
                        webView: webView,
                        query: query,
                        total: origin.pageFind.matchCount,
                        matched: matched,
                        restart: restart,
                        backwards: backwards,
                        ticket: ticket,
                        session: origin
                    )
                    return
                }
                self.publish(
                    webView: webView,
                    query: query,
                    total: total,
                    matched: matched,
                    restart: restart,
                    backwards: backwards,
                    ticket: ticket,
                    session: origin
                )
            }
        }
    }

    private func publish(
        webView: WKWebView,
        query: String,
        total: Int,
        matched: Bool,
        restart: Bool,
        backwards: Bool,
        ticket: SearchTicket,
        session: BrowserSession
    ) {
        guard ticketIsCurrent(ticket), ticket.session === session else { return }
        let index: Int
        if !matched || total <= 0 {
            index = 0
        } else if restart {
            index = backwards ? total : 1
        } else if backwards {
            let current = session.pageFind.matchIndex
            index = current <= 1 ? total : current - 1
        } else {
            let current = session.pageFind.matchIndex
            index = current % total + 1
        }
        let select = index > 0 ? selectScript(query: query, occurrence: index - 1) : ""
        let apply = {
            guard self.ticketIsCurrent(ticket), ticket.session === session else { return }
            session.pageFind.query = query
            session.pageFind.matchCount = max(0, total)
            session.pageFind.matchIndex = index
            self.pull()
        }
        guard !select.isEmpty else {
            apply()
            return
        }
        webView.evaluateJavaScript(select) { _, _ in
            Task { @MainActor in apply() }
        }
    }

    private func clearHighlight() {
        guard let webView = session?.webView else { return }
        let configuration = WKFindConfiguration()
        webView.find("", configuration: configuration) { _ in }
    }

    private func installEscapeMonitor() {
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard event.keyCode == 53, let self, !self.keyMonitoringSuspended else { return event }
                guard self.session?.pageFind.isPresented == true else { return event }
                guard event.window === self.window else { return event }
                if self.window?.attachedSheet != nil { return event }
                if self.previewConsumesEscape() { return event }
                self.dismiss()
                return nil
            }
        }
    }

    private func configure(_ button: NSButton, symbol: String, label: String, identifier: String, action: Selector) {
        button.image = SidebarSymbol.image(symbol, size: .row, description: label)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.target = self
        button.action = action
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.contentTintColor = .secondaryLabelColor
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    /// The 1 pt `separatorColor` line below the strip.
    private final class FindBarHairline: NSView {
        override var isOpaque: Bool { false }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            clipsToBounds = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Created in code") }

        override func draw(_ dirtyRect: NSRect) {
            // AppKit's dirty rect can extend outside this 1 pt view. Painting
            // it unbounded washes separatorColor over the entire find banner.
            NSColor.separatorColor.setFill()
            bounds.intersection(dirtyRect).fill()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
    }

    @objc private func previous(_ sender: Any?) { findPrevious() }
    @objc private func next(_ sender: Any?) { findNext() }
    @objc private func done(_ sender: Any?) { dismiss() }

    private var collapseToStartScript: String {
        """
        (function() {
          const root = document.body || document.documentElement;
          if (!root) return;
          const selection = window.getSelection();
          if (!selection) return;
          selection.removeAllRanges();
          const range = document.createRange();
          range.setStart(root, 0);
          range.collapse(true);
          selection.addRange(range);
        })()
        """
    }

    private func selectScript(query: String, occurrence: Int) -> String {
        let encoded = jsonString(query)
        return """
        (function() {
          const needle = \(encoded);
          const target = needle.toLowerCase();
          const want = \(occurrence);
          if (!target || !document.body) return false;
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          let seen = 0;
          let node = walker.nextNode();
          while (node) {
            const text = node.nodeValue || "";
            const lower = text.toLowerCase();
            let from = 0;
            while (from <= lower.length) {
              const found = lower.indexOf(target, from);
              if (found < 0) break;
              if (seen === want) {
                const range = document.createRange();
                range.setStart(node, found);
                range.setEnd(node, found + needle.length);
                const selection = window.getSelection();
                if (!selection) return false;
                selection.removeAllRanges();
                selection.addRange(range);
                return true;
              }
              seen += 1;
              from = found + Math.max(target.length, 1);
            }
            node = walker.nextNode();
          }
          return false;
        })()
        """
    }

    private func jsonString(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text), let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
    }

    private static func integer(_ value: Any?) -> Int {
        if let number = value as? NSNumber { return number.intValue }
        if let int = value as? Int { return int }
        return 0
    }
}
