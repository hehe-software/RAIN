// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Opacity fades for sidebar chrome. `Motion.fade` writes the layer; this also
/// mirrors `NSView.alphaValue` so tests read the model target. The model is
/// updated after the fade samples the on-screen opacity.
@MainActor
enum SidebarMotion {
    private final class FadeRun {
        var completions: [() -> Void] = []
    }
    private static var fadeRuns: [ObjectIdentifier: [String: FadeRun]] = [:]

    static func fade(
        _ view: NSView,
        to alpha: CGFloat,
        duration: TimeInterval,
        key: String = "sidebarFade",
        completion: (() -> Void)? = nil
    ) {
        view.wantsLayer = true
        let plays = Motion.animates(view) || Motion.crossFades(view)
        let resolved = plays ? duration : 0
        guard let layer = view.layer else {
            view.alphaValue = alpha
            completion?()
            return
        }
        if resolved <= 0 {
            fadeRuns[ObjectIdentifier(view)]?[key] = nil
            if fadeRuns[ObjectIdentifier(view)]?.isEmpty == true { fadeRuns[ObjectIdentifier(view)] = nil }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: key)
            layer.opacity = Float(alpha)
            view.alphaValue = alpha
            CATransaction.commit()
            completion?()
            return
        }
        // Already at the target: don't restart a fade that is still landing.
        if abs(view.alphaValue - alpha) <= 0.001, abs(CGFloat(layer.opacity) - alpha) <= 0.001 {
            if resolved > 0, layer.animation(forKey: key) != nil,
               let run = fadeRuns[ObjectIdentifier(view)]?[key] {
                if let completion { run.completions.append(completion) }
            } else { completion?() }
            return
        }
        let identity = ObjectIdentifier(view)
        let run = FadeRun()
        if let completion { run.completions.append(completion) }
        fadeRuns[identity, default: [:]][key] = run
        Motion.fade(layer, to: Float(alpha), duration: resolved, key: key) {
            guard fadeRuns[identity]?[key] === run else { return }
            fadeRuns[identity]?[key] = nil
            if fadeRuns[identity]?.isEmpty == true { fadeRuns[identity] = nil }
            for completion in run.completions { completion() }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = alpha
        CATransaction.commit()
    }

    static func flip(_ layer: CALayer, _ keyPath: String, from correction: CGFloat, key: String) {
        guard Motion.finite(correction, site: "SidebarMotion.flip(\(key))") else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: key)
        layer.setValue(0, forKeyPath: keyPath)
        layer.add(Motion.spring(keyPath, from: correction, to: 0), forKey: key)
        CATransaction.commit()
    }

    static func opacityDuration(for view: NSView?, preferred: TimeInterval) -> TimeInterval {
        if Motion.crossFades(view) { return Motion.reduced }
        if Motion.animates(view) { return preferred }
        return 0
    }
}

/// One pinned or normal tab as Arc draws its rows: a full-colour 16 pt
/// site mark and the page title in ink, the current row and an asleep one too; a local
/// server's row adds its host and port on a muted second line.
@MainActor
final class TabRowView: NSView {
    var onSelect: (() -> Void)?
    /// A click on the row that is already selected: edit its address (`mac-card-chrome` D6).
    var onActivateSelected: (() -> Void)?
    var onMoveFocus: ((Int) -> Void)?
    var onClose: (() -> Void)?
    var onDragState: ((Bool) -> Void)?
    var onReset: (() -> Void)?
    /// How many picked tabs a drag from this row carries; more than one shows a count on
    /// the drag image (mac-sidebar-folders slice 4).
    var dragCount: (() -> Int)?
    /// ← (true) or → (false) with the row focused (mac-sidebar-folders F10).
    var onSideKey: ((Bool) -> Void)?
    /// Return with the row focused, when it does more than select (a heading renames).
    var onReturn: (() -> Void)?
    /// A heading a drag would drop into (F9): ringed in the session's colour, so it never
    /// reads as the selected row.
    private(set) var isDropTarget = false
    private var dropTint: NSColor = .controlAccentColor
    private let dropRing = CALayer()

    func setDropTarget(_ target: Bool, tint: NSColor) {
        guard target != isDropTarget || tint != dropTint else { return }
        isDropTarget = target
        dropTint = tint
        needsLayout = true
    }
    /// "in Work" for a tab in a folder, read by VoiceOver after the row's state (F10).
    var folderNote = "" {
        didSet { if oldValue != folderNote { updateMediaAccessibility() } }
    }
    /// Right-click menu. Built by the sidebar so the items target the window controller.
    var contextMenu: (() -> NSMenu?)?
    private var tabID: UUID?
    /// A folder's heading row (mac-sidebar-folders F5).
    private var folderID: UUID?
    private let countField = NSTextField(labelWithString: "")
    private var renameField: ChromeBarField?
    private var renameCommit: ((String?) -> Void)?
    /// How far in the row sits: 14 pt per folder level (mac-sidebar-folders F5).
    var indent: CGFloat = 0 {
        didSet { if oldValue != indent { needsLayout = true; needsDisplay = true } }
    }

    private let pressPlate = ArcRowPlate()
    private let plate = ArcRowPlate()
    private let selectionWash = CALayer()
    private let iconContent = NSView()
    private let monogramView = MonogramView()
    private let faviconView = NSImageView()
    private let hostField = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let titleButton = RowButton()
    private let resetButton = RowButton()
    private let closeButton = RowButton()
    private let speakerButton = RowButton()
    private let captureIndicator = NSTextField(labelWithString: "")
    private var captureValue = ""
    private weak var mediaSession: BrowserSession?
    private var mediaValue = ""
    private var rowValue = ""
    enum Style { case tab, librarySection, folder }
    private var style: Style = .tab
    private var marksSelected = false { didSet { needsLayout = true } }
    /// False for the extra rows of a multi-selection: they take a lighter wash so the
    /// current tab stays distinct.
    private var marksCurrent = true { didSet { needsLayout = true } }
    private var showsFavicon = false
    private var iconLeftEmpty = false
    private var showsHost = false
    private var offersReset = false
    private var hovering = false
    /// The row under the pointer, if any: at most one. Hover tracking runs only while the
    /// window is key, so a row the pointer left while another window was key (the palette,
    /// Settings, another app) never heard it leave and kept its hover and close button. Entering a row clears that one.
    private static weak var hoveredRow: TabRowView?
    private var keyObserver: NSObjectProtocol?
    private var loading = false
    private var hoverTracking: NSTrackingArea?
    private var label = ""
    private var rowHost = ""
    private var closeGeneration = MotionGeneration()
    private var resetGeneration = MotionGeneration()
    private var closeShown: Bool?
    private var resetShown: Bool?
    private var speakerSymbol = ""
    private var heightLock: NSLayoutConstraint?
    private var presenceTicket = 0
    private var presenceTarget: Bool?
    private var presenceCompletions: [() -> Void] = []

    var representedTabID: UUID? { tabID }
    var representedFolderID: UUID? { folderID }
    /// The row left the stack (closed, or hidden by a folded folder) and hasn't come back:
    /// it arrives fresh, with its entrance, rather than regrouping.
    var departedStack = false
    #if DEBUG
    var drawsWashForTesting: Bool { marksSelected }
    #endif

    /// The close control is available only while hovering over a tab.
    var closeAffordanceVisible: Bool { hovering && style == .tab }
    /// A blank New Tab's row leaves its icon slot empty, so its title lines up with the others.
    var leavesIconEmpty: Bool { iconLeftEmpty }
    /// Source favicon, including the globe used when the lookup missed.
    /// Keep its identity independent of AppKit's image presentation.
    private(set) var siteIcon: NSImage?

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: ChromeTokens.Arc.rowHeight)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        selectionWash.zPosition = -1
        layer?.addSublayer(selectionWash)
        dropRing.zPosition = -1
        dropRing.isHidden = true
        layer?.addSublayer(dropRing)
        focusRingType = .default
        iconContent.wantsLayer = true
        faviconView.wantsLayer = true
        spinner.wantsLayer = true
        pressPlate.radius = ChromeTokens.Arc.rowRadius
        pressPlate.setAccessibilityElement(false)
        plate.radius = ChromeTokens.Arc.rowRadius
        faviconView.imageScaling = .scaleProportionallyDown
        faviconView.imageAlignment = .alignCenter
        faviconView.identifier = NSUserInterfaceItemIdentifier("tab.favicon")
        faviconView.setAccessibilityLabel("Favicon")
        hostField.font = .systemFont(ofSize: ChromeTokens.Arc.rowLineFontSize)
        hostField.textColor = ChromeTokens.Arc.muted.dynamic
        hostField.identifier = NSUserInterfaceItemIdentifier("tab.secondLine")
        hostField.setAccessibilityElement(false)
        hostField.lineBreakMode = .byTruncatingTail
        hostField.drawsBackground = false
        hostField.isBezeled = false
        hostField.isEditable = false
        hostField.isSelectable = false
        hostField.isHidden = true
        spinner.isIndeterminate = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        titleButton.row = self
        titleButton.isBordered = false
        titleButton.setButtonType(.momentaryPushIn)
        titleButton.alignment = .left
        titleButton.lineBreakMode = .byTruncatingTail
        titleButton.wantsLayer = true
        titleButton.font = .systemFont(ofSize: ChromeTokens.Arc.rowFontSize)
        titleButton.target = self
        titleButton.action = #selector(select(_:))
        titleButton.refusesFirstResponder = true
        titleButton.focusRingType = .none
        resetButton.row = self
        resetButton.isBordered = false
        resetButton.setButtonType(.momentaryPushIn)
        resetButton.image = SidebarSymbol.image("arrow.uturn.backward", size: .inline, description: "Reset to Pinned Address")
        resetButton.imagePosition = .imageOnly
        resetButton.target = self
        resetButton.action = #selector(reset(_:))
        resetButton.toolTip = "Reset to Pinned Address"
        resetButton.setAccessibilityLabel("Reset to Pinned Address")
        resetButton.refusesFirstResponder = false
        resetButton.isHidden = true
        resetButton.wantsLayer = true
        resetButton.alphaValue = 0
        closeButton.row = self
        closeButton.isBordered = false
        closeButton.setButtonType(.momentaryPushIn)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?.withSymbolConfiguration(.init(pointSize: ChromeTokens.Arc.rowCloseGlyph, weight: .medium))
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = ChromeTokens.Arc.closeInk.dynamic
        closeButton.target = self
        closeButton.action = #selector(close(_:))
        closeButton.setAccessibilityLabel("Close")
        closeButton.refusesFirstResponder = false
        closeButton.isHidden = true
        closeButton.wantsLayer = true
        closeButton.alphaValue = 0
        addSubview(plate)
        addSubview(pressPlate)
        addSubview(iconContent)
        iconContent.addSubview(faviconView)
        iconContent.addSubview(monogramView)
        addSubview(hostField)
        countField.font = .systemFont(ofSize: 11)
        countField.textColor = ChromeTokens.Arc.muted.dynamic
        countField.alignment = .right
        countField.isHidden = true
        countField.setAccessibilityElement(false)
        addSubview(countField)
        iconContent.addSubview(spinner)
        addSubview(titleButton)
        addSubview(resetButton)
        addSubview(closeButton)
        speakerButton.row = self
        speakerButton.isBordered = false
        speakerButton.imagePosition = .imageOnly
        speakerButton.target = self
        speakerButton.action = #selector(toggleMute(_:))
        speakerButton.isHidden = true
        speakerButton.wantsLayer = true
        addSubview(speakerButton)
        captureIndicator.isHidden = true
        captureIndicator.textColor = .systemGreen
        captureIndicator.setAccessibilityElement(true)
        addSubview(captureIndicator)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("TabRowView is created in code")
    }

    func apply(
        item: SidebarModel.Item,
        pinned: Bool,
        collapsed: Bool,
        favicon: NSImage?,
        accent: NSColor,
        offersReset: Bool
    ) {
        let firstApply = tabID == nil
        let nextFavicon = favicon != nil && favicon !== SidebarSiteIcon.globe && !item.isStartPage
        let nextEmpty = item.isStartPage && favicon == nil
        // Every row's title is in ink: an asleep one too.
        let tint = ChromeTokens.Arc.ink.dynamic
        let tintChanged = titleButton.contentTintColor?.isEqual(tint) != true
        let appearanceChanged = !firstApply && alphaValue > 0.05 && (
            label != item.title
            || marksSelected != (item.isSelected || (item.isCurrent ?? item.isSelected))
            || marksCurrent != (item.isCurrent ?? item.isSelected)
            || tintChanged
            || showsFavicon != nextFavicon
            || iconLeftEmpty != nextEmpty
            || faviconView.image !== favicon
        )
        if appearanceChanged {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        style = .tab
        folderID = nil
        countField.isHidden = true
        self.offersReset = offersReset
        // The current tab looks current whatever the multi-selection holds (`mac-tab-selection`
        // D1): ⌘-clicking it out of a selection used to take its wash away.
        let current = item.isCurrent ?? item.isSelected
        marksSelected = item.isSelected || current
        marksCurrent = current
        titleButton.font = .systemFont(ofSize: ChromeTokens.Arc.rowFontSize, weight: current ? .medium : .regular)
        monogramView.monogram = item.faviconKey.isEmpty ? item.monogram : item.faviconKey
        showsFavicon = nextFavicon
        iconLeftEmpty = nextEmpty
        showsHost = item.showsHostLine && !item.host.isEmpty
        label = item.title
        rowHost = item.host
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(item.title)
        rowValue = [pinned ? "Pinned" : "", item.isLoaded ? "" : "Asleep", item.isSelected ? "Selected" : "", item.host].filter { !$0.isEmpty }.joined(separator: ", ")
        updateMediaAccessibility()
        tabID = item.id
        siteIcon = showsFavicon ? favicon : nil
        faviconView.image = favicon
        faviconView.contentTintColor = favicon === SidebarSiteIcon.globe ? .secondaryLabelColor : nil
        faviconView.alphaValue = 1
        hostField.stringValue = item.host
        hostField.isHidden = secondLine == nil
        titleButton.contentTintColor = tint
        titleButton.setAccessibilityLabel(item.title)
        identifier = NSUserInterfaceItemIdentifier("tab.\(item.id.uuidString)")
        setAccessibilityIdentifier(identifier?.rawValue)
        let resetID = "reset.\(item.id.uuidString)"
        resetButton.identifier = NSUserInterfaceItemIdentifier(resetID)
        resetButton.setAccessibilityIdentifier(resetID)
        resetButton.setAccessibilityLabel("Reset to Pinned Address")
        closeButton.identifier = NSUserInterfaceItemIdentifier("close.\(item.id.uuidString)")
        toolTip = item.host.isEmpty ? item.title : item.title + "\n" + item.host
        if marksSelected || !hovering {
            plate.hideAnimated()
        }
        updateIconVisibility()
        syncClose()
        syncReset()
        needsLayout = true
        needsDisplay = true
    }

    /// A folder's heading: its glyph (`folder` open, `folder.fill` folded), its title, and
    /// a muted count of its tabs while folded (mac-sidebar-folders F5).
    func apply(folder: TabFolder, count: Int) {
        style = .folder
        tabID = nil
        folderID = folder.id
        offersReset = false
        marksSelected = false
        marksCurrent = true
        label = folder.title
        titleButton.title = folder.title
        titleButton.font = .systemFont(ofSize: ChromeTokens.Arc.rowFontSize, weight: .medium)
        titleButton.contentTintColor = ChromeTokens.Arc.ink.dynamic
        titleButton.setAccessibilityLabel(folder.title)
        showsFavicon = true
        iconLeftEmpty = false
        showsHost = false
        loading = false
        spinner.stopAnimation(nil)
        let symbol = folder.isFolded ? "folder.fill" : "folder"
        faviconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: ChromeTokens.Arc.rowFavicon, weight: .regular))
        faviconView.contentTintColor = .secondaryLabelColor
        faviconView.alphaValue = 1
        countField.stringValue = folder.isFolded && count > 0 ? "\(count)" : ""
        countField.isHidden = countField.stringValue.isEmpty
        applyMedia(nil)
        let tabs = count == 1 ? "1 tab" : "\(count) tabs"
        rowValue = folder.isFolded ? "collapsed" : "expanded"
        updateMediaAccessibility()
        let identifier = "folder.\(folder.id.uuidString)"
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        setAccessibilityIdentifier(identifier)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(folder.title), folder, \(tabs)")
        setAccessibilityExpanded(!folder.isFolded)
        toolTip = folder.title
        onClose = nil
        onReset = nil
        if !hovering { plate.hideAnimated() }
        updateIconVisibility()
        syncClose()
        syncReset()
        needsLayout = true
        needsDisplay = true
    }

    /// Renames in place: a field over the title, Return to keep, Escape to leave it.
    func beginRename(_ commit: @escaping (String?) -> Void) {
        guard style == .folder, renameField == nil else { return }
        // The small field in the folder title's type, with the system ring (`mac-controls` D6h).
        let field = ChromeBarField(string: label)
        field.useSmallFieldLook(font: .systemFont(ofSize: ChromeTokens.Arc.rowFontSize, weight: .medium))
        field.delegate = self
        field.setAccessibilityLabel("Folder name")
        renameField = field
        renameCommit = commit
        titleButton.isHidden = true
        addSubview(field)
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func endRename(keeping: Bool) {
        guard let field = renameField else { return }
        let text = field.stringValue
        renameField = nil
        field.delegate = nil
        field.removeFromSuperview()
        titleButton.isHidden = false
        let commit = renameCommit
        renameCommit = nil
        needsLayout = true
        // Keyboard focus comes back to the row, not off the sidebar.
        if window?.firstResponder == nil || window?.firstResponder === window { window?.makeFirstResponder(self) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        commit?(keeping && !trimmed.isEmpty ? trimmed : nil)
    }

    func apply(section: LibrarySectionRow, selected: Bool) {
        style = .librarySection
        tabID = nil
        folderID = nil
        countField.isHidden = true
        indent = 0
        offersReset = false
        marksSelected = selected
        marksCurrent = true
        label = section.title
        titleButton.title = section.title
        titleButton.font = .systemFont(ofSize: ChromeTokens.Arc.rowFontSize)
        titleButton.contentTintColor = .labelColor
        titleButton.setAccessibilityLabel(section.title)
        showsFavicon = true
        iconLeftEmpty = false
        showsHost = false
        loading = false
        spinner.stopAnimation(nil)
        // Drawn at one point size in a box wider than a favicon's: in the 16 pt box the wide
        // symbols (the rack, the glasses) were scaled down and the six read as six sizes.
        faviconView.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: section.title)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        faviconView.contentTintColor = selected ? .labelColor : .secondaryLabelColor
        faviconView.alphaValue = 1
        applyMedia(nil)
        rowValue = selected ? "Selected" : ""
        updateMediaAccessibility()
        identifier = NSUserInterfaceItemIdentifier(section.accessibilityIdentifier)
        setAccessibilityIdentifier(section.accessibilityIdentifier)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(section.title)
        setAccessibilitySelected(selected)
        toolTip = section.title
        contextMenu = nil
        onClose = nil
        onReset = nil
        if selected || !hovering { plate.hideAnimated() }
        updateIconVisibility()
        syncClose()
        syncReset()
        needsLayout = true
        needsDisplay = true
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }

    /// A favicon arrived after the row was built. Missing images keep the site fallback.
    func setSiteImage(_ image: NSImage?, startPage: Bool) {
        let nextFavicon = image != nil && image !== SidebarSiteIcon.globe && !startPage
        let nextEmpty = startPage && image == nil
        let nextIcon = nextFavicon ? image : nil
        if siteIcon === nextIcon, showsFavicon == nextFavicon, iconLeftEmpty == nextEmpty, faviconView.image === image {
            return
        }
        if alphaValue > 0.05 {
            Motion.crossFadeContents(of: iconContent, duration: Motion.crossFades(iconContent) ? Motion.reduced : Motion.crossFade)
        }
        showsFavicon = nextFavicon
        iconLeftEmpty = nextEmpty
        siteIcon = nextIcon
        faviconView.image = image
        faviconView.contentTintColor = image === SidebarSiteIcon.globe ? .secondaryLabelColor : nil
        updateIconVisibility()
        needsLayout = true
    }

    func applyMedia(_ session: BrowserSession?) {
        mediaSession = session
        let nextCapture = session?.captureLabels.joined(separator: ", ") ?? ""
        if captureValue != nextCapture {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        captureValue = nextCapture
        captureIndicator.isHidden = captureValue.isEmpty
        let icons = NSMutableAttributedString(string: "")
        for symbol in session?.captureSymbols ?? [] {
            let attachment = NSTextAttachment()
            effectiveAppearance.performAsCurrentDrawingAppearance {
                attachment.image = NSImage(systemSymbolName: symbol, accessibilityDescription: captureValue)?
                    .withSymbolConfiguration(.init(pointSize: 12, weight: .regular).applying(.init(paletteColors: [.systemGreen])))
            }
            attachment.bounds = NSRect(x: 0, y: -1, width: 14, height: 14)
            icons.append(NSAttributedString(attachment: attachment))
        }
        captureIndicator.attributedStringValue = icons
        captureIndicator.setAccessibilityLabel(captureValue)
        captureIndicator.toolTip = captureValue
        let state = session?.sidebarMedia
        // Rain's own player on a New Tab counts as the tab's media (`mac-new-tab-page` D9).
        let native = session?.startPagePlaysNow == true
        let shown = native || (state?.playingCount ?? 0) > 0
        let muted = native ? PlaylistPlaybackCenter.service?.player.isMuted == true : state?.audibleCount == 0
        mediaValue = shown ? (muted ? "Muted" : "Playing audio") : ""
        let symbol = muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        let wasShown = !speakerButton.isHidden
        if alphaValue > 0.05, wasShown != shown || (shown && speakerSymbol != symbol) {
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
        }
        speakerSymbol = symbol
        speakerButton.isHidden = !shown
        speakerButton.image = SidebarSymbol.image(symbol, size: .inline, description: mediaValue)
        speakerButton.setAccessibilityLabel(muted ? "Unmute" : "Mute")
        speakerButton.setAccessibilityValue(mediaValue)
        updateMediaAccessibility()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
        applyMedia(mediaSession)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyMedia(mediaSession)
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        guard let window else {
            setHovering(false)
            return
        }
        // Its exit won't come while the window isn't key: the hover ends with key status.
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setHovering(false) }
        }
    }

    private func setHovering(_ value: Bool) {
        if value {
            if let other = Self.hoveredRow, other !== self { other.setHovering(false) }
            Self.hoveredRow = self
        } else if Self.hoveredRow === self {
            Self.hoveredRow = nil
        }
        guard hovering != value else { return }
        hovering = value
        if value {
            if !marksSelected { plate.showImmediately() }
        } else {
            plate.hideAnimated()
        }
        syncClose()
        syncReset()
        needsLayout = true
        needsDisplay = true
    }

    private func updateMediaAccessibility() {
        setAccessibilityValue([rowValue, folderNote, mediaValue, captureValue].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    @objc private func toggleMute(_ sender: Any?) {
        guard let session = mediaSession, !session.closed else { return }
        if session.startPagePlaysNow, let player = PlaylistPlaybackCenter.service?.player {
            player.isMuted.toggle()
            applyMedia(session)
            return
        }
        guard let webView = session.webView else { return }
        Task { @MainActor in _ = try? await session.sidebarMedia.command("mute", in: webView, forTab: true) }
    }

    func noteProgress(_ progress: Double) {
        let active = progress > 0 && progress < 1
        guard active != loading else { return }
        if alphaValue > 0.05 {
            Motion.crossFadeContents(of: iconContent, duration: Motion.crossFades(iconContent) ? Motion.reduced : Motion.crossFade)
        }
        loading = active
        updateIconVisibility()
        if active {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        needsLayout = true
    }

    func updateTitle(_ title: String) {
        if label != title { Motion.crossFadeContents(of: titleButton, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade) }
        label = title
        setAccessibilityLabel(title)
        titleButton.setAccessibilityLabel(title)
        toolTip = rowHost.isEmpty ? title : title + "\n" + rowHost
        titleButton.title = title
        needsLayout = true
    }

    var displayedTitle: String { label }

    /// The muted second line: a local server's host and port, as Arc shows it. None when it
    /// would only repeat the title (a page not loaded yet is titled by its host). The current
    /// row shows its title only; the site is in the address field.
    var secondLine: String? {
        guard style == .tab, showsHost, rowHost.caseInsensitiveCompare(label) != .orderedSame else { return nil }
        return rowHost
    }

    /// True while this row's own tab is mid-load: a spinner replaces the site mark.
    var showsLoading: Bool { loading }

    private var washRect: NSRect {
        let inset = Motion.inset(bounds, dx: ChromeTokens.Arc.rowInset, dy: 0)
        return NSRect(x: inset.minX + indent, y: inset.minY, width: max(0, inset.width - indent), height: inset.height)
    }

    override var focusRingMaskBounds: NSRect { washRect }

    /// A row that takes focus at the edge of a scrolled list brings its whole ring into view,
    /// as the ring draws past the wash.
    /// A click scrolls only once it has selected (`mouseDown`): scrolled at the press, the row
    /// could slide out from under the pointer, and a release off the row selects nothing.
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if NSApp.currentEvent?.type != .leftMouseDown { revealRing() }
        return true
    }

    private func revealRing() {
        guard window?.firstResponder === self else { return }
        let reach = ChromeTokens.Arc.focusRingReach
        scrollToVisible(focusRingMaskBounds.insetBy(dx: -reach, dy: -reach))
    }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: washRect,
            xRadius: ChromeTokens.Arc.rowRadius,
            yRadius: ChromeTokens.Arc.rowRadius
        ).fill()
    }

    private func updateIconVisibility() {
        // The spinner replaces every site mark during loading.
        faviconView.isHidden = !showsFavicon || loading
        monogramView.isHidden = showsFavicon || iconLeftEmpty || loading
        spinner.isHidden = !loading
    }

    override func layout() {
        super.layout()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = SidebarAppearance.isDark
            let selection = ChromeTokens.Arc.rowSelection(dark: dark)
            let fill = !marksSelected ? NSColor.clear
                : marksCurrent ? selection : ChromeTokens.Arc.rowPicked.color(dark: dark)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dropRing.isHidden = !isDropTarget
            dropRing.frame = washRect
            dropRing.cornerRadius = ChromeTokens.Arc.rowRadius
            dropRing.cornerCurve = .continuous
            dropRing.borderWidth = 1.5
            dropRing.borderColor = dropTint.cgColor
            dropRing.backgroundColor = dropTint.withAlphaComponent(dark ? 0.18 : 0.12).cgColor
            CATransaction.commit()
            // The current row lifts off the column; a library section row keeps the flat wash.
            let lifted = marksSelected && marksCurrent && style != .librarySection
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let edge = lifted ? ChromeTokens.Arc.rowCurrentEdge(dark: dark, contrast: contrast)
                : marksSelected ? ChromeTokens.Arc.rowPickedEdge(contrast: contrast, dark: dark) : nil
            ArcSelectionPaint.update(selectionWash, frame: washRect, radius: ChromeTokens.Arc.rowRadius,
                fill: lifted ? ChromeTokens.Arc.rowCurrentFill(dark: dark, contrast: contrast) : fill,
                shadow: lifted ? ChromeTokens.Arc.rowCurrentShadow(dark: dark) : nil, edge: edge)
        }
        Motion.setFrame(iconContent, bounds)
        let side = ChromeTokens.Arc.rowFavicon
        let faviconSide = style == .librarySection ? ChromeTokens.Arc.rowFavicon + 8 : ChromeTokens.Arc.rowFavicon
        updateIconVisibility()
        let line = secondLine
        hostField.isHidden = line == nil
        if let line, hostField.stringValue != line { hostField.stringValue = line }
        Motion.setFrame(plate, washRect)
        Motion.setFrame(pressPlate, washRect)
        titleButton.isHidden = false
        titleButton.isTransparent = false
        titleButton.title = label
        let iconFrame = NSRect(
            x: ChromeTokens.Arc.rowIconX + indent,
            y: (bounds.height - side) / 2,
            width: side,
            height: side
        )
        Motion.setFrame(faviconView, NSRect(
            x: iconFrame.midX - faviconSide / 2,
            y: iconFrame.midY - faviconSide / 2,
            width: faviconSide,
            height: faviconSide
        ))
        Motion.setFrame(monogramView, faviconView.frame)
        Motion.setFrame(spinner, faviconView.frame)
        let control = ChromeTokens.Arc.rowControlHit
        // Arc's close glyph sits 18 pt in from the wash's end.
        Motion.setFrame(closeButton, NSRect(
            x: washRect.maxX - ChromeTokens.Arc.rowCloseInset - control / 2,
            y: (bounds.height - control) / 2,
            width: control,
            height: control
        ))
        let showReset = hovering && offersReset
        if showReset {
            Motion.setFrame(resetButton, NSRect(
                x: closeButton.frame.minX - ChromeTokens.space2 - control,
                y: (bounds.height - control) / 2,
                width: control,
                height: control
            ))
        }
        // A title runs nearly to the wash's end, and gives way to the controls under the
        // pointer, as Arc's titles do.
        // A speaker or capture mark keeps the close slot free, so it never moves onto Close
        // as the pointer comes.
        let reservesClose = closeAffordanceVisible || style != .tab || !speakerButton.isHidden || !captureIndicator.isHidden
        var titleLimit = showReset ? resetButton.frame.minX
            : reservesClose ? closeButton.frame.minX
            : washRect.maxX - ChromeTokens.Arc.rowTitleTrail + 4
        if !captureIndicator.isHidden {
            let width: CGFloat = CGFloat(mediaSession?.captureSymbols.count ?? 0) * 14 + 4
            Motion.setFrame(captureIndicator, NSRect(x: titleLimit - width - ChromeTokens.space2, y: (bounds.height - control) / 2, width: width, height: control))
            titleLimit = captureIndicator.frame.minX
        }
        if !speakerButton.isHidden {
            Motion.setFrame(speakerButton, NSRect(x: titleLimit - control - ChromeTokens.space2, y: (bounds.height - control) / 2, width: control, height: control))
            titleLimit = speakerButton.frame.minX
        }
        if style == .folder, !countField.isHidden {
            let width: CGFloat = 32
            Motion.setFrame(countField, NSRect(x: bounds.width - ChromeTokens.Arc.rowInset - ChromeTokens.space2 - width,
                                               y: (bounds.height - 16) / 2, width: width, height: 16))
            titleLimit = countField.frame.minX
        }
        let titleX = ChromeTokens.Arc.rowTextX + indent
        let titleWidth = max(0, titleLimit - titleX - 4)
        if line == nil {
            Motion.setFrame(hostField, .zero)
            Motion.setFrame(titleButton, NSRect(x: titleX, y: 0, width: titleWidth, height: bounds.height))
        } else {
            // Two lines in the same row, as Arc sets a local server's host under its title.
            let titleHeight = ceil(ChromeTokens.Arc.rowFontSize * 1.3)
            let lineHeight = ceil(ChromeTokens.Arc.rowLineFontSize * 1.3)
            let top = (bounds.height + titleHeight + lineHeight) / 2
            Motion.setFrame(titleButton, NSRect(x: titleX, y: top - titleHeight, width: titleWidth, height: titleHeight))
            // A label's text sits 2 pt in from its frame, a button's title doesn't.
            Motion.setFrame(hostField, NSRect(x: titleX - 2, y: top - titleHeight - lineHeight, width: titleWidth + 2, height: lineHeight))
        }
        if let renameField {
            // 28 pt in the 36 pt row, its text where the title's is: a field's text sits 2 pt in,
            // a button's title doesn't.
            let height = ChromeTokens.Control.regular
            let x = renameField.frameX(forDrawingRectAt: titleX - 2, height: height)
            Motion.setFrame(renameField, NSRect(x: x, y: (bounds.height - height) / 2,
                                                width: max(60, bounds.width - x - ChromeTokens.Arc.rowInset), height: height))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking {
            removeTrackingArea(hoverTracking)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        hoverTracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        setHovering(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovering(false)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?()
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 {
            onClose?()
            return
        }
        super.otherMouseDown(with: event)
    }

    func closeFromMiddleClick() {
        onClose?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if !speakerButton.isHidden, speakerButton.frame.contains(local) {
            return speakerButton
        }
        if !resetButton.isHidden, resetButton.alphaValue > 0.5, resetButton.frame.contains(local) {
            return resetButton
        }
        if closeAffordanceVisible, !closeButton.isHidden, closeButton.frame.contains(local) {
            return closeButton
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        if style == .librarySection {
            onSelect?()
            revealRing()
            return
        }
        // A tab drags itself, a heading its whole folder (mac-sidebar-folders F9). A press
        // without movement selects the tab, or folds or opens the folder, on mouse up.
        let payload: (id: UUID, type: NSPasteboard.PasteboardType)?
        if style == .folder {
            payload = folderID.map { ($0, FolderDrag.pasteboardType) }
        } else {
            payload = tabID.map { ($0, TabDrag.pasteboardType) }
        }
        guard let payload, let window else {
            super.mouseDown(with: event)
            return
        }
        let wasSelected = style == .tab && marksSelected && marksCurrent
        pressPlate.showImmediately()
        defer {
            pressPlate.hideAnimated()
            if !hovering || marksSelected { plate.hideAnimated() }
        }
        let start = event.locationInWindow
        var dragEvent: NSEvent?
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                setHovering(bounds.contains(convert(next.locationInWindow, from: nil)))
                if !hovering { return }
                break
            }
            let dx = next.locationInWindow.x - start.x
            let dy = next.locationInWindow.y - start.y
            if hypot(dx, dy) >= 4 {
                dragEvent = next
                break
            }
        }
        if let dragEvent {
            startDrag(payload.id, type: payload.type, event: dragEvent)
        } else if wasSelected, let onActivateSelected {
            onActivateSelected()
            revealRing()
        } else {
            onSelect?()
            revealRing()
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125, 126:
            onMoveFocus?(event.keyCode == 125 ? 1 : -1)
        case 123, 124:
            // ← and → fold, open and step between a folder and its rows (F10).
            if let onSideKey { onSideKey(event.keyCode == 123) } else { super.keyDown(with: event) }
        case 36:
            (onReturn ?? onSelect)?()
        case 49:
            onSelect?()
        default:
            super.keyDown(with: event)
        }
    }

    private func startDrag(_ id: UUID, type: NSPasteboard.PasteboardType, event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: type)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(bounds, contents: dragSnapshot())
        onDragState?(true)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    private func dragSnapshot() -> NSImage {
        let faded = NSImage(size: bounds.size)
        guard bounds.width > 1, bounds.height > 1,
              let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return faded }
        cacheDisplay(in: bounds, to: rep)
        let snapshot = NSImage(size: bounds.size)
        snapshot.addRepresentation(rep)
        faded.lockFocus()
        snapshot.draw(
            in: NSRect(origin: .zero, size: bounds.size),
            from: NSRect(origin: .zero, size: bounds.size),
            operation: .sourceOver,
            fraction: 0.85
        )
        if style == .tab, let count = dragCount?(), count > 1 {
            // A count at the trailing end: the drag carries every picked tab.
            let text = NSAttributedString(string: "\(count)", attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.white,
            ])
            let size = text.size()
            let width = max(size.width + 12, 20)
            let badge = NSRect(x: bounds.width - ChromeTokens.Arc.rowInset - width - 4,
                               y: (bounds.height - 18) / 2, width: width, height: 18)
            NSColor(white: 0.2, alpha: 0.9).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 9, yRadius: 9).fill()
            text.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
        }
        faded.unlockFocus()
        return faded
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard offersReset else { return nil }
        let reset = NSAccessibilityCustomAction(name: "Reset to Pinned Address") { [weak self] in
            self?.onReset?()
            return true
        }
        return [reset]
    }

    @objc private func select(_ sender: Any?) { onSelect?() }
    @objc private func reset(_ sender: Any?) { onReset?() }
    @objc private func close(_ sender: Any?) { onClose?() }

    private func syncClose() {
        let visible = closeAffordanceVisible
        guard closeShown != visible else { return }
        closeShown = visible
        let token = closeGeneration.next()
        syncAffordance(closeButton, visible: visible, token: token)
    }

    private func syncReset() {
        let visible = hovering && offersReset
        guard resetShown != visible else { return }
        resetShown = visible
        let token = resetGeneration.next()
        syncAffordance(resetButton, visible: visible, token: token)
    }

    /// State and token are committed before a potentially synchronous completion.
    private func syncAffordance(_ button: NSButton, visible: Bool, token: Int) {
        button.wantsLayer = true
        if visible { button.isHidden = false }
        let duration = SidebarMotion.opacityDuration(for: button, preferred: Motion.feedback)
        SidebarMotion.fade(button, to: visible ? 1 : 0, duration: duration) { [weak self, weak button] in
            guard let self, let button, !visible else { return }
            guard self.affordanceGeneration(button, isCurrent: token) else { return }
            button.isHidden = true
        }
    }

    private func affordanceGeneration(_ button: NSButton, isCurrent token: Int) -> Bool {
        if button === closeButton { return closeGeneration.isCurrent(token) }
        return resetGeneration.isCurrent(token)
    }

    /// Height 0 and invisible, before the row joins the stack, so the first layout does not flash full size.
    func prepareStackEntrance() {
        presenceTicket += 1
        wantsLayer = true
        clipsToBounds = true
        installHeightLock(0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        alphaValue = 0
        layer?.opacity = 0
        CATransaction.commit()
    }

    func releaseStackHeight() {
        heightLock?.isActive = false
    }

    /// A closing row leaves without its wash, at once (`mac-fold-motion`, row motion). It came
    /// back on the next model pass only, so the bar and its edge shrank under the new current
    /// row after ⌘W.
    func dropWashForDeparture() {
        marksSelected = false
    }

    /// Moves the stack's gap into (or, with a negative delta, out of) this row's height lock.
    func growStackHeight(by delta: CGFloat) {
        let height = heightLock?.isActive == true ? heightLock?.constant ?? ChromeTokens.Arc.rowHeight : ChromeTokens.Arc.rowHeight
        installHeightLock(max(0, height + delta))
    }

    /// A row coming back out of a split keeps a full-height lock when it already has one.
    func adoptStackHeight(_ constant: CGFloat) {
        guard heightLock != nil else { return }
        installHeightLock(constant)
    }

    func animateStackPresence(showing: Bool, completion: (() -> Void)? = nil) {
        let target: CGFloat = showing ? ChromeTokens.Arc.rowHeight : 0
        let alpha: CGFloat = showing ? 1 : 0
        let plays = Motion.animates(self) || Motion.crossFades(self)
        if presenceTarget == nil, let heightLock, heightLock.isActive,
           abs(heightLock.constant - target) < 0.5,
           abs(alphaValue - alpha) < 0.001,
           abs(CGFloat(layer?.opacity ?? Float(alpha)) - alpha) < 0.001 {
            completion?()
            return
        }
        if presenceTarget == showing, plays {
            if let completion { presenceCompletions.append(completion) }
            return
        }
        presenceTarget = showing
        presenceCompletions = completion.map { [$0] } ?? []
        presenceTicket += 1
        let ticket = presenceTicket
        wantsLayer = true
        clipsToBounds = true
        installHeightLock(heightLock?.constant ?? (showing ? 0 : ChromeTokens.Arc.rowHeight))
        let finish = Motion.completion(after: Motion.crossFades(self) ? Motion.reduced : Motion.chrome.appKitDuration, token: ticket,
            isCurrent: { [weak self] ticket in self?.presenceTicket == ticket }, run: { [weak self] in
            guard let self, self.presenceTicket == ticket else { return }
            if Motion.crossFades(self), let parent = self.superview?.superview {
                Motion.crossFadeContents(of: parent, duration: Motion.reduced)
            }
            Motion.setConstant(self.heightLock, target)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.alphaValue = alpha
            self.layer?.opacity = Float(alpha)
            CATransaction.commit()
            if showing { self.clipsToBounds = false }
            self.presenceTarget = nil
            let completions = self.presenceCompletions
            self.presenceCompletions.removeAll()
            for completion in completions { completion() }
        })
        let motion = Motion.animates(self)
        let cross = Motion.crossFades(self)
        if !motion && !cross {
            Motion.setConstant(heightLock, target)
            alphaValue = alpha
            layer?.opacity = Float(alpha)
            finish()
            return
        }
        if cross {
            if let parent = superview?.superview { Motion.crossFadeContents(of: parent, duration: Motion.reduced) }
            let finishLayout = Motion.captureLayout(of: superview?.superview ?? self)
            finish()
            superview?.layoutSubtreeIfNeeded()
            finishLayout()
            return
        }
        Motion.animate(.chrome, in: self, changes: {
            Motion.setConstant(self.heightLock, target, animated: true)
        }, completion: finish)
        SidebarMotion.fade(self, to: alpha, duration: Motion.chrome.duration)
    }

    private func installHeightLock(_ constant: CGFloat) {
        guard Motion.finite(constant) else { return }
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        if let heightLock {
            heightLock.isActive = true
            Motion.setConstant(heightLock, constant)
            return
        }
        let lock = heightAnchor.constraint(equalToConstant: constant)
        lock.priority = .required
        lock.isActive = true
        heightLock = lock
    }
}

/// Forwards the row's context menu and a middle-click, which would otherwise hit the button and stop.
@MainActor
private final class RowButton: NSButton {
    weak var row: TabRowView?

    override func menu(for event: NSEvent) -> NSMenu? {
        row?.menu(for: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 {
            row?.closeFromMiddleClick()
            return
        }
        super.otherMouseDown(with: event)
    }
}

extension TabRowView: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            endRename(keeping: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endRename(keeping: false)
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        // Clicking away keeps the name, as Finder does.
        endRename(keeping: true)
    }
}

extension TabRowView: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragState?(false)
    }
}

/// The quiet "New tab" row under the tabs: a muted plus where a tab's mark sits, and
/// muted text (`mac-card-chrome` D9).
@MainActor
final class NewTabRowView: NSView {
    var onNewTab: (() -> Void)?

    private let plate = ArcRowPlate()
    private let icon = NSImageView()
    private let button = NSButton()
    private var tracking: NSTrackingArea?

    override var isOpaque: Bool { false }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: ChromeTokens.Arc.rowHeight)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        plate.radius = ChromeTokens.Arc.rowRadius
        icon.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")?.withSymbolConfiguration(.init(pointSize: ChromeTokens.Arc.newTabGlyph, weight: .regular))
        icon.contentTintColor = ChromeTokens.Arc.muted.dynamic
        icon.imageScaling = .scaleProportionallyDown
        icon.imageAlignment = .alignCenter
        button.isBordered = false
        button.setButtonType(.momentaryPushIn)
        button.alignment = .left
        button.lineBreakMode = .byTruncatingTail
        button.font = .systemFont(ofSize: ChromeTokens.Arc.rowFontSize)
        button.title = "New tab"
        button.contentTintColor = ChromeTokens.Arc.muted.dynamic
        button.target = self
        button.action = #selector(press(_:))
        button.identifier = NSUserInterfaceItemIdentifier("newTabButton")
        button.setAccessibilityLabel("New Tab")
        button.refusesFirstResponder = false
        addSubview(plate)
        addSubview(icon)
        addSubview(button)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("NewTabRowView is created in code")
    }

    func apply(collapsed: Bool) {
        _ = collapsed
        button.title = "New tab"
        button.isTransparent = false
        button.contentTintColor = ChromeTokens.Arc.muted.dynamic
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let side = ChromeTokens.Arc.newTabGlyph
        Motion.setFrame(plate, Motion.inset(bounds, dx: ChromeTokens.Arc.rowInset, dy: 0))
        Motion.setFrame(icon, NSRect(
            x: ChromeTokens.Arc.rowIconX + (ChromeTokens.Arc.rowFavicon - side) / 2,
            y: (bounds.height - side) / 2,
            width: side,
            height: side
        ))
        Motion.setFrame(button, NSRect(x: ChromeTokens.Arc.rowTextX, y: 0, width: max(0, bounds.width - ChromeTokens.Arc.rowTextX - 36), height: bounds.height))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { plate.showImmediately() }
    override func mouseExited(with event: NSEvent) { plate.hideAnimated() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return button
    }

    @objc private func press(_ sender: Any?) { onNewTab?() }
}

/// Sidebar-only hover paint, sharing the Arc appearance with rows and tiles.
@MainActor
final class ArcRowPlate: NSView {
    var radius = ChromeTokens.Arc.rowRadius
    private var generation = MotionGeneration()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        alphaValue = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ArcRowPlate is created in code") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ChromeTokens.Arc.rowHover(dark: SidebarAppearance.isDark).cgColor
        }
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        CATransaction.commit()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    func showImmediately() {
        _ = generation.next()
        isHidden = false
        needsDisplay = true
        SidebarMotion.fade(self, to: 1, duration: 0)
    }
    func hideAnimated() {
        let token = generation.next()
        SidebarMotion.fade(self, to: 0, duration: SidebarMotion.opacityDuration(for: self, preferred: 0.15)) { [weak self] in
            guard let self, self.generation.isCurrent(token) else { return }
            self.isHidden = true
        }
    }
}

@MainActor
enum ArcSelectionPaint {
    static func update(_ layer: CALayer, frame: NSRect, radius: CGFloat, fill: NSColor, shadow: NSShadow?,
                       edge: (color: NSColor, width: CGFloat)? = nil) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = frame
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.backgroundColor = fill.cgColor
        layer.borderColor = edge?.color.cgColor
        layer.borderWidth = edge?.width ?? 0
        layer.masksToBounds = false
        let color = shadow?.shadowColor as? NSColor
        layer.shadowColor = color?.withAlphaComponent(1).cgColor
        layer.shadowOpacity = Float(color?.alphaComponent ?? 0)
        layer.shadowRadius = shadow?.shadowBlurRadius ?? 0
        layer.shadowOffset = shadow?.shadowOffset ?? .zero
        layer.shadowPath = CGPath(roundedRect: layer.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }
}
