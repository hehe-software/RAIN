// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
#if DEBUG
import os.signpost
#endif
import WebKit

/// Tabs and spaces: space name, essentials, pins, close-unpinned, new tab, tabs, footer.
/// The top of the column stays empty for the window's traffic-light row.
@MainActor
final class SidebarViewController: NSViewController {
    /// The window can mirror tracking colors onto its gutter without a second animation.
    var onSurfaceTintChange: ((SidebarSurfaceTint, Bool) -> Void)?
    var onNewSplit: (() -> Void)?
    private(set) var selectedTabIDs: Set<UUID> = []
    var shownSplitTabIDs: Set<UUID> = []
    private var joinedGroups: [UUID: SplitRowView] = [:]
    var onSelectLibrarySection: ((Int) -> Void)?
    var onToggleLibrary: (() -> Void)?
    var onNewTab: (() -> Void)?
    var onSelectTab: ((UUID) -> Void)?
    var onCloseTab: ((UUID) -> Void)?
    var onShowSpace: ((SpaceKey) -> Void)?
    var onCloseUnpinned: (() -> Void)?
    /// A folder command (mac-sidebar-folders F7); a new folder comes back, to rename.
    var onFolderCommand: ((FolderCommand) -> TabFolder?)?
    var onSelectEssential: ((UUID) -> Void)?
    var onTabCommand: ((TabCommand, UUID) -> Void)?
    var onDropURL: ((URL) -> Void)?
    var onDropPresence: ((Bool) -> Void)?
    var mediaForTab: ((UUID) -> BrowserSession?)?

    func refreshTabMedia() {
        guard !contentUpdatesSuspended else { tabMediaDeferred = true; return }
        for (id, row) in rows { row.applyMedia(mediaForTab?(id)) }
    }

    var onDropFavorite: ((URL) -> Void)?
    var onReorderPinned: ((UUID, UUID?) -> Void)?
    /// Context-menu items target this controller. The reference is weak on the menu item.
    weak var commandTarget: BrowserWindowController?
    var onDidAppear: (() -> Void)?
    var onNewSpace: (() -> Void)?
    var onCommitNewSpace: ((NewSpaceDraft) -> Void)?
    var onRenameSpace: ((SpaceKey, String) -> Void)?
    var onBeginAppearance: (() -> Void)?
    var onUnloadSpace: (() -> Void)?
    var onDeleteSpace: (() -> Void)?
    var onMoveTab: ((UUID, SpaceKey) -> Void)?
    var owningSpaceOfTab: ((UUID) -> SpaceKey?)?
    var onSwipeSpace: ((SpaceSwipeGesture.Direction, CGFloat) -> Bool)?
    /// Header menu Rename. The window expands a collapsed sidebar, then edits.
    var onBeginRename: (() -> Void)?
    /// Page favicon when the shell already has one. Otherwise the sidebar fetches and caches.
    var faviconForTab: ((UUID) -> NSImage?)?

    private let tint = SidebarTintView()
    /// The flush column; the fold overlay moves it, and the band and rows live in its content.
    let columnSurface = SidebarColumnSurface()
    var chromeContentView: NSView { columnSurface.content }
    private var panelPins: [NSLayoutConstraint] = []
    private let column = NSStackView()
    private let pages = NSView()
    private let strip = NSView()
    private let body = NSStackView()
    private let newSpacePage = SidebarNewSpacePage()
    private var pageLeading: NSLayoutConstraint?
    private var pageOffset: CGFloat = 0
    private let essentials = EssentialsGridView()
    private let essentialsScroll = NSScrollView()
    private let essentialDrop = EssentialDropTarget()
    private var essentialDropHeight: NSLayoutConstraint?
    private var essentialDropVisible = false
    private var essentialDropGeneration = MotionGeneration()
    private let header = SpaceHeaderView()
    private let scroll = SidebarListScrollView()
    private let document = FlippedDocumentView()
    private let tabStack = NSStackView()
    private let libraryScroll = NSScrollView()
    private let libraryDocument = FlippedDocumentView()
    private let libraryStack = NSStackView()
    private var librarySections: [LibrarySectionRow]?
    private var libraryRows: [TabRowView] = []
    private let closeUnpinned = ChromeButton()
    private var rowLayoutSignature = ""
    /// Where the pointer last was over the rows, in window coordinates; nil off them.
    private var listPointer: NSPoint?
    private var closeUnpinnedGeneration = MotionGeneration()
    private let newTabRow = NewTabRowView()
    /// The line under the session's pinned rows, hidden while it has none.
    private let pinDivider = PinnedDividerView()
    private let footer = SidebarFooterView()
    let mediaControl = SidebarMediaView()
    private weak var mediaSession: BrowserSession?
    private var mediaInsets: (leading: NSLayoutConstraint, trailing: NSLayoutConstraint)?

    func presentMedia(_ session: BrowserSession?) {
        mediaSession = session
        guard !contentUpdatesSuspended else { mediaDeferred = true; return }
        guard isViewLoaded else { return }
        mediaControl.apply(session, collapsed: false, favicon: session.flatMap { faviconForTab?($0.id) })
    }
    private var contentUpdatesSuspended = false
    /// The current row last brought into view, and a reveal waiting to run (`mac-tab-selection` D2).
    private var revealedCurrent: UUID?
    private var revealedSpace: SpaceKey?
    private var revealPending: Bool?
    private var revealScheduled = false
    private var revealRetries = 0
    private var revealMargin: CGFloat?
    private var revealGlide: CADisplayLink?
    private var faviconSuspension: (store: SidebarFaviconStore, token: UUID)?
    private var motionDeferredModel: SidebarModel?
    private var deferredTitles: [UUID: String] = [:]
    private var deferredProgress: [UUID: Double] = [:]
    private var deferredFaviconKeys: Set<String> = []
    /// Documents already retried per favicon key since its last success; each gets one retry, so
    /// same-origin rows without icons can't retry each other forever. New navigations bring new
    /// documents. Bounded by the documents seen per key; a success clears the key.
    private var faviconRetriedDocuments: [String: Set<UUID>] = [:]
    private var mediaDeferred = false
    private var tabMediaDeferred = false
    private var materialsDeferred = false

    /// Kept across interrupted width transitions; the window's generation-checked
    /// completion is the only caller that resumes normal presentation.
    func suspendContentUpdates() {
        guard !contentUpdatesSuspended else { return }
        contentUpdatesSuspended = true
        faviconSuspension = (faviconStore, faviconStore.suspendUpdates())
    }

    func resumeContentUpdates() {
        guard contentUpdatesSuspended else { return }
        contentUpdatesSuspended = false
        if materialsDeferred { materialsDeferred = false; applyMaterials() }
        if let model = motionDeferredModel {
            motionDeferredModel = nil
            apply(model)
        }
        let titles = deferredTitles
        deferredTitles.removeAll()
        for (id, title) in titles { updateTitle(title, for: id) }
        let progress = deferredProgress
        deferredProgress.removeAll()
        for (id, value) in progress { noteProgress(value, tabID: id) }
        if mediaDeferred { mediaDeferred = false; presentMedia(mediaSession) }
        if tabMediaDeferred { tabMediaDeferred = false; refreshTabMedia() }
        // Store delivery occurs while this controller is still collecting keys,
        // so each row and the essentials grid update at most once below.
        contentUpdatesSuspended = true
        if let token = faviconSuspension {
            faviconSuspension = nil
            token.store.resumeUpdates(token.token)
        }
        contentUpdatesSuspended = false
        let keys = deferredFaviconKeys
        deferredFaviconKeys.removeAll()
        refreshFavicons(matching: keys)
    }

    private var gridHeight: NSLayoutConstraint?
    private var updatingGridHeight = false
    private var didShutdown = false
    private var model = SidebarModel.empty
    private var rows: [UUID: TabRowView] = [:]
    private var folderRows: [UUID: TabRowView] = [:]
    /// A drag over the list (mac-sidebar-folders F9): the mark between rows, the lit
    /// heading, the rows' left edge, and the folded heading about to open.
    private let dropMark = SidebarDropMark()
    private var dropLit: UUID?
    private var dropRowLeft: CGFloat = 0
    private var dropRowRight: CGFloat = 0
    /// Whether the drag would land across the line under the pinned rows, for the tick.
    private var pinsCrossing = false
    private var springFolder: UUID?
    private var springTimer: Timer?
    /// The folder headings the current model draws.
    private var drawnFolderIDs: Set<UUID> = []
    /// A folder just made: renamed in place once its row is drawn.
    private var renamingFolder: UUID?
    private var widthPinned = Set<ObjectIdentifier>()
    private var appearanceObserver: NSObjectProtocol?
    private var editorKeyMonitor: Any?
    private var swipe = SpaceSwipeGesture()
    /// The space a release would commit to; a tick when it changes (mac-trackpad-feedback).
    private var swipeFeedback = FeedbackRegion<SpaceSwipeGesture.Direction?>()
    /// A horizontal swipe began inside the sidebar and has not settled yet.
    private var swipeCaptured = false
    private var spaceSwipeEnabled = true
    private weak var previousEditorResponder: NSResponder?
    private var editorOpen = false
    private var creatingSpace = false
    /// The finger already moved the body. The space change settles from there.
    private var requestedSwipeDirection: (direction: SpaceSwipeGesture.Direction, destination: SpaceKey)?
    private var settleFromFinger = false
    private var tabDragActive = false
    private var displayedSpaceKey: SpaceKey?
    private var editingSpaceKey: SpaceKey?
    private(set) var spaceTransitionCount = 0
    private var deferredModel: SidebarModel?
    private var essentialsLeading: NSLayoutConstraint?
    private var essentialsTrailing: NSLayoutConstraint?
    /// Last progress reported for each tab, so rebuilt rows and reloaded grids reopen
    /// with the spinner their own session still warrants.
    private var loadingProgress: [UUID: Double] = [:]
    private var faviconListener: UUID?
    private var faviconDocumentObserver: NSObjectProtocol?
    private var faviconStore = SidebarFaviconStore.shared
    private var usesPrivateFavicons = false
    /// On-screen page offset captured when a horizontal swipe begins, so a settle can be grabbed.
    private var fingerOriginPinned = false
    private var fingerOrigin: CGFloat = 0
    private var fingerReleaseVelocity: CGFloat = 0
    private var editorGeneration = MotionGeneration()
    private var spaceGeneration = MotionGeneration()
    private var outgoingPage: CALayer?
    private var departureGeneration = MotionGeneration()
    private var departingTokens: [ObjectIdentifier: Int] = [:]
    /// Leaving rows and splits that hold the stack's gap after them in their own height.
    private let gapHolders = NSHashTable<NSView>.weakObjects()
    private var rowStamps: [UUID: RowStamp] = [:]

    private struct RowStamp {
        var item: SidebarModel.Item
        var pinned: Bool
        var accent: NSColor

        func matches(_ item: SidebarModel.Item, pinned: Bool, accent: NSColor) -> Bool {
            self.item == item && self.pinned == pinned && self.accent.isEqual(accent)
        }
    }

    private func configureFavicons(isPrivate: Bool) {
        guard usesPrivateFavicons != isPrivate else { return }
        if let faviconListener { faviconStore.removeListener(faviconListener) }
        if usesPrivateFavicons { SidebarFaviconStore.releasePrivate() }
        usesPrivateFavicons = isPrivate
        faviconStore = isPrivate ? SidebarFaviconStore.acquirePrivate() : .shared
        faviconListener = faviconStore.addListener { [weak self] key in self?.faviconDidChange(key) }
    }

    deinit {
        if let appearanceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appearanceObserver)
        }
        if let editorKeyMonitor {
            NSEvent.removeMonitor(editorKeyMonitor)
        }
    }

    /// Releases observers and transient sidebar UI. Safe to call more than once.
    func shutdown() {
        springTimer?.invalidate()
        springTimer = nil
        guard !didShutdown else { return }
        didShutdown = true
        footer.stopObserving()
        if let token = faviconSuspension {
            faviconSuspension = nil
            token.store.resumeUpdates(token.token)
        }
        if let faviconDocumentObserver { NotificationCenter.default.removeObserver(faviconDocumentObserver) }
        faviconDocumentObserver = nil
        if let appearanceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appearanceObserver)
            self.appearanceObserver = nil
        }
        if let editorKeyMonitor {
            NSEvent.removeMonitor(editorKeyMonitor)
            self.editorKeyMonitor = nil
        }
        newSpacePage.closeSymbolPopover()
        if let faviconListener {
            faviconStore.removeListener(faviconListener)
            self.faviconListener = nil
        }
        if usesPrivateFavicons {
            SidebarFaviconStore.releasePrivate()
            usesPrivateFavicons = false
            faviconStore = .shared
        }
    }

    override func loadView() {
        let backdrop = SidebarBackdrop()
        backdrop.setAccessibilityIdentifier("sidebar")
        // The plain split item carries no landmark of its own; the backdrop is the group.
        backdrop.setAccessibilityElement(true)
        backdrop.setAccessibilityRole(.group)
        backdrop.setAccessibilityLabel("Sidebar")
        backdrop.registerForDraggedTypes([TabDrag.pasteboardType, FolderDrag.pasteboardType, FavoriteDrag.pasteboardType] + BrowserDrop.types)
        backdrop.onURL = { [weak self] url in self?.onDropURL?(url) }
        backdrop.onDropPresence = { [weak self] present in self?.onDropPresence?(present) }
        backdrop.favoriteBand = { [weak self] in
            self?.favoriteDropBand() ?? .zero
        }
        backdrop.onFavorite = { [weak self] url in
            self?.onDropFavorite?(url)
        }
        backdrop.onFavoriteDrag = { [weak self] active in
            self?.setEssentialDropVisible(active)
        }
        view = backdrop
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        columnSurface.translatesAutoresizingMaskIntoConstraints = false
        columnSurface.setAccessibilityIdentifier("sidebar.panel")
        view.addSubview(columnSurface)
        panelPins = [
            columnSurface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            columnSurface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            columnSurface.topAnchor.constraint(equalTo: view.topAnchor),
            columnSurface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ]
        NSLayoutConstraint.activate(panelPins)
        column.orientation = .vertical
        column.alignment = .leading
        column.distribution = .fill
        column.spacing = ChromeTokens.space8
        column.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        column.translatesAutoresizingMaskIntoConstraints = false
        column.wantsLayer = true
        chromeContentView.addSubview(column)

        body.orientation = .vertical
        body.alignment = .leading
        body.distribution = .fill
        body.spacing = ChromeTokens.space8
        body.translatesAutoresizingMaskIntoConstraints = false
        body.wantsLayer = true
        body.setContentHuggingPriority(.defaultLow, for: .vertical)
        body.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        essentials.onHeightChange = { [weak self] in
            self?.updateEssentialsVisibility()
            self?.view.needsLayout = true
        }
        essentials.loadingProgressForItem = { [weak self] id in self?.loadingProgress[id] ?? 0 }
        essentials.setContentHuggingPriority(.required, for: .vertical)
        header.setContentHuggingPriority(.required, for: .vertical)
        footer.setContentHuggingPriority(.required, for: .vertical)

        configureScroll()
        configureCloseUnpinned()
        newTabRow.onNewTab = { [weak self] in self?.onNewTab?() }

        pages.translatesAutoresizingMaskIntoConstraints = false
        pages.wantsLayer = true
        pages.clipsToBounds = true
        pages.layer?.masksToBounds = true
        pages.setContentHuggingPriority(.defaultLow, for: .vertical)
        pages.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        strip.translatesAutoresizingMaskIntoConstraints = false
        strip.wantsLayer = true
        strip.setAccessibilityIdentifier("sidebarPageStrip")
        newSpacePage.translatesAutoresizingMaskIntoConstraints = false
        newSpacePage.isHidden = true
        newSpacePage.onCreate = { [weak self] draft in
            self?.commitNewSpace(draft)
        }
        newSpacePage.onCancel = { [weak self] in
            self?.cancelNewSpace()
        }
        pages.addSubview(strip)
        strip.addSubview(body)
        strip.addSubview(newSpacePage)
        let leading = strip.leadingAnchor.constraint(equalTo: pages.leadingAnchor)
        pageLeading = leading
        NSLayoutConstraint.activate([
            leading,
            strip.topAnchor.constraint(equalTo: pages.topAnchor),
            strip.bottomAnchor.constraint(equalTo: pages.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: strip.leadingAnchor),
            body.topAnchor.constraint(equalTo: strip.topAnchor),
            body.bottomAnchor.constraint(equalTo: strip.bottomAnchor),
            body.widthAnchor.constraint(equalTo: pages.widthAnchor),
            newSpacePage.leadingAnchor.constraint(equalTo: body.trailingAnchor),
            newSpacePage.topAnchor.constraint(equalTo: strip.topAnchor),
            newSpacePage.bottomAnchor.constraint(equalTo: strip.bottomAnchor),
            newSpacePage.trailingAnchor.constraint(equalTo: strip.trailingAnchor),
            newSpacePage.widthAnchor.constraint(equalTo: pages.widthAnchor),
        ])

        column.addArrangedSubview(pages)
        column.addArrangedSubview(mediaControl)
        column.addArrangedSubview(footer)
        mediaInsets = pinHorizontally(mediaControl, in: column, inset: ChromeTokens.Arc.rowInset)
        mediaControl.onGoToTab = { [weak self] id in
            guard let self, self.commandTarget?.canInteract?() != false else { return }
            if self.model.essentials.contains(where: { $0.id == id }) { self.onSelectEssential?(id) }
            else { self.onSelectTab?(id) }
        }
        pinFullWidth(pages, in: column)
        pinFullWidth(footer, in: column)
        essentialsScroll.drawsBackground = false
        // The panel reserves its own controls row. In the compact overlay the window's
        // titlebar safe area overlapped this view, and the automatic top inset pushed the
        // 44 pt tiles down and clipped them behind a scroller.
        essentialsScroll.automaticallyAdjustsContentInsets = false
        essentialsScroll.borderType = .noBorder
        essentialsScroll.hasVerticalScroller = true
        essentialsScroll.autohidesScrollers = true
        essentialsScroll.scrollerStyle = .overlay
        essentialsScroll.documentView = essentials
        essentials.autoresizingMask = [.width]
        body.addArrangedSubview(essentialsScroll)
        body.addArrangedSubview(essentialDrop)
        // Include the gap in the animated height so stack spacing cannot jump at either end.
        body.setCustomSpacing(0, after: essentialDrop)
        let dropHeight = essentialDrop.heightAnchor.constraint(equalToConstant: 0)
        dropHeight.isActive = true
        essentialDropHeight = dropHeight
        body.addArrangedSubview(header)
        body.addArrangedSubview(scroll)
        configureLibraryScroll()
        body.addArrangedSubview(libraryScroll)
        // The lists start their rows `focusRingReach` down, so the header keeps its 4 pt gap.
        body.setCustomSpacing(ChromeTokens.Arc.headerToRows - ChromeTokens.Arc.focusRingReach, after: header)
        let essentialPins = pinHorizontally(essentialsScroll, in: body, inset: ChromeTokens.Arc.rowInset)
        essentialsLeading = essentialPins.leading
        essentialsTrailing = essentialPins.trailing
        pinFullWidth(header, in: body)
        pinFullWidth(essentialDrop, in: body)
        pinFullWidth(scroll, in: body)
        pinFullWidth(libraryScroll, in: body)

        let height = essentialsScroll.heightAnchor.constraint(equalToConstant: 0)
        gridHeight = height
        let guide = chromeContentView
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            column.topAnchor.constraint(equalTo: guide.topAnchor, constant: ChromeTokens.Arc.bandHeight),
            column.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            height,
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        footer.onShowSpace = { [weak self] key in self?.onShowSpace?(key) }
        footer.onHoverSpace = { [weak self] key in self?.onShowSpace?(key) }
        // Picked tabs dropped on another session go together, in order (slice 4).
        footer.onDropTab = { [weak self] key, tabID in
            guard let self else { return }
            let picked = self.pickedCarried(with: .tab(tabID))
            for id in picked.isEmpty ? [tabID] : picked { self.onMoveTab?(id, key) }
        }
        footer.owningSpace = { [weak self] tabID in self?.owningSpaceOfTab?(tabID) }
        footer.onToggleLibrary = { [weak self] in self?.onToggleLibrary?() }
        footer.onShowServers = { [weak self] button in self?.commandTarget?.showLocalServersPopover(from: button) }
        footer.onNewTab = { [weak self] in self?.onNewTab?() }
        footer.onNewSplit = { [weak self] in self?.onNewSplit?() }
        footer.onNewFolder = { [weak self] in self?.newFolder() }
        footer.canNewFolder = { [weak self] in self?.canMakeFolder == true }
        footer.canNewSplit = { [weak self] in self?.commandTarget?.canCreateSplit == true }
        footer.onNewSpace = { [weak self] in self?.onNewSpace?() }
        essentials.faviconForItem = { [weak self] id in
            guard let self else { return nil }
            guard let item = self.model.essentials.first(where: { $0.id == id }) else {
                return self.faviconForTab?(id)
            }
            return self.siteImage(for: item)
        }
        faviconListener = faviconStore.addListener { [weak self] key in
            self?.faviconDidChange(key)
        }
        faviconDocumentObserver = NotificationCenter.default.addObserver(
            forName: BrowserSession.faviconDocumentDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let session = notification.object as? BrowserSession,
                      !self.didShutdown else { return }
                var seen = Set<String>()
                for item in self.model.pinned + self.model.normal + self.model.essentials
                where self.mediaForTab?(item.id) === session {
                    let key = item.faviconKey
                    if seen.insert(key).inserted {
                        _ = self.siteImage(for: item)
                        self.refreshFavicons(matching: key, resolve: false)
                    }
                }
            }
        }
        essentials.onClose = { [weak self] id in self?.onTabCommand?(.close, id) }
        essentials.onDragState = { [weak self] active in self?.setTabDragActive(active) }
        if let backdrop = view as? SidebarBackdrop {
            backdrop.tabOperation = { [weak self] id, point, perform in
                guard let self, self.commandTarget?.canInteract?() != false else { return false }
                if !self.model.isPrivate, self.commandTarget?.onTabCommandState?(id)?.profileID == self.model.spaceKey?.profileID {
                    let isTile = self.model.essentials.contains { $0.id == id }
                    if self.favoriteDropBand().contains(point) {
                        self.showDrop(nil)
                        guard isTile || self.commandTarget?.onTabCommandState?(id)?.canAddEssential == true else { return false }
                        if !perform, isTile { self.autoscrollEssentials(at: point) }
                        if perform {
                            if isTile {
                                let local = self.essentials.convert(point, from: self.view)
                                let target = self.essentials.displayedItemID(at: local)
                                self.onReorderPinned?(id, target)
                            } else { self.onTabCommand?(.addEssential, id) }
                        }
                        return true
                    }
                    if isTile {
                        let list = self.scroll.convert(self.scroll.bounds, to: self.view)
                        guard list.contains(point) else { return false }
                        if perform { self.onTabCommand?(.removeEssential, id) }
                        return true
                    }
                }
                // A tab of this session's list moves within it (F9).
                return self.listDragOperation(.tab(id), at: point, perform: perform)
            }
            backdrop.folderOperation = { [weak self] id, point, perform in
                guard let self, !self.model.isPrivate, self.commandTarget?.canInteract?() != false else { return false }
                return self.listDragOperation(.folder(id), at: point, perform: perform)
            }
            backdrop.onDragFinished = { [weak self] in
                self?.showDrop(nil)
                self?.pinsCrossing = false
            }
        }
        essentials.onSelect = { [weak self] id in self?.onSelectEssential?(id) }
        header.onCommitRename = { [weak self] name in
            guard let self, let key = self.editingSpaceKey else { return }
            self.editingSpaceKey = nil
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.onRenameSpace?(key, trimmed)
        }
        header.menuProvider = { [weak self] in self?.makeHeaderMenu() ?? NSMenu() }
        essentials.contextMenu = { [weak self] item in
            self?.menu(for: item, section: .essential)
        }

        appearanceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyMaterials()
            }
        }
        applyMaterials()
        apply(model)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        onDidAppear?()
        if revealPending != nil { scheduleReveal(after: 0) }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !didShutdown, !contentUpdatesSuspended else { return }
        if editorOpen {
            // Re-anchor the page after every resize, retaining live finger translation.
            if let translation = swipe.trackingTranslation {
                let offset = fingerOriginPinned
                    ? integratedOffset(origin: fingerOrigin, finger: translation)
                    : visualOffset(for: translation)
                guard Motion.finite(offset) else { return }
                if abs(pageOffset - offset) > 0.5 {
                    pageOffset = offset
                    Motion.setConstant(pageLeading, offset)
                    pages.layoutSubtreeIfNeeded()
                }
            } else if strip.layer?.animation(forKey: "pageSlide") == nil, abs(pageOffset + pageWidth) > 0.5 {
                pageOffset = -pageWidth
                Motion.setConstant(pageLeading, -pageWidth)
            }
        }
        updateCloseUnpinnedVisibility()
        let width = essentialsScroll.contentSize.width
        guard width > 1, essentials.hasDisplayedItems else { return }
        essentials.noteWidth(width)
        let contentHeight = essentials.preferredHeight(for: width)
        let height = min(contentHeight, max(0, view.bounds.height * 0.4))
        Motion.setFrame(essentials, NSRect(origin: essentials.frame.origin, size: NSSize(width: width, height: max(contentHeight, height))))
        setGridHeight(height)
    }

    /// Called before either window-level or sidebar-level model deferral.
    func noteSpaceDestination(_ destination: SpaceKey?) {
        if let request = requestedSwipeDirection, request.destination != destination {
            requestedSwipeDirection = nil
            settleFromFinger = false
            fingerReleaseVelocity = 0
        }
    }

    func apply(_ model: SidebarModel) {
        noteSpaceDestination(model.spaceKey)
        guard !contentUpdatesSuspended else { motionDeferredModel = model; return }
        loadViewIfNeeded()
        (view as? SidebarBackdrop)?.acceptsFavorites = !model.isPrivate
        let visibilityChanged = header.isHidden != (librarySections == nil && model.spaceName.isEmpty && !model.isPrivate)
        let finishVisibility = visibilityChanged && Motion.crossFades(view) ? Motion.captureLayout(of: column) : {}
        defer { finishVisibility() }
        if visibilityChanged, Motion.animates(view) { Motion.crossFadeContents(of: column) }
        footer.isHidden = false
        if tabDragActive {
            deferredModel = model
            footer.apply(spaces: model.spaces, collapsed: false, allowsCreate: !model.isPrivate, libraryActive: librarySections != nil)
            setSurfaceTint(surfaceColor(for: model))
            return
        }
        deferredModel = nil
        // A deferred round trip can land on the already displayed space. Retire
        // its request too, so a later click cannot inherit a keyboard direction.
        defer { requestedSwipeDirection = nil }
        let previousSpace = displayedSpaceKey
        let willChangeSpace = previousSpace.map { $0 != model.spaceKey } ?? false
        if willChangeSpace, !editorOpen {
            captureOutgoingPage()
        }
        if let previousSpace, previousSpace != model.spaceKey {
            editingSpaceKey = nil
            header.cancelEditing()
        }
        if self.model.closableID != model.closableID || self.model.spaceKey != model.spaceKey { selectedTabIDs = [] }
        configureFavicons(isPrivate: model.isPrivate)
        self.model = model
        let accent = surfaceColor(for: model)
        setSurfaceTint(accent)
        essentials.setItems(
            model.essentials,
            collapsed: false,
            accent: accent
        )
        updateEssentialsVisibility()
        updateHeader()
        rebuildRows()
        beginRenamingIfNeeded()
        closeUnpinned.isEnabled = model.normal.contains { model.tabFolders[$0.id] == nil }
        updateCloseUnpinnedVisibility()
        footer.apply(spaces: model.spaces, collapsed: false, allowsCreate: !model.isPrivate, libraryActive: librarySections != nil)
        updateContentInsets()
        view.needsLayout = true
        if let previousSpace, let nextSpace = model.spaceKey, previousSpace != nextSpace {
            // Creating keeps the form up until the new space is ready to slide in.
            // Any other space change abandons the draft.
            if editorOpen, !creatingSpace {
                closeEditor(animated: false)
            }
            if !editorOpen {
                animateSpaceChange(from: previousSpace, to: nextSpace, spaces: model.spaces)
            }
        }
        displayedSpaceKey = model.spaceKey
        noteCurrentForReveal()
    }

    func setLibrarySections(_ rows: [LibrarySectionRow]?, selected: Int?) {
        loadViewIfNeeded()
        let wasLibrary = librarySections != nil
        librarySections = rows
        if !wasLibrary, rows != nil {
            header.cancelEditing()
            editingSpaceKey = nil
            if editorOpen { closeEditor(animated: false) }
        }
        if let rows {
            while libraryRows.count > rows.count {
                let row = libraryRows.removeLast()
                libraryStack.removeArrangedSubview(row)
                row.removeFromSuperview()
                widthPinned.remove(ObjectIdentifier(row))
            }
            for (index, section) in rows.enumerated() {
                if index == libraryRows.count {
                    let row = TabRowView()
                    libraryRows.append(row)
                    libraryStack.addArrangedSubview(row)
                    pinFullWidth(row, in: libraryStack)
                }
                let row = libraryRows[index]
                row.apply(section: section, selected: index == selected)
                row.onSelect = { [weak self] in self?.onSelectLibrarySection?(index) }
                row.onMoveFocus = { [weak self] step in
                    guard let self, self.libraryRows.indices.contains(index + step) else { return }
                    self.view.window?.makeFirstResponder(self.libraryRows[index + step])
                }
            }
        }
        scroll.isHidden = rows != nil
        libraryScroll.isHidden = rows == nil
        updateHeader()
        footer.apply(spaces: model.spaces, collapsed: false, allowsCreate: !model.isPrivate, libraryActive: rows != nil)
        view.needsLayout = true
    }

    private func updateHeader() {
        let library = librarySections != nil
        header.apply(
            name: library ? "Library" : (model.isPrivate ? "Private" : model.spaceName),
            symbol: model.spaceSymbol, colorName: model.spaceColorName, collapsed: false,
            canRename: !library && !model.spaceIsDefault && !model.isPrivate,
            isPrivate: model.isPrivate, showsMenu: !library
        )
        header.isHidden = !library && model.spaceName.isEmpty && !model.isPrivate
    }

    private func configureLibraryScroll() {
        libraryScroll.documentView = libraryDocument
        libraryScroll.drawsBackground = false
        libraryScroll.automaticallyAdjustsContentInsets = false
        libraryScroll.contentView.drawsBackground = false
        libraryScroll.hasVerticalScroller = true
        libraryScroll.scrollerStyle = .overlay
        libraryScroll.autohidesScrollers = true
        libraryScroll.hasHorizontalScroller = false
        libraryScroll.horizontalScrollElasticity = .none
        libraryScroll.translatesAutoresizingMaskIntoConstraints = false
        libraryScroll.isHidden = true
        libraryScroll.identifier = NSUserInterfaceItemIdentifier("sidebar.library.scroll")
        libraryStack.orientation = .vertical
        libraryStack.alignment = .leading
        libraryStack.distribution = .gravityAreas
        libraryStack.spacing = ChromeTokens.Arc.rowGap
        libraryStack.translatesAutoresizingMaskIntoConstraints = false
        libraryDocument.translatesAutoresizingMaskIntoConstraints = false
        libraryDocument.addSubview(libraryStack)
        // The same room for a focused row's ring as the tab list.
        let ring = ChromeTokens.Arc.focusRingReach
        NSLayoutConstraint.activate([
            libraryStack.leadingAnchor.constraint(equalTo: libraryDocument.leadingAnchor),
            libraryStack.trailingAnchor.constraint(equalTo: libraryDocument.trailingAnchor),
            libraryStack.topAnchor.constraint(equalTo: libraryDocument.topAnchor, constant: ring),
            libraryDocument.widthAnchor.constraint(equalTo: libraryScroll.contentView.widthAnchor),
            libraryDocument.heightAnchor.constraint(greaterThanOrEqualTo: libraryStack.heightAnchor, constant: 2 * ring),
            libraryDocument.heightAnchor.constraint(greaterThanOrEqualTo: libraryScroll.contentView.heightAnchor),
        ])
        libraryDocument.setContentHuggingPriority(.required, for: .vertical)
        libraryStack.setContentHuggingPriority(.required, for: .vertical)
        libraryScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        libraryScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    func updateTitle(_ title: String, for id: UUID) {
        guard !contentUpdatesSuspended else { deferredTitles[id] = title; return }
        patchTitle(title, id: id, in: &model.pinned)
        patchTitle(title, id: id, in: &model.normal)
        patchTitle(title, id: id, in: &model.essentials)
        rows[id]?.updateTitle(title)
        essentials.updateTitle(title, for: id)
    }

    func title(for id: UUID) -> String? {
        if let row = rows[id] { return row.displayedTitle }
        return model.essentials.first { $0.id == id }?.title
    }

    /// The wash currently on the sidebar. The window surface and the card gutter use the same color.
    var surfaceTint: NSColor { tint.color }

    /// Diagnostics for the spinner flow tests: the last progress reported for a tab.
    func lastReportedProgress(for tabID: UUID) -> Double? { isViewLoaded ? loadingProgress[tabID] : nil }

    /// One tab's progress, reported from its own session through the workspace. Rows and
    /// essentials not named keep their state; a background tab spins on its own.
    func noteProgress(_ progress: Double, tabID: UUID) {
        guard !contentUpdatesSuspended else { deferredProgress[tabID] = progress; return }
        guard isViewLoaded else { return }
        loadingProgress[tabID] = progress
        rows[tabID]?.noteProgress(progress)
        essentials.setLoading(tabID: tabID, progress: progress)
    }

    private func setSurfaceTint(_ color: NSColor, tracking: Bool = false) {
        setSurfaceTint(SidebarSurfaceTint(color: color), tracking: tracking)
    }

    private func setSurfaceTint(_ transition: SidebarSurfaceTint, tracking: Bool) {
        tint.setColor(tracking ? transition.groundColor : transition.accentColor, tracking: tracking)
        onSurfaceTintChange?(transition, tracking)
    }

    private func trackSpaceTint(_ translation: CGFloat) {
        guard !editorOpen, !model.isPrivate,
              let index = model.spaces.firstIndex(where: { $0.id == model.spaceKey }) else { return }
        let neighbor = index + (translation < 0 ? 1 : -1)
        guard model.spaces.indices.contains(neighbor) else {
            setSurfaceTint(surfaceColor(for: model), tracking: true)
            return
        }
        let progress = min(1, abs(translation) / max(pageWidth, 1))
        setSurfaceTint(SidebarSurfaceTint(source: surfaceColor(for: model),
                                        target: SpaceTint.color(named: model.spaces[neighbor].colorName),
                                        progress: progress), tracking: true)
    }

    private func surfaceColor(for model: SidebarModel) -> NSColor {
        model.isPrivate ? ChromeTokens.privateTint : SpaceTint.color(named: model.spaceColorName)
    }

    private func patchTitle(_ title: String, id: UUID, in items: inout [SidebarModel.Item]) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].title = title
    }

    /// Alignment constraints inside `NSStackView` are only priority 250, so a control's
    /// hugging priority wins and the row keeps its intrinsic width. Pin both edges at
    /// required priority. `edgeInsets` are already the stack's padding, so the constant
    /// matches that inset instead of adding a second one.
    private func pinFullWidth(_ view: NSView, in stack: NSStackView) {
        let key = ObjectIdentifier(view)
        guard widthPinned.insert(key).inserted else { return }
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        guard Motion.finite(stack.edgeInsets.left, stack.edgeInsets.right) else { return }
        let leading = view.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: stack.edgeInsets.left)
        let trailing = view.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -stack.edgeInsets.right)
        leading.priority = .required
        trailing.priority = .required
        NSLayoutConstraint.activate([leading, trailing])
    }

    private func applyMaterials() {
        guard !contentUpdatesSuspended else { materialsDeferred = true; return }
        tint.needsDisplay = true
    }

    private func configureScroll() {
        // Replacing the clip view re-arms `NSScrollView.drawsBackground` and gives the
        // fresh clip AppKit's opaque window background, which would paint flat gray over
        // the wash behind the tab list. Attach first; disable background drawing last.
        scroll.contentView = NSClipView()
        scroll.documentView = document
        scroll.identifier = NSUserInterfaceItemIdentifier("sidebar.tabs.scroll")
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.backgroundColor = .clear
        scroll.contentView.drawsBackground = false
        scroll.contentView.backgroundColor = .clear
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        tabStack.orientation = .vertical
        tabStack.alignment = .leading
        tabStack.distribution = .gravityAreas
        tabStack.spacing = ChromeTokens.Arc.rowGap
        tabStack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        tabStack.translatesAutoresizingMaskIntoConstraints = false
        tabStack.setContentHuggingPriority(.required, for: .vertical)
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(tabStack)
        dropMark.isHidden = true
        document.addSubview(dropMark)
        // Room inside the clip above the first row and below the last, for a focused row's
        // ring; the rows sit where they did, as the header's gap gives the same room back.
        let ring = ChromeTokens.Arc.focusRingReach
        let heightMatch = document.heightAnchor.constraint(greaterThanOrEqualTo: tabStack.heightAnchor, constant: 2 * ring)
        let clipMatch = document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor)
        NSLayoutConstraint.activate([
            tabStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            tabStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            tabStack.topAnchor.constraint(equalTo: document.topAnchor, constant: ring),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            heightMatch,
            clipMatch,
        ])
        document.setContentHuggingPriority(.required, for: .vertical)
    }

    /// Clear sits at the end of the line under the pinned rows and shows while the pointer
    /// is on that line, as Search's does. It was an x on the New tab row, where it read as
    /// that row's close and closed every unpinned tab.
    private func configureCloseUnpinned() {
        closeUnpinned.isBordered = false
        closeUnpinned.setButtonType(.momentaryPushIn)
        closeUnpinned.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        closeUnpinned.imagePosition = .imageLeading
        closeUnpinned.attributedTitle = NSAttributedString(string: "Clear", attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: ChromeTokens.Arc.muted.dynamic,
        ])
        closeUnpinned.contentTintColor = ChromeTokens.Arc.muted.dynamic
        closeUnpinned.target = self
        closeUnpinned.action = #selector(closeUnpinned(_:))
        closeUnpinned.identifier = NSUserInterfaceItemIdentifier("closeUnpinned")
        closeUnpinned.setAccessibilityLabel("Clear")
        closeUnpinned.setAccessibilityHelp("Close Unpinned Tabs")
        closeUnpinned.zone = .column
        closeUnpinned.setToolTip(title: "Close Unpinned Tabs", shortcutAction: #selector(AppDelegate.closeUnpinnedTabs(_:)))
        closeUnpinned.isHidden = true
        closeUnpinned.wantsLayer = true
        closeUnpinned.alphaValue = 0
        document.onPointer = { [weak self] point in
            self?.listPointer = point
            self?.updateCloseUnpinnedVisibility()
        }
        pinDivider.installClear(closeUnpinned)
    }

    private func rebuildRows() {
        let lineSignature = model.folderLines.map { line -> String in
            switch line {
            case let .folder(folder, depth, count): "f\(folder.id.uuidString).\(depth).\(folder.isFolded).\(count)"
            case let .tab(id, depth): "t\(id.uuidString).\(depth)"
            }
        }.joined(separator: ",")
        let signature = (model.pinned + model.normal).map { $0.id.uuidString }.joined(separator: ",") + "|" + model.splits.map { $0.map(\.uuidString).joined(separator: ",") }.joined(separator: ";")
            + "|" + lineSignature
        let finishLayout = signature != rowLayoutSignature && Motion.crossFades(view)
            ? Motion.captureLayout(of: body) : {}
        defer { finishLayout() }
        rowLayoutSignature = signature
        let accent = surfaceColor(for: model)
        let animate = Motion.animates(view)
        // Picks are rows on screen: folding a folder unpicks what it hides.
        selectedTabIDs.formIntersection(Set(visibleTabOrder))
        let previousArranged = tabStack.arrangedSubviews
        var origins: [ObjectIdentifier: CGFloat] = [:]
        for arranged in previousArranged {
            origins[ObjectIdentifier(arranged)] = visualMinY(of: arranged)
        }
        for row in rows.values {
            origins[ObjectIdentifier(row)] = visualMinY(of: row)
        }
        let known = rows
        var next: [UUID: TabRowView] = [:]
        func row(for item: SidebarModel.Item, pinned: Bool, depth: Int = 0) -> TabRowView {
            let row = rows[item.id] ?? TabRowView()
            row.indent = CGFloat(depth) * Self.folderIndent
            row.folderNote = model.tabFolders[item.id].flatMap { model.outline.folder($0)?.title }.map { "in \($0)" } ?? ""
            let returning = departingTokens[ObjectIdentifier(row)] != nil
            if returning {
                departingTokens[ObjectIdentifier(row)] = nil
                releaseGap(row)
                row.animateStackPresence(showing: true, completion: nil)
            }
            var presentation = item
            if !selectedTabIDs.isEmpty { presentation.isSelected = selectedTabIDs.contains(item.id) }
            presentation.isCurrent = item.isSelected
            let stamp = RowStamp(item: presentation, pinned: pinned, accent: accent)
            let unchanged = known[item.id] === row && rowStamps[item.id]?.matches(presentation, pinned: pinned, accent: accent) == true
            if !unchanged {
                row.apply(
                    item: presentation,
                    pinned: pinned,
                    collapsed: false,
                    favicon: siteImage(for: presentation),
                    accent: accent,
                    offersReset: pinned && item.offersPinReset
                )
                rowStamps[item.id] = stamp
            }
            if unchanged, !returning {
                next[item.id] = row
                return row
            }
            row.noteProgress(loadingProgress[item.id] ?? 0)
            row.applyMedia(mediaForTab?(item.id))
            let id = item.id
            let section: TabSection = pinned ? .pinned : .normal
            row.contextMenu = { [weak self] in
                guard let self else { return nil }
                let current = (self.model.pinned + self.model.normal).first { $0.id == id }
                guard let current else { return nil }
                return self.menu(for: current, section: section)
            }
            row.onSelect = { [weak self] in self?.selectRow(id) }
            row.onActivateSelected = { [weak self] in
                guard let target = self?.commandTarget, target.canInteract?() != false else { return }
                target.focusAddress()
            }
            row.onMoveFocus = { [weak self] step in self?.moveFocus(from: .tab(id), by: step) }
            row.onSideKey = { [weak self] left in if left { self?.focusFolder(holding: id) } }
            row.onClose = { [weak self] in self?.onCloseTab?(id) }
            row.onDragState = { [weak self] active in self?.setTabDragActive(active) }
            row.dragCount = { [weak self] in self?.pickedCarried(with: .tab(id)).count ?? 1 }
            row.onReset = { [weak self] in self?.onTabCommand?(.reset, id) }
            next[item.id] = row
            return row
        }
        var nextFolders: [UUID: TabRowView] = [:]
        func folderRow(_ folder: TabFolder, depth: Int, count: Int) -> TabRowView {
            let row = folderRows[folder.id] ?? TabRowView()
            if departingTokens[ObjectIdentifier(row)] != nil {
                departingTokens[ObjectIdentifier(row)] = nil
                releaseGap(row)
                row.animateStackPresence(showing: true, completion: nil)
            }
            row.indent = CGFloat(depth) * Self.folderIndent
            row.apply(folder: folder, count: count)
            let id = folder.id
            row.onSelect = { [weak self] in self?.toggleFolder(id) }
            row.onActivateSelected = nil
            row.contextMenu = { [weak self] in self?.folderMenu(id) }
            row.onMoveFocus = { [weak self] step in self?.moveFocus(from: .folder(id), by: step) }
            row.onSideKey = { [weak self] left in self?.folderSideKey(id, left: left) }
            row.onReturn = { [weak self] in
                guard let self, let row = self.folderRows[id] else { return }
                self.beginRename(id, row: row)
            }
            row.onClose = nil
            row.onDragState = { [weak self] active in self?.setTabDragActive(active) }
            row.onReset = nil
            row.folderNote = ""
            nextFolders[folder.id] = row
            return row
        }
        newTabRow.apply(collapsed: false)
        // The quiet "New tab" row sits under the tabs (`mac-card-chrome` D9). With folders,
        // the outline gives the rows and their depth (mac-sidebar-folders F5).
        // The session's own pinned rows lead, over a line.
        var desired: [NSView] = model.pinned.map { row(for: $0, pinned: true) }
        pinDivider.isHidden = model.pinned.isEmpty
        desired.append(pinDivider)
        if model.folderLines.isEmpty {
            desired += model.normal.map { row(for: $0, pinned: false) }
        } else {
            let items = Dictionary(model.normal.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            desired += model.folderLines.compactMap { line -> NSView? in
                switch line {
                case let .folder(folder, depth, count): folderRow(folder, depth: depth, count: count)
                case let .tab(id, depth): items[id].map { row(for: $0, pinned: false, depth: depth) }
                }
            }
        }
        // A heading still fading out stays known, so showing it again revives it.
        for (id, row) in folderRows where nextFolders[id] == nil && departingTokens[ObjectIdentifier(row)] != nil {
            nextFolders[id] = row
        }
        drawnFolderIDs = Set(model.folderLines.compactMap { line in
            if case let .folder(folder, _, _) = line { return folder.id }
            return nil
        })
        folderRows = nextFolders
        desired.append(newTabRow)
        // Full-width member rows share one continuous space-color bar.
        var used = Set<UUID>()
        var grouped: [NSView] = []
        for candidate in desired {
            guard let entry = next.first(where: { $0.value === candidate }),
                  let members = model.splits.first(where: { $0.contains(entry.key) }),
                  let groupID = members.first else { grouped.append(candidate); continue }
            if used.contains(groupID) { continue }
            used.insert(groupID)
            let group = joinedGroups[groupID] ?? SplitRowView()
            joinedGroups[groupID] = group
            group.accent = accent
            let memberRows = members.compactMap { next[$0] }
            if !group.shows(memberRows) {
                for child in memberRows {
                    widthPinned.remove(ObjectIdentifier(child))
                }
                group.install(memberRows)
            }
            if origins[ObjectIdentifier(group)] == nil, let first = memberRows.first {
                origins[ObjectIdentifier(group)] = origins[ObjectIdentifier(first)]
            }
            grouped.append(group)
        }
        desired = grouped
        joinedGroups = joinedGroups.filter { used.contains($0.key) }
        let departing = previousArranged.filter { view in
            guard view !== newTabRow, view !== pinDivider, !desired.contains(where: { $0 === view }) else { return false }
            if let row = view as? TabRowView {
                return !desired.contains { ($0 as? SplitRowView)?.memberRows.contains(where: { $0 === row }) == true }
            }
            return true
        }
        if !animate {
            for view in departing {
                departingTokens[ObjectIdentifier(view)] = nil
                releaseGap(view)
                tabStack.removeArrangedSubview(view)
                view.removeFromSuperview()
                widthPinned.remove(ObjectIdentifier(view))
                markDeparted(view, true)
                releaseDeparted(view, live: next)
            }
            syncStack(desired)
            for view in desired {
                settleStackChild(view, fresh: false)
                markDeparted(view, false)
            }
            rows = next
            finishRowBookkeeping(live: next)
            return
        }
        if departing.isEmpty,
           tabStack.arrangedSubviews.count == desired.count,
           zip(tabStack.arrangedSubviews, desired).allSatisfy({ $0.0 === $0.1 }) {
            rows = next
            finishRowBookkeeping(live: next)
            return
        }
        var order = desired
        for ghost in departing {
            let oldIndex = previousArranged.firstIndex(where: { $0 === ghost }) ?? order.count
            order.insert(ghost, at: min(oldIndex, order.count))
            if departingTokens[ObjectIdentifier(ghost)] == nil {
                departingTokens[ObjectIdentifier(ghost)] = departureGeneration.next()
                dropWash(ghost, live: next)
            }
        }
        for view in desired where stackArrival(view, known: known, previous: previousArranged) == .fresh {
            prepareStackEntrance(view)
        }
        for view in desired where stackArrival(view, known: known, previous: previousArranged) == .regroup {
            (view as? SplitRowView)?.adoptStackHeight(view.intrinsicContentSize.height)
            (view as? TabRowView)?.adoptStackHeight(ChromeTokens.Arc.rowHeight)
            view.alphaValue = 1
        }
        syncStack(order)
        for ghost in departing { holdGap(ghost) }
        tabStack.layoutSubtreeIfNeeded()
        let oldIdentities = previousArranged.compactMap { identityOfStackChild($0, live: next) }
        let newIdentities = desired.compactMap { identityOfStackChild($0, live: next) }
        let orderChanged = oldIdentities != newIdentities
        if orderChanged {
            for view in desired where stackArrival(view, known: known, previous: previousArranged) != .fresh {
                flipStackChild(view, from: origins[ObjectIdentifier(view)])
            }
        }
        for view in desired where stackArrival(view, known: known, previous: previousArranged) == .fresh {
            animateStackPresence(view, showing: true, completion: nil)
        }
        for view in desired { markDeparted(view, false) }
        for ghost in departing {
            let token = departingTokens[ObjectIdentifier(ghost)] ?? departureGeneration.next()
            departingTokens[ObjectIdentifier(ghost)] = token
            animateStackPresence(ghost, showing: false) { [weak self, weak ghost] in
                guard let self, let ghost else { return }
                guard self.departingTokens[ObjectIdentifier(ghost)] == token else { return }
                self.releaseGap(ghost)
                self.tabStack.removeArrangedSubview(ghost)
                ghost.removeFromSuperview()
                self.widthPinned.remove(ObjectIdentifier(ghost))
                self.departingTokens[ObjectIdentifier(ghost)] = nil
                self.markDeparted(ghost, true)
                if let folder = (ghost as? TabRowView)?.representedFolderID, self.folderRows[folder] === ghost,
                   !self.model.folderPaths.contains(where: { $0.id == folder }) || !self.drawnFolderIDs.contains(folder) {
                    self.folderRows[folder] = nil
                }
                // `rows` also retains ghosts. Only model members count as live here.
                let liveIDs = Set((self.model.pinned + self.model.normal).map(\.id))
                self.releaseDeparted(ghost, live: self.rows.filter { liveIDs.contains($0.key) })
            }
        }
        rows = next
        for ghost in departing {
            retainDeparting(ghost)
        }
        finishRowBookkeeping(live: next)
    }

    private enum StackArrival {
        case stay, regroup, fresh
    }

    private func stackArrival(_ view: NSView, known: [UUID: TabRowView], previous: [NSView]) -> StackArrival {
        if view === newTabRow || view === pinDivider || previous.contains(where: { $0 === view }) { return .stay }
        if let row = view as? TabRowView, let id = row.representedTabID, known[id] === row, !row.departedStack { return .regroup }
        if let group = view as? SplitRowView {
            let members = group.memberRows
            let regroup = !members.isEmpty && members.allSatisfy { row in
                guard let id = row.representedTabID, !row.departedStack else { return false }
                return known[id] != nil
            }
            return regroup ? .regroup : .fresh
        }
        return .fresh
    }

    private func identityOfStackChild(_ view: NSView, live: [UUID: TabRowView]) -> String? {
        if view === newTabRow { return "new" }
        if view === pinDivider { return "pins" }
        if let row = view as? TabRowView, let folder = row.representedFolderID { return "folder.\(folder.uuidString)" }
        if let row = view as? TabRowView, let id = row.representedTabID, live[id] != nil {
            return "row.\(id.uuidString)"
        }
        if let group = view as? SplitRowView {
            let ids = group.memberRows.compactMap(\.representedTabID).map(\.uuidString).joined(separator: "+")
            return "split.\(ids)"
        }
        return nil
    }

    private func syncStack(_ order: [NSView]) {
        for view in tabStack.arrangedSubviews where !order.contains(where: { $0 === view }) {
            tabStack.removeArrangedSubview(view)
            view.removeFromSuperview()
            widthPinned.remove(ObjectIdentifier(view))
        }
        for (index, view) in order.enumerated() {
            if tabStack.arrangedSubviews.indices.contains(index), tabStack.arrangedSubviews[index] === view {
                pinFullWidth(view, in: tabStack)
                continue
            }
            if view.superview != nil {
                (view.superview as? NSStackView)?.removeArrangedSubview(view)
                view.removeFromSuperview()
                widthPinned.remove(ObjectIdentifier(view))
            }
            tabStack.insertArrangedSubview(view, at: min(index, tabStack.arrangedSubviews.count))
            pinFullWidth(view, in: tabStack)
        }
    }

    private func settleStackChild(_ view: NSView, fresh: Bool) {
        _ = fresh
        if let row = view as? TabRowView {
            row.adoptStackHeight(ChromeTokens.Arc.rowHeight)
            row.alphaValue = 1
        } else if let group = view as? SplitRowView {
            group.adoptStackHeight(group.intrinsicContentSize.height)
            group.alphaValue = 1
            for member in group.memberRows {
                member.releaseStackHeight()
                member.alphaValue = 1
            }
        }
        guard let layer = view.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "rowFlip")
        layer.setValue(0, forKeyPath: "transform.translation.y")
        layer.opacity = 1
        CATransaction.commit()
    }

    private func prepareStackEntrance(_ view: NSView) {
        if let row = view as? TabRowView {
            row.prepareStackEntrance()
        } else if let group = view as? SplitRowView {
            group.prepareStackEntrance()
            for member in group.memberRows {
                member.releaseStackHeight()
                member.alphaValue = 1
            }
        }
    }

    private func animateStackPresence(_ view: NSView, showing: Bool, completion: (() -> Void)?) {
        if let row = view as? TabRowView {
            row.animateStackPresence(showing: showing, completion: completion)
        } else if let group = view as? SplitRowView {
            group.animateStackPresence(showing: showing, completion: completion)
        } else {
            completion?()
        }
    }

    private func flipStackChild(_ view: NSView, from oldY: CGFloat?) {
        if Motion.crossFades(self.view) {
            Motion.crossFadeContents(of: view, duration: Motion.reduced)
            return
        }
        guard Motion.animates(self.view) else { return }
        guard let oldY, let layer = view.layer else { return }
        let correction = oldY - view.frame.minY
        guard Motion.finite(correction), abs(correction) > 0.5 else { return }
        view.wantsLayer = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "rowFlip")
        layer.setValue(correction, forKeyPath: "transform.translation.y")
        CATransaction.commit()
        SidebarMotion.flip(layer, "transform.translation.y", from: correction, key: "rowFlip")
    }

    private func visualMinY(of view: NSView) -> CGFloat {
        guard let superview = view.superview else { return view.frame.minY }
        var y = view.frame.minY
        if let layer = view.layer, layer.animationKeys()?.isEmpty == false {
            y += Motion.current(layer, "transform.translation.y")
        }
        if superview === tabStack { return y }
        var point = NSPoint(x: 0, y: y)
        point = superview.convert(point, to: tabStack)
        if superview !== tabStack, let layer = superview.layer, layer.animationKeys()?.isEmpty == false {
            point.y += Motion.current(layer, "transform.translation.y")
        }
        return point.y
    }

    /// A leaving row or split takes the gap after it into its own height, so its whole pitch
    /// closes on the curve and removing it at the end moves nothing. Before, a gap outlived
    /// the shrunken row and the whole list snapped 5 pt when it went. Re-applied on every pass: re-inserting a
    /// view into the stack forgets its custom spacing.
    private func holdGap(_ ghost: NSView) {
        guard ghost.superview === tabStack else { return }
        if !gapHolders.contains(ghost) {
            gapHolders.add(ghost)
            growStackHeight(of: ghost, by: tabStack.spacing)
        }
        tabStack.setCustomSpacing(0, after: ghost)
    }

    /// The gap goes back to the stack: a row that returns, or one about to be removed.
    private func releaseGap(_ view: NSView) {
        guard gapHolders.contains(view) else { return }
        gapHolders.remove(view)
        growStackHeight(of: view, by: -tabStack.spacing)
        if view.superview === tabStack { tabStack.setCustomSpacing(NSStackView.useDefaultSpacing, after: view) }
    }

    private func growStackHeight(of view: NSView, by delta: CGFloat) {
        if let row = view as? TabRowView { row.growStackHeight(by: delta) }
        if let group = view as? SplitRowView { group.growStackHeight(by: delta) }
    }

    /// A closing row loses its wash at once; its stamp goes too, so a row that comes back is
    /// drawn again from its item. A leaving split's members that stay in the list as rows
    /// (the split was undone) keep theirs.
    private func dropWash(_ ghost: NSView, live: [UUID: TabRowView]) {
        let members = (ghost as? SplitRowView)?.memberRows ?? [ghost as? TabRowView].compactMap { $0 }
        for row in members {
            if let id = row.representedTabID, live[id] === row { continue }
            row.dropWashForDeparture()
            if let id = row.representedTabID { rowStamps[id] = nil }
        }
    }

    private func retainDeparting(_ view: NSView) {
        if let row = view as? TabRowView, let id = row.representedTabID {
            rows[id] = row
        }
        if let group = view as? SplitRowView {
            for row in group.memberRows {
                if let id = row.representedTabID { rows[id] = row }
            }
        }
    }

    private func releaseDeparted(_ view: NSView, live: [UUID: TabRowView]) {
        func drop(_ row: TabRowView) {
            guard let id = row.representedTabID, live[id] == nil else { return }
            if rows[id] === row { rows[id] = nil }
            rowStamps[id] = nil
        }
        if let row = view as? TabRowView { drop(row) }
        if let group = view as? SplitRowView {
            for row in group.memberRows { drop(row) }
        }
    }

    private func finishRowBookkeeping(live: [UUID: TabRowView]) {
        let essentialIDs = Set(model.essentials.map(\.id))
        loadingProgress = loadingProgress.filter { live[$0.key] != nil || essentialIDs.contains($0.key) || rows[$0.key] != nil }
    }

    func selectRow(_ id: UUID, modifiers: NSEvent.ModifierFlags? = nil) {
        let flags = modifiers ?? NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) {
            if selectedTabIDs.isEmpty, let active = model.closableID { selectedTabIDs.insert(active) }
            if selectedTabIDs.contains(id) { selectedTabIDs.remove(id) } else { selectedTabIDs.insert(id) }
            rebuildRows()
        } else if flags.contains(.shift), let anchor = model.closableID {
            // Only rows on screen: never tabs hidden in a folded folder.
            let ordered = visibleTabOrder
            if let a = ordered.firstIndex(of: anchor), let b = ordered.firstIndex(of: id) {
                selectedTabIDs = Set(ordered[min(a,b)...max(a,b)])
                rebuildRows()
            }
        } else {
            selectedTabIDs = []
            // A row the person clicked only comes whole into view: it never slides away from
            // under the pointer (`mac-tab-selection` D2).
            if id != model.closableID { revealMargin = 0 }
            onSelectTab?(id)
        }
    }

    @objc private func closeUnpinned(_ sender: Any?) { onCloseUnpinned?() }

    /// The line's band and the row gaps on either side of it (19 pt), where Clear answers.
    private func pointerOnPinsLine() -> Bool {
        guard let listPointer, !pinDivider.isHidden, pinDivider.window != nil else { return false }
        let local = pinDivider.convert(listPointer, from: nil)
        return pinDivider.bounds.insetBy(dx: 0, dy: -ChromeTokens.Arc.rowGap).contains(local)
    }

    private func updateCloseUnpinnedVisibility() {
        // No line, no Clear: ⇧⌘K and the Tab menu still clear without pinned rows.
        let visible = closeUnpinned.isEnabled && !model.pinned.isEmpty && pointerOnPinsLine()
        pinDivider.clearShown = visible
        guard (closeUnpinned.alphaValue > 0) != visible else { return }
        let token = closeUnpinnedGeneration.next()
        if visible { closeUnpinned.isHidden = false }
        SidebarMotion.fade(closeUnpinned, to: visible ? 1 : 0,
            duration: SidebarMotion.opacityDuration(for: closeUnpinned, preferred: visible ? Motion.feedback : 0.15)) { [weak self] in
                guard let self, self.closeUnpinnedGeneration.isCurrent(token), !visible else { return }
                self.closeUnpinned.isHidden = true
            }
    }

    func beginHeaderRename() {
        editingSpaceKey = model.spaceKey
        header.beginEditing()
    }

    func makeHeaderMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let canEdit = !model.spaceIsDefault && !model.isPrivate && !model.spaceName.isEmpty
        menu.addItem(headerItem("Rename", #selector(renameFromMenu(_:)), "space.menu.rename", canEdit))
        menu.addItem(headerItem("Color and Symbol", #selector(appearanceFromMenu(_:)), "space.menu.appearance", !model.spaceName.isEmpty))
        menu.addItem(headerItem("Sleep Session", #selector(unloadFromMenu(_:)), "space.menu.unload", !model.spaceName.isEmpty))
        menu.addItem(headerItem("Delete Session", #selector(deleteFromMenu(_:)), "space.menu.delete", canEdit))
        return menu
    }

    /// Hiding the compact overlay also ends any gesture captured before it hid.
    func setSpaceSwipeEnabled(_ enabled: Bool) {
        guard spaceSwipeEnabled != enabled else { return }
        spaceSwipeEnabled = enabled
        if !enabled {
            setSurfaceTint(surfaceColor(for: model))
            swipe.reset()
            swipeCaptured = false
            if editorOpen, !creatingSpace {
                closeEditor(animated: false)
            } else if !editorOpen {
                setPageOffset(0, animated: false)
            }
        }
    }

    /// Shared recognition for the window monitor and synthetic scroll phases.
    /// A gesture that began inside the sidebar keeps receiving end, cancel, and momentum
    /// after the pointer leaves. A gesture that begins outside is ignored.
    /// `tracking` is the raw finger translation. A missing neighbor only resists visually,
    /// and a commit that way springs back. Keyboard switching still wraps.
    @discardableResult
    func receiveSpaceSwipe(
        phase: SpaceSwipeGesture.Phase,
        deltaX: CGFloat,
        deltaY: CGFloat,
        pointerInsideSidebar: Bool = true,
        source: SpaceSwipeGesture.Source = .sidebar,
        policyWidth: CGFloat? = nil,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> SpaceSwipeGesture.Result {
        guard !didShutdown, !model.isPrivate, source == .window || spaceSwipeEnabled else { return .ignore }
        if phase == .began {
            // A vertical scroll also begins here. Don't pin the page until the gesture is horizontal.
            fingerOriginPinned = false
            swipeCaptured = source == .window || pointerInsideSidebar
            if !swipeCaptured {
                return .ignore
            }
        } else if !swipeCaptured {
            return .ignore
        }
        let width = source == .window ? max(policyWidth ?? view.bounds.width, 1) : max(view.bounds.width, 1)
        if phase == .began { swipeFeedback.reset() }
        let result = swipe.send(
            phase: phase,
            deltaX: deltaX,
            deltaY: deltaY,
            sidebarWidth: width,
            timestamp: timestamp
        )
        if case .tracking(let translation) = result, phase == .began || phase == .changed {
            // Only a space that exists counts; a blocked edge resists without a tick.
            let target = editorOpen ? nil : SpaceSwipeGesture.committingDirection(translation: translation, width: width)
                .flatMap { canMove($0) ? $0 : nil }
            if swipeFeedback.update(target) { TrackpadFeedback.play(.threshold) }
        }
        let applied = applySwipe(result)
        if phase == .ended || phase == .cancelled || phase == .momentum {
            swipeCaptured = false
            swipeFeedback.reset()
        }
        if phase == .cancelled { swipe.reset() }
        return applied
    }

    private func headerItem(_ title: String, _ action: Selector, _ identifier: String, _ enabled: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        return item
    }

    @objc private func renameFromMenu(_ sender: Any?) {
        if let onBeginRename {
            onBeginRename()
        } else {
            beginHeaderRename()
        }
    }
    @objc private func appearanceFromMenu(_ sender: Any?) { onBeginAppearance?() }
    @objc private func unloadFromMenu(_ sender: Any?) { onUnloadSpace?() }
    @objc private func deleteFromMenu(_ sender: Any?) { onDeleteSpace?() }

    private func updateContentInsets() {
        let inset = ChromeTokens.Arc.rowInset
        Motion.setConstant(essentialsLeading, inset)
        Motion.setConstant(essentialsTrailing, -inset)
    }

    private func pinHorizontally(
        _ view: NSView,
        in stack: NSStackView,
        inset: CGFloat
    ) -> (leading: NSLayoutConstraint, trailing: NSLayoutConstraint) {
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let inset = Motion.finite(inset) ? inset : 0
        let leading = view.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: inset)
        let trailing = view.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -inset)
        leading.priority = .required
        trailing.priority = .required
        NSLayoutConstraint.activate([leading, trailing])
        return (leading, trailing)
    }

    var onTabDragState: ((Bool) -> Void)?

    private func setTabDragActive(_ active: Bool) {
        onTabDragState?(active)
        tabDragActive = active
        guard !active, let deferred = deferredModel else { return }
        deferredModel = nil
        apply(deferred)
    }

    func containsVisibleSwipePoint(_ location: NSPoint) -> Bool {
        guard spaceSwipeEnabled, !view.isHiddenOrHasHiddenAncestor else { return false }
        var ancestor: NSView? = view
        while let current = ancestor {
            guard current.alphaValue > 0 else { return false }
            ancestor = current.superview
        }
        // The fold overlay doesn't clip, so `visibleRect` can reach past the sidebar's bounds.
        return view.bounds.intersection(view.visibleRect).contains(view.convert(location, from: nil))
    }

    /// The monitor owns horizontal routing. A vertical lock passes all remaining
    /// samples, including momentum, to AppKit without a second per-sample filter.
    func handleSpaceSwipeScroll(_ event: NSEvent) -> NSEvent? {
        guard event.window === view.window, spaceSwipeEnabled, !model.isPrivate,
              !view.isHiddenOrHasHiddenAncestor else { return event }
        let inside = containsVisibleSwipePoint(event.locationInWindow)
        guard let phase = swipePhase(of: event), event.hasPreciseScrollingDeltas else { return event }
        guard inside || swipeCaptured else { return event }
        guard phase == .began || swipeCaptured else { return event }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let result = receiveSpaceSwipe(
            phase: phase,
            deltaX: dx,
            deltaY: dy,
            pointerInsideSidebar: inside,
            timestamp: event.timestamp
        )
        // Continue settling a captured gesture outside, but never consume page events.
        let intercept = swipe.intercepts(deltaX: dx, deltaY: dy)
        return inside && (intercept || result != .ignore) ? nil : event
    }

    private func swipePhase(of event: NSEvent) -> SpaceSwipeGesture.Phase? {
        if event.phase.contains(.began) { return .began }
        if event.phase.contains(.cancelled) { return .cancelled }
        if event.phase.contains(.ended) { return .ended }
        if !event.momentumPhase.isEmpty { return .momentum }
        if event.phase.contains(.changed) { return .changed }
        return nil
    }

    func requestSpaceSwitchDirection(_ direction: SpaceSwipeGesture.Direction?, destination: SpaceKey? = nil) {
        requestedSwipeDirection = direction.flatMap { direction in
            destination.map { (direction: direction, destination: $0) }
        }
    }

    private func applySwipe(_ result: SpaceSwipeGesture.Result) -> SpaceSwipeGesture.Result {
        switch result {
        case .ignore:
            return .ignore
        case .tracking(let offset):
            followFinger(offset)
            return .tracking(offset)
        case .springBack(let velocity):
            setSurfaceTint(surfaceColor(for: model))
            setPageOffset(editorOpen ? -pageWidth : 0, animated: true, velocity: velocity)
            return .springBack(velocity: velocity)
        case .commit(let direction, let velocity):
            if editorOpen {
                if direction == .previous, !creatingSpace {
                    cancelNewSpace()
                } else {
                    setPageOffset(-pageWidth, animated: true, velocity: velocity)
                }
                return .springBack(velocity: velocity)
            }
            guard canMove(direction) else {
                setSurfaceTint(surfaceColor(for: model))
                setPageOffset(0, animated: true, velocity: velocity)
                return .springBack(velocity: velocity)
            }
            settleFromFinger = true
            fingerReleaseVelocity = velocity
            if onSwipeSpace?(direction, velocity) != true {
                setSurfaceTint(surfaceColor(for: model))
                settleFromFinger = false
                requestedSwipeDirection = nil
                setPageOffset(0, animated: true, velocity: velocity)
            }
            return .commit(direction, velocity: velocity)
        }
    }

    /// The finger already moved the strip. A neighbor follows 1:1. The first space,
    /// the last space, and a single space follow at `edgeResistance` and spring back.
    /// A swipe that starts during a settle continues from the on-screen offset.
    private func followFinger(_ translation: CGFloat) {
        trackSpaceTint(translation)
        guard !Motion.crossFades(view) else { return }
        if !fingerOriginPinned {
            fingerOriginPinned = true
            let presented = presentedPageOffset()
            _ = spaceGeneration.next()
            pinPage(to: presented)
            fingerOrigin = presented
        }
        let visual = integratedOffset(origin: fingerOrigin, finger: translation)
        guard Motion.finite(visual) else { return }
        // Tracking owns the constraint. setPageOffset would drop the outgoing snapshot
        // and bump the generation on every sample.
        pageOffset = visual
        Motion.setConstant(pageLeading, visual)
        pages.layoutSubtreeIfNeeded()
    }

    /// Resistance applies only to travel past the legal range, not to an offset that is already on screen.
    private func integratedOffset(origin: CGFloat, finger: CGFloat) -> CGFloat {
        let minBound: CGFloat?
        let maxBound: CGFloat?
        if editorOpen {
            minBound = -pageWidth
            maxBound = 0
        } else {
            minBound = canMove(.next) ? nil : 0
            maxBound = canMove(.previous) ? nil : 0
        }
        return SpaceSwipeGesture.integrate(origin: origin, delta: finger, min: minBound, max: maxBound)
    }

    private func visualOffset(for translation: CGFloat) -> CGFloat {
        let resistance = SpaceSwipeGesture.edgeResistance
        if editorOpen {
            let width = pageWidth
            if translation < 0 { return -width + translation * resistance }
            if translation > width { return (translation - width) * resistance }
            return -width + translation
        }
        guard translation != 0 else { return 0 }
        let direction: SpaceSwipeGesture.Direction = translation < 0 ? .next : .previous
        return canMove(direction) ? translation : translation * resistance
    }

    private func canMove(_ direction: SpaceSwipeGesture.Direction) -> Bool {
        let spaces = model.spaces
        guard let key = model.spaceKey, let index = spaces.firstIndex(where: { $0.id == key }) else {
            return false
        }
        switch direction {
        case .next: return index + 1 < spaces.count
        case .previous: return index > 0
        }
    }

    /// The outgoing page leaves and the incoming page arrives on `Motion.space`.
    /// "Next" moves content left, the same direction as a leftward swipe.
    /// Reduce Motion cross-fades the outgoing snapshot into the page already at rest.
    private func animateSpaceChange(
        from old: SpaceKey,
        to new: SpaceKey,
        spaces: [SidebarModel.SpaceButton]
    ) {
        guard old != new else {
            discardOutgoingPage()
            return
        }
        spaceTransitionCount += 1
        let direction = requestedSwipeDirection.flatMap { request in
            request.destination == new ? request.direction : nil
        } ?? slideDirection(from: old, to: new, spaces: spaces)
        requestedSwipeDirection = nil
        let velocity = settleFromFinger ? fingerReleaseVelocity : 0
        settleFromFinger = false
        fingerReleaseVelocity = 0
        if !Motion.animates(view) && !Motion.crossFades(view) {
            discardOutgoingPage()
            pinPage(to: 0)
            finishClosedEditor()
            return
        }
        if Motion.crossFades(view) {
            crossFadeSpaceChange()
            return
        }
        slideSpace(direction: direction, velocity: velocity)
    }

    private func slideDirection(
        from old: SpaceKey,
        to new: SpaceKey,
        spaces: [SidebarModel.SpaceButton]
    ) -> SpaceSwipeGesture.Direction {
        guard let oldIndex = spaces.firstIndex(where: { $0.id == old }),
              let newIndex = spaces.firstIndex(where: { $0.id == new }),
              oldIndex != newIndex else { return .next }
        let count = spaces.count
        if count > 2, oldIndex == count - 1, newIndex == 0 { return .next }
        if count > 2, oldIndex == 0, newIndex == count - 1 { return .previous }
        return newIndex > oldIndex ? .next : .previous
    }

    /// Layout constant is the model position, so clicks match the page on screen.
    /// The layer spring only covers the slide and starts from the presented offset.
    private func setPageOffset(
        _ x: CGFloat,
        animated: Bool,
        velocity: CGFloat = 0,
        completion: (() -> Void)? = nil
    ) {
        guard Motion.finite(x, velocity) else { return }
        let plays = animated && (Motion.animates(view) || Motion.crossFades(view))
        if !plays {
            _ = spaceGeneration.next()
            pinPage(to: x)
            discardOutgoingPage()
            finishClosedEditor()
            completion?()
            return
        }
        if Motion.crossFades(view) {
            // Same content springing back has nothing to cross-fade.
            _ = spaceGeneration.next()
            pinPage(to: x)
            discardOutgoingPage()
            finishClosedEditor()
            completion?()
            return
        }
        let presented = presentedPageOffset()
        let token = spaceGeneration.next()
        pageOffset = x
        Motion.setConstant(pageLeading, x)
        strip.wantsLayer = true
        let start = presented - x
        guard Motion.finite(start) else { pinPage(to: x); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.layer?.removeAnimation(forKey: "pageSlide")
        strip.layer?.setValue(start, forKeyPath: "transform.translation.x")
        CATransaction.commit()
        pages.layoutSubtreeIfNeeded()
        guard let layer = strip.layer else {
            completion?()
            return
        }
        let animation = Motion.spring("transform.translation.x", from: start, to: 0, velocity: velocity, Motion.space)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(Motion.completion(after: animation.duration, token: token,
            isCurrent: { [weak self] token in self?.spaceGeneration.isCurrent(token) == true }, run: { [weak self] in
            guard let self, self.spaceGeneration.isCurrent(token) else { return }
            self.strip.layer?.removeAnimation(forKey: "pageSlide")
            self.retireOutgoingPage(token: token)
            self.finishClosedEditor()
            completion?()
        }))
        layer.setValue(0, forKeyPath: "transform.translation.x")
        layer.add(animation, forKey: "pageSlide")
        CATransaction.commit()
    }

    private func presentedPageOffset() -> CGFloat {
        let base = pageLeading?.constant ?? pageOffset
        guard let layer = strip.layer else { return base }
        let offset = base + Motion.current(layer, "transform.translation.x")
        return Motion.finite(offset) ? offset : 0
    }

    private func pinPage(to visual: CGFloat) {
        guard Motion.finite(visual) else { return }
        let snapshotTranslation = outgoingPage.map { Motion.current($0, "transform.translation.x") }
        pageOffset = visual
        Motion.setConstant(pageLeading, visual)
        strip.wantsLayer = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.layer?.removeAnimation(forKey: "pageSlide")
        strip.layer?.setValue(0, forKeyPath: "transform.translation.x")
        if let outgoingPage, let snapshotTranslation {
            outgoingPage.removeAnimation(forKey: "pageSlide")
            outgoingPage.setValue(snapshotTranslation, forKeyPath: "transform.translation.x")
        }
        CATransaction.commit()
        pages.layoutSubtreeIfNeeded()
    }

    private func updateEssentialsVisibility() {
        let empty = !essentials.hasDisplayedItems
        if empty { setGridHeight(0) }
        if essentialsScroll.isHidden != empty {
            Motion.crossFadeContents(of: body, duration: Motion.crossFades(body) ? Motion.reduced : Motion.crossFade)
        }
        essentials.isHidden = empty
        essentialsScroll.isHidden = empty
    }

    private func setGridHeight(_ height: CGFloat) {
        guard Motion.finite(height) else { return }
        guard let gridHeight, abs(gridHeight.constant - height) > 0.5 else { return }
        if Motion.animates(view) {
            Motion.animate(.chrome, in: view) {
                Motion.setConstant(gridHeight, height, animated: true)
            }
            return
        }
        let finishLayout = Motion.crossFades(view) ? Motion.captureLayout(of: body) : {}
        defer { finishLayout() }
        Motion.setConstant(gridHeight, height)
        // viewDidLayout is too late for this pass to pick up the new constant.
        // A collapse used to leave the two-row height in place after the sidebar widened.
        guard !updatingGridHeight else { return }
        updatingGridHeight = true
        view.layoutSubtreeIfNeeded()
        updatingGridHeight = false
    }

    /// Capture only the clipped, visible composite at one pixel per point. Rendering
    /// the presentation tree includes the previous outgoing page during interruption.
    private func captureOutgoingPage() {
        guard Motion.animates(view) || Motion.crossFades(view),
              pages.bounds.width > 1, pages.bounds.height > 1,
              let source = pages.layer?.presentation() ?? pages.layer else { return }
        #if DEBUG
        let log = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "Motion")
        let signpost = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: "sidebar.capture", signpostID: signpost)
        defer { os_signpost(.end, log: log, name: "sidebar.capture", signpostID: signpost) }
        #endif
        let size = pages.bounds.size
        guard Motion.finite(size.width, size.height),
              size.width < CGFloat(Int.max), size.height < CGFloat(Int.max) else { return }
        guard let context = CGContext(data: nil, width: Int(ceil(size.width)), height: Int(ceil(size.height)),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        source.render(in: context)
        guard let image = context.makeImage() else { return }
        let snapshot = CALayer()
        snapshot.name = "sidebarOutgoingPage"
        snapshot.contents = image
        snapshot.contentsScale = 1
        Motion.setFrame(snapshot, NSRect(x: -presentedPageOffset(), y: 0, width: size.width, height: size.height))
        snapshot.zPosition = 1000
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.layer?.addSublayer(snapshot)
        outgoingPage?.removeFromSuperlayer()
        outgoingPage = snapshot
        CATransaction.commit()
    }

    /// Cleanup belongs to the editor's current state, not one particular strip spring.
    private func finishClosedEditor() {
        guard !editorOpen else { return }
        newSpacePage.isHidden = true
        newSpacePage.alphaValue = 1
    }

    private func discardOutgoingPage() {
        outgoingPage?.removeFromSuperlayer()
        outgoingPage = nil
    }

    private func retireOutgoingPage(token: Int) {
        guard spaceGeneration.isCurrent(token), let snapshot = outgoingPage else { return }
        snapshot.removeFromSuperlayer()
        if outgoingPage === snapshot { outgoingPage = nil }
    }

    /// Outgoing snapshot and incoming page share the strip, so one spring moves both.
    /// The snapshot's own translation keeps it over the outgoing page while the strip travels.
    private func slideSpace(direction: SpaceSwipeGesture.Direction, velocity: CGFloat) {
        let width = pageWidth
        let travel: CGFloat = direction == .next ? -width : width
        // A second switch during a settle continues from the page on screen.
        // The composite is viewport-relative (0…W), regardless of the old strip offset.
        let incomingStart = -travel
        let token = spaceGeneration.next()
        pageOffset = 0
        Motion.setConstant(pageLeading, 0)
        strip.wantsLayer = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.layer?.removeAnimation(forKey: "pageSlide")
        strip.layer?.setValue(incomingStart, forKeyPath: "transform.translation.x")
        outgoingPage?.removeAnimation(forKey: "pageSlide")
        if let outgoingPage {
            Motion.setFrame(outgoingPage, CGRect(x: 0, y: outgoingPage.frame.origin.y, width: outgoingPage.frame.width, height: outgoingPage.frame.height))
        }
        outgoingPage?.setValue(travel, forKeyPath: "transform.translation.x")
        CATransaction.commit()
        pages.layoutSubtreeIfNeeded()
        guard let layer = strip.layer else { return }
        let animation = Motion.spring("transform.translation.x", from: incomingStart, to: 0, velocity: velocity, Motion.space)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(Motion.completion(after: animation.duration, token: token,
            isCurrent: { [weak self] token in self?.spaceGeneration.isCurrent(token) == true }, run: { [weak self] in
            guard let self, self.spaceGeneration.isCurrent(token) else { return }
            self.strip.layer?.removeAnimation(forKey: "pageSlide")
            self.retireOutgoingPage(token: token)
            self.finishClosedEditor()
        }))
        layer.setValue(0, forKeyPath: "transform.translation.x")
        layer.add(animation, forKey: "pageSlide")
        CATransaction.commit()
    }

    private func crossFadeSpaceChange() {
        let token = spaceGeneration.next()
        pinPage(to: 0)
        guard let snapshot = outgoingPage else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        Motion.setFrame(snapshot, CGRect(x: 0, y: snapshot.frame.origin.y, width: snapshot.frame.width, height: snapshot.frame.height))
        snapshot.setValue(0, forKeyPath: "transform.translation.x")
        CATransaction.commit()
        Motion.fade(snapshot, to: 0, duration: Motion.reduced) { [weak self] in
            guard let self, self.spaceGeneration.isCurrent(token), self.outgoingPage === snapshot else { return }
            self.retireOutgoingPage(token: token)
            self.finishClosedEditor()
        }
    }

    private var pageWidth: CGFloat {
        guard Motion.finite(pages.bounds.width, view.bounds.width) else { return 1 }
        if pages.bounds.width > 1 { return pages.bounds.width }
        if view.bounds.width > 1 { return view.bounds.width }
        return 1
    }

    func presentNewSpace(
        profiles: [BrowserProfile],
        currentProfileID: UUID,
        suggestedName: @escaping (UUID) -> String
    ) {
        guard !model.isPrivate else { return }
        loadViewIfNeeded()
        if editorOpen {
            let token = editorGeneration.value
            DispatchQueue.main.async { [weak self] in
                guard let self, self.editorGeneration.isCurrent(token), self.editorOpen else { return }
                self.newSpacePage.focusName()
            }
            return
        }
        let token = editorGeneration.next()
        view.layoutSubtreeIfNeeded()
        newSpacePage.configure(
            profiles: profiles,
            currentProfileID: currentProfileID,
            suggestedName: suggestedName
        )
        let responder = view.window?.firstResponder
        // A field editor is shared by the window: remember its owning control instead.
        previousEditorResponder = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSResponder : nil } ?? responder
        if Motion.crossFades(view) { captureOutgoingPage() }
        newSpacePage.isHidden = false
        editorOpen = true
        creatingSpace = false
        installEditorKeys()
        if Motion.crossFades(view) {
            pinPage(to: -pageWidth)
            fadeEditorSnapshot(at: pageWidth)
        } else {
            setPageOffset(-pageWidth, animated: true)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.editorGeneration.isCurrent(token), self.editorOpen else { return }
            self.newSpacePage.focusName()
        }
    }

    func showNewSpaceError(_ error: Error) {
        creatingSpace = false
        newSpacePage.setBusy(false)
        newSpacePage.showError(error)
    }

    func dismissNewSpace() {
        closeEditor(animated: true, restoreFocus: false)
    }

    private func commitNewSpace(_ draft: NewSpaceDraft) {
        guard editorOpen, !creatingSpace else { return }
        creatingSpace = true
        newSpacePage.setBusy(true)
        onCommitNewSpace?(draft)
    }

    private func cancelNewSpace() {
        guard editorOpen, !creatingSpace else { return }
        closeEditor(animated: true)
    }

    private func closeEditor(animated: Bool, restoreFocus: Bool = true) {
        guard editorOpen else { return }
        swipe.reset()
        swipeCaptured = false
        newSpacePage.closeSymbolPopover()
        view.window?.endEditing(for: nil)
        if restoreFocus {
            let previous = previousEditorResponder as? NSView
            let restored = previous.map {
                $0.window === view.window && view.window?.makeFirstResponder($0) == true
            } ?? false
            if !restored { commandTarget?.focusAddress() }
        }
        previousEditorResponder = nil
        removeEditorKeys()
        editorOpen = false
        creatingSpace = false
        let token = editorGeneration.next()
        let hide = { [weak self] in
            guard let self, self.editorGeneration.isCurrent(token), !self.editorOpen else { return }
            self.newSpacePage.isHidden = true
            self.newSpacePage.alphaValue = 1
        }
        if !animated || (!Motion.animates(view) && !Motion.crossFades(view)) {
            pinPage(to: 0)
            newSpacePage.isHidden = true
            newSpacePage.alphaValue = 1
            return
        }
        if Motion.crossFades(view) {
            captureOutgoingPage()
            pinPage(to: 0)
            fadeEditorSnapshot(at: 0, completion: hide)
            return
        }
        setPageOffset(0, animated: true, completion: hide)
    }

    private func fadeEditorSnapshot(at x: CGFloat, completion: (() -> Void)? = nil) {
        let token = spaceGeneration.next()
        guard let snapshot = outgoingPage else { completion?(); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        Motion.setFrame(snapshot, CGRect(x: x, y: snapshot.frame.origin.y, width: snapshot.frame.width, height: snapshot.frame.height))
        snapshot.setValue(0, forKeyPath: "transform.translation.x")
        CATransaction.commit()
        Motion.fade(snapshot, to: 0, duration: Motion.reduced) { [weak self] in
            guard let self, self.spaceGeneration.isCurrent(token) else { return }
            self.retireOutgoingPage(token: token)
            self.finishClosedEditor()
            completion?()
        }
    }

    private func installEditorKeys() {
        guard editorKeyMonitor == nil else { return }
        editorKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return event }
                return self.handleEditorKey(event)
            }
        }
    }

    private func removeEditorKeys() {
        if let editorKeyMonitor {
            NSEvent.removeMonitor(editorKeyMonitor)
            self.editorKeyMonitor = nil
        }
    }

    /// Return and Escape belong to the page while it is key. They are not button
    /// equivalents, so the address field keeps them the rest of the time.
    private func handleEditorKey(_ event: NSEvent) -> NSEvent? {
        guard editorOpen, event.window === view.window, editorKeyIsInPage(event) else { return event }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            return event
        }
        if let editor = event.window?.firstResponder as? NSTextView, editor.hasMarkedText() {
            return event
        }
        switch event.keyCode {
        case 36, 76:
            newSpacePage.submitFromKeyboard()
            return nil
        case 53:
            if newSpacePage.isSymbolPopoverShown {
                newSpacePage.closeSymbolPopover()
            } else {
                newSpacePage.cancelFromKeyboard()
            }
            return nil
        default:
            return event
        }
    }

    private func editorKeyIsInPage(_ event: NSEvent) -> Bool {
        guard let responder = event.window?.firstResponder else { return false }
        if let view = responder as? NSView, view == newSpacePage || view.isDescendant(of: newSpacePage) {
            return true
        }
        if let text = responder as? NSText, let field = text.delegate as? NSView {
            return field == newSpacePage || field.isDescendant(of: newSpacePage)
        }
        return false
    }

    /// Favicon for a row or essential. A shell-provided image wins. A recorded miss is the
    /// globe. An in-flight lookup leaves the slot empty so a letter never flashes.
    var onOverviewFaviconChange: (() -> Void)?
    /// Any favicon arrived or missed in this window's store; the start page redraws its tiles.
    var onStartPageFaviconChange: (() -> Void)?

    /// Start page tiles (Favorites, Suggestions, Reading List) use the window's store, so a
    /// private window never shares icons with normal ones. The lookup is the origin's
    /// `/favicon.ico` without cookies, as for sidebar rows of unloaded tabs.
    func startPageFavicon(for url: URL) -> NSImage? {
        let key = SidebarFaviconStore.key(for: url)
        guard !key.isEmpty, !didShutdown else { return nil }
        if let cached = faviconStore.image(for: key) { return cached }
        if !contentUpdatesSuspended { faviconStore.resolve(pageURL: url, webView: nil) }
        return nil
    }

    func overviewFavicon(for item: SidebarModel.Item) -> NSImage? { siteImage(for: item, resolve: false) }

    /// The window's cached icon for a page's site, without a lookup (the save prompt's header).
    func cachedFavicon(for url: URL) -> NSImage? {
        didShutdown ? nil : faviconStore.image(for: SidebarFaviconStore.key(for: url))
    }

    private func siteImage(for item: SidebarModel.Item, resolve: Bool = true) -> NSImage? {
        if item.isStartPage { return nil }
        if let provided = faviconForTab?(item.id) { return provided }
        let key = item.faviconKey
        if key.isEmpty { return SidebarSiteIcon.globe }
        if let cached = faviconStore.image(for: key) { return cached }
        if contentUpdatesSuspended {
            deferredFaviconKeys.insert(key)
            return faviconStore.isMissing(key) ? SidebarSiteIcon.globe : nil
        }
        if resolve, let url = URL(string: key) {
            let session = mediaForTab?(item.id)
            let webView = session?.webView
            let live = webView?.url.map { SidebarFaviconStore.key(for: $0) == key } == true &&
                session?.runtime?.isMainFrameProvisional != true ? webView : nil
            let document = session?.faviconDocumentGeneration
            faviconStore.resolve(pageURL: url, webView: live, document: document) { [weak session] in
                session?.faviconDocumentGeneration == document && session?.runtime?.isMainFrameProvisional != true
            }
        }
        return faviconStore.isMissing(key) ? SidebarSiteIcon.globe : nil
    }

    private func faviconDidChange(_ key: String) {
        guard !didShutdown else { return }
        // The start page is its own surface; sidebar motion must not hold its icons back.
        onStartPageFaviconChange?()
        if faviconStore.image(for: key) != nil {
            faviconRetriedDocuments[key] = nil
        } else if !contentUpdatesSuspended, let failed = faviconStore.failedLookup(for: key) {
            // Capture the failed identity before resolution changes store metadata.
            // Only another document at this origin can recover its own link icon.
            // One candidate at a time: a second lookup would cancel the first at this origin.
            // Its own miss notifies again and moves on to the next untried document.
            var retried = faviconRetriedDocuments[key] ?? []
            if let document = failed.document { retried.insert(document) }
            let candidate = (model.pinned + model.normal + model.essentials).first { item in
                guard item.faviconKey == key,
                      let document = mediaForTab?(item.id)?.faviconDocumentGeneration else { return false }
                return document != failed.document && !retried.contains(document)
            }
            if let candidate, let document = mediaForTab?(candidate.id)?.faviconDocumentGeneration {
                retried.insert(document)
                faviconRetriedDocuments[key] = retried
                _ = siteImage(for: candidate)
            } else {
                faviconRetriedDocuments[key] = retried
            }
        }
        refreshFavicons(matching: key, resolve: false)
    }

    private func refreshFavicons(matching key: String, resolve: Bool = true) {
        guard !key.isEmpty, !didShutdown else { return }
        guard !contentUpdatesSuspended else { deferredFaviconKeys.insert(key); return }
        refreshFavicons(matching: Set([key]), resolve: resolve)
    }

    private func refreshFavicons(matching keys: Set<String>, resolve: Bool = true) {
        guard isViewLoaded, !didShutdown, !keys.isEmpty else { return }
        onOverviewFaviconChange?()
        for item in model.pinned + model.normal where keys.contains(item.faviconKey) {
            rows[item.id]?.setSiteImage(siteImage(for: item, resolve: resolve), startPage: item.isStartPage)
        }
        for item in model.essentials where keys.contains(item.faviconKey) {
            essentials.updateFavicon(siteImage(for: item, resolve: resolve), for: item.id)
        }
    }

    /// The well is a highlight only. Its accepting band exists even while it is collapsed.
    private func setEssentialDropVisible(_ active: Bool) {
        let show = active && model.essentials.isEmpty && !model.isPrivate
        guard essentialDropVisible != show, let height = essentialDropHeight else { return }
        essentialDropVisible = show
        let token = essentialDropGeneration.next()
        let finishLayout = Motion.crossFades(body) ? Motion.captureLayout(of: body) : {}
        defer { finishLayout() }
        if show { essentialDrop.isHidden = false }
        let target: CGFloat = show ? essentialDrop.intrinsicContentSize.height : 0
        if Motion.animates(body) {
            Motion.animate(.chrome, in: body, changes: {
                Motion.setConstant(height, target, animated: true)
                self.body.layoutSubtreeIfNeeded()
            }, completion: { [weak self] in
                guard let self, self.essentialDropGeneration.isCurrent(token) else { return }
                self.essentialDrop.isHidden = !show
            })
            SidebarMotion.fade(essentialDrop, to: show ? 1 : 0, duration: Motion.crossFade)
        } else {
            Motion.setConstant(height, target)
            essentialDrop.isHidden = !show
            essentialDrop.alphaValue = show ? 1 : 0
            body.layoutSubtreeIfNeeded()
        }
    }

    /// Drag destinations receive periodic updates even when the pointer stays still.
    /// Scroll the clipped grid before resolving the drop's item in document coordinates.
    private func autoscrollEssentials(at point: NSPoint) {
        let clip = essentialsScroll.contentView
        let local = clip.convert(point, from: view)
        let visible = clip.bounds
        guard visible.contains(local) else { return }
        let edge = min(CGFloat(28), visible.height / 3)
        let topDistance = essentials.isFlipped ? local.y - visible.minY : visible.maxY - local.y
        let bottomDistance = essentials.isFlipped ? visible.maxY - local.y : local.y - visible.minY
        let direction: CGFloat = topDistance < edge ? -1 : (bottomDistance < edge ? 1 : 0)
        guard direction != 0 else { return }
        let delta = direction * (essentials.isFlipped ? 10 : -10)
        let maximum = max(0, essentials.bounds.height - visible.height)
        let y = min(maximum, max(0, visible.origin.y + delta))
        guard Motion.finite(visible.origin.x, y) else { return }
        clip.scroll(to: NSPoint(x: visible.origin.x, y: y))
        essentialsScroll.reflectScrolledClipView(clip)
    }

    /// The visible grid, or the region the open well will occupy at the top of the body.
    /// Neither the hidden header nor the well's animated height defines the empty target.
    private func favoriteDropBand() -> NSRect {
        if !essentialsScroll.isHidden, essentialsScroll.bounds.height > 2 {
            return essentialsScroll.convert(essentialsScroll.bounds, to: view)
        }
        let height = essentialDrop.intrinsicContentSize.height
        let band = NSRect(
            x: body.bounds.minX,
            y: body.isFlipped ? body.bounds.minY : body.bounds.maxY - height,
            width: body.bounds.width,
            height: height
        )
        return body.convert(band, to: view)
    }

    enum TabSection {
        case pinned
        case normal
        case essential
    }

    // MARK: Folders (mac-sidebar-folders)

    static let folderIndent: CGFloat = 14

    private func markDeparted(_ view: NSView, _ departed: Bool) {
        if let row = view as? TabRowView { row.departedStack = departed }
        if let group = view as? SplitRowView { for member in group.memberRows { member.departedStack = departed } }
    }

    /// The tab rows in the order they show: the outline's, with folded ones left out.
    private var visibleTabOrder: [UUID] {
        guard !model.folderLines.isEmpty else { return (model.pinned + model.normal).map(\.id) }
        return model.pinned.map(\.id) + model.folderLines.compactMap { line in
            if case let .tab(id, _) = line { return id }
            return nil
        }
    }

    /// Every row in the order it shows, folder headings included (F10).
    private var visibleRowOrder: [TabOutline.Ref] {
        guard !model.folderLines.isEmpty else { return (model.pinned + model.normal).map { .tab($0.id) } }
        return model.pinned.map { .tab($0.id) } + model.folderLines.map { line in
            switch line {
            case let .folder(folder, _, _): .folder(folder.id)
            case let .tab(id, _): .tab(id)
            }
        }
    }

    /// ↑ and ↓: the next row takes focus. A tab is selected as it takes focus; a heading
    /// selects nothing.
    private func moveFocus(from ref: TabOutline.Ref, by step: Int) {
        let order = visibleRowOrder
        guard let index = order.firstIndex(of: ref), order.indices.contains(index + step) else { return }
        focus(order[index + step])
    }

    private func focus(_ ref: TabOutline.Ref) {
        switch ref {
        case let .tab(id):
            guard let row = rows[id] else { return }
            view.window?.makeFirstResponder(row)
            row.onSelect?()
        case let .folder(id):
            guard let row = folderRows[id] else { return }
            view.window?.makeFirstResponder(row)
        }
    }

    /// ← on a tab: the nearest heading drawn above it takes focus.
    private func focusFolder(holding tab: UUID) {
        guard let parent = model.tabFolders[tab] else { return }
        if let shown = model.outline.path(to: parent).reversed().first(where: { drawnFolderIDs.contains($0.id) }) {
            focus(.folder(shown.id))
        }
    }

    /// ← folds an open folder, or goes to the folder above; → opens a folded one, or goes
    /// to its first row (F10).
    private func folderSideKey(_ id: UUID, left: Bool) {
        guard let folder = model.outline.folder(id) else { return }
        if left {
            if !folder.isFolded {
                _ = onFolderCommand?(.setFolded(id, true))
            } else if let above = model.outline.path(to: id).dropLast().last {
                focus(.folder(above.id))
            }
        } else if folder.isFolded {
            _ = onFolderCommand?(.setFolded(id, false))
        } else if let index = model.folderLines.firstIndex(where: { if case let .folder(line, _, _) = $0 { line.id == id } else { false } }),
                  model.folderLines.indices.contains(index + 1) {
            let depth = model.outline.depth(of: id) - 1
            switch model.folderLines[index + 1] {
            case let .folder(child, inner, _) where inner > depth: focus(.folder(child.id))
            case let .tab(child, inner) where inner > depth: focus(.tab(child))
            default: break
            }
        }
    }

    // MARK: Drag in the list (mac-sidebar-folders F9)

    /// A row's wash starts this far in, plus 14 pt a level: the mark and the levels the
    /// pointer picks line up with it.
    static let dropLevelInset = ChromeTokens.Arc.rowInset

    /// A tab or folder dragged over the list: moves the mark, and drops on `perform`. Only
    /// this session's own rows and folders move here.
    private func listDragOperation(_ item: TabOutline.Ref, at point: NSPoint, perform: Bool) -> Bool {
        let known: Bool
        var pinnedRow: UUID?
        switch item {
        case let .tab(id):
            if model.pinned.contains(where: { $0.id == id }) { pinnedRow = id }
            known = pinnedRow != nil || model.normal.contains { $0.id == id }
        case let .folder(id): known = model.outline.folder(id) != nil
        }
        let list = scroll.convert(scroll.bounds, to: view)
        guard known, list.contains(point) else {
            notePinsCrossing(false)
            showDrop(nil)
            return false
        }
        if !perform { autoscrollList(at: point) }
        if let handled = pinsDragOperation(item, pinnedRow: pinnedRow, at: point, perform: perform) { return handled }
        notePinsCrossing(false)
        let picked = pickedCarried(with: item)
        let drop = listDrop(item, with: Set(picked), at: point)
        guard perform else {
            showDrop(drop)
            return drop != nil
        }
        showDrop(nil)
        guard let drop else { return false }
        _ = onFolderCommand?(picked.count > 1 ? .movePicked(picked, to: drop.spot) : .move(item, to: drop.spot))
        return true
    }

    /// Across the line under the pinned rows (mac-session-pins D6, as Search does it): a tab
    /// let go above the line becomes a pinned row there and a pinned row moves among them; a
    /// pinned row let go under the line becomes a tab there. Nil for the list's own drags.
    private func pinsDragOperation(_ item: TabOutline.Ref, pinnedRow: UUID?, at point: NSPoint, perform: Bool) -> Bool? {
        guard !pinDivider.isHidden else { return nil }
        let line = pinDivider.convert(pinDivider.bounds, to: document)
        let local = document.convert(point, from: view)
        if local.y < line.midY {
            func refuse() -> Bool {
                notePinsCrossing(false)
                showDrop(nil)
                return false
            }
            // A folder stays among the tabs.
            guard case let .tab(id) = item else { return refuse() }
            let picked = pickedCarried(with: item)
            let carried = pinnedRow != nil || picked.isEmpty ? [id] : picked
            // Only tabs Pin Tab would pin: a web address, not private.
            guard pinnedRow != nil || carried.allSatisfy({ commandTarget?.onTabCommandState?($0)?.canPin == true }) else { return refuse() }
            let slot = pinnedSlot(at: local.y, excluding: Set(carried), line: line)
            if let pinnedRow, let index = model.pinned.firstIndex(where: { $0.id == pinnedRow }),
               slot.before == model.pinned.dropFirst(index + 1).first?.id {
                // Over its own place: nothing moves.
                return refuse()
            }
            notePinsCrossing(pinnedRow == nil)
            guard perform else {
                showDrop(nil)
                if let first = model.pinned.first.flatMap({ rows[$0.id] }) {
                    let frame = first.convert(first.bounds, to: document)
                    dropRowLeft = frame.minX
                    dropRowRight = frame.maxX
                }
                showDrop(TabOutline.Drop(spot: .top(last: false), mark: .gap(y: Double(slot.markY), depth: 0)))
                return true
            }
            showDrop(nil)
            _ = onFolderCommand?(.pinDropped(carried, before: slot.before))
            return true
        }
        guard let pinnedRow else { return nil }
        let drop: TabOutline.Drop?
        if model.normal.isEmpty, model.folderLines.isEmpty {
            // No tabs under the line yet: the row becomes the first, its mark under the line.
            drop = TabOutline.Drop(spot: .top(last: false), mark: .gap(y: Double(line.maxY + ChromeTokens.Arc.rowGap / 2), depth: 0))
        } else {
            drop = listDrop(item, at: point, entering: true)
        }
        notePinsCrossing(drop != nil)
        guard perform else {
            showDrop(drop)
            return drop != nil
        }
        showDrop(nil)
        guard let drop else { return false }
        _ = onFolderCommand?(.unpinDropped(pinnedRow, to: drop.spot))
        return true
    }

    /// One tick as a drop across the line first becomes possible, as Search's does.
    private func notePinsCrossing(_ crosses: Bool) {
        if crosses, !pinsCrossing { TrackpadFeedback.play(.threshold) }
        pinsCrossing = crosses
    }

    /// Where rows let go at `y` (the list's coordinates) land among the pinned rows: before the
    /// first one whose middle is below `y`, or last; and where the mark between rows sits.
    private func pinnedSlot(at y: CGFloat, excluding carried: Set<UUID>, line: NSRect) -> (before: UUID?, markY: CGFloat) {
        var previous: CGFloat?
        for item in model.pinned where !carried.contains(item.id) {
            guard let row = rows[item.id] else { continue }
            let frame = row.convert(row.bounds, to: document)
            if y < frame.midY { return (item.id, previous.map { ($0 + frame.minY) / 2 } ?? frame.minY - ChromeTokens.Arc.rowGap / 2) }
            previous = frame.maxY
        }
        return (nil, previous.map { ($0 + line.minY) / 2 } ?? line.minY)
    }

    /// The picked tabs a drag carries, in their order: all of them when the dragged row is
    /// one of several picked (slice 4), else none. Only the list's own rows on screen.
    private func pickedCarried(with item: TabOutline.Ref) -> [UUID] {
        guard case let .tab(id) = item, selectedTabIDs.count > 1, selectedTabIDs.contains(id) else { return [] }
        let listed = Set(model.normal.map(\.id))
        return visibleTabOrder.filter { selectedTabIDs.contains($0) && listed.contains($0) }
    }

    /// Where `item` lands with the pointer at `point` (in the sidebar's view), from the
    /// rows as they are drawn.
    private func listDrop(_ item: TabOutline.Ref, with others: Set<UUID> = [], at point: NSPoint, entering: Bool = false) -> TabOutline.Drop? {
        let flat = model.folderLines.isEmpty
        let lines: [TabOutline.Line] = flat ? model.normal.map { .tab($0.id, depth: 0) } : model.folderLines
        let outline = flat ? TabOutline(nodes: model.normal.map { .tab($0.id) }) : model.outline
        var drawn: [TabOutline.DrawnLine] = []
        for line in lines {
            let row: TabRowView?
            switch line {
            case let .folder(folder, _, _): row = folderRows[folder.id]
            case let .tab(id, _): row = rows[id]
            }
            guard let row, row.superview != nil, !row.isHiddenOrHasHiddenAncestor else { continue }
            let frame = row.convert(row.bounds, to: document)
            if drawn.isEmpty {
                dropRowLeft = frame.minX
                dropRowRight = frame.maxX
            }
            drawn.append(.init(line: line, minY: Double(frame.minY), maxY: Double(frame.maxY)))
        }
        let local = document.convert(point, from: view)
        let level = Int(((local.x - dropRowLeft - Self.dropLevelInset) / Self.folderIndent).rounded(.down))
        return outline.drop(carrying: item, with: others, y: Double(local.y), level: max(0, level), lines: drawn, groups: model.splits,
                            entering: entering)
    }

    /// The mark between rows, or the lit heading; a folded heading held for 0.7 s opens.
    private func showDrop(_ drop: TabOutline.Drop?) {
        if let drop, case let .gap(y, depth) = drop.mark {
            // Inside the rows' wash at that level, as Search's mark sits inside its row.
            let left = dropRowLeft + Self.dropLevelInset + CGFloat(depth) * Self.folderIndent + 4
            dropMark.frame = NSRect(x: left, y: CGFloat(y) - 1, width: max(0, dropRowRight - Self.dropLevelInset - 4 - left), height: 2)
            dropMark.color = surfaceColor(for: model)
            dropMark.isHidden = false
        } else {
            dropMark.isHidden = true
        }
        var lit: UUID?
        if let drop, case let .heading(id) = drop.mark { lit = id }
        if dropLit != lit {
            let tint = surfaceColor(for: model)
            if let dropLit { folderRows[dropLit]?.setDropTarget(false, tint: tint) }
            if let lit { folderRows[lit]?.setDropTarget(true, tint: tint) }
            dropLit = lit
        }
        guard let lit, model.outline.folder(lit)?.isFolded == true else {
            springTimer?.invalidate()
            springTimer = nil
            springFolder = nil
            return
        }
        guard springFolder != lit else { return }
        springTimer?.invalidate()
        springFolder = lit
        // In the common modes: a drag runs the loop in event-tracking mode.
        let timer = Timer(timeInterval: 0.7, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.springOpen(lit) }
        }
        RunLoop.main.add(timer, forMode: .common)
        springTimer = timer
    }

    private func springOpen(_ id: UUID) {
        springTimer = nil
        guard springFolder == id, !didShutdown else { return }
        springFolder = nil
        _ = onFolderCommand?(.setFolded(id, false))
        // Rows wait while a drag is on; the opened folder's rows show now.
        guard tabDragActive, let deferred = deferredModel else { return }
        deferredModel = nil
        tabDragActive = false
        apply(deferred)
        tabDragActive = true
    }

    /// Within 24 pt of the list's top or bottom edge, the list scrolls.
    private func autoscrollList(at point: NSPoint) {
        let clip = scroll.contentView
        let local = clip.convert(point, from: view)
        let edge: CGFloat = 24
        var delta: CGFloat = 0
        if local.y < clip.bounds.minY + edge { delta = -8 }
        if local.y > clip.bounds.maxY - edge { delta = 8 }
        let room = max(0, document.frame.height - clip.bounds.height)
        let y = min(max(clip.bounds.minY + delta, 0), room)
        guard delta != 0, abs(y - clip.bounds.minY) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    private final class FolderMenuCommand: NSObject {
        let command: FolderCommand
        init(_ command: FolderCommand) { self.command = command }
    }

    private func folderItem(_ title: String, _ command: FolderCommand, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(folderMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = FolderMenuCommand(command)
        item.isEnabled = enabled && commandTarget?.canInteract?() != false
        return item
    }

    @objc private func folderMenuAction(_ sender: NSMenuItem) {
        guard let command = (sender.representedObject as? FolderMenuCommand)?.command else { return }
        runFolderCommand(command)
    }

    /// Runs a folder command; a folder it makes is renamed in place.
    func runFolderCommand(_ command: FolderCommand) {
        guard let made = onFolderCommand?(command) else { return }
        renamingFolder = made.id
        beginRenamingIfNeeded()
    }

    private func beginRenamingIfNeeded() {
        guard let id = renamingFolder, let row = folderRows[id], row.window != nil else { return }
        renamingFolder = nil
        beginRename(id, row: row)
    }

    private func beginRename(_ id: UUID, row: TabRowView) {
        row.beginRename { [weak self] title in
            guard let self, let title, self.model.folderPaths.contains(where: { $0.id == id }) else { return }
            _ = self.onFolderCommand?(.rename(id, title))
        }
    }

    private func toggleFolder(_ id: UUID) {
        guard let folder = model.folderLines.lazy.compactMap({ line -> TabFolder? in
            if case let .folder(folder, _, _) = line, folder.id == id { return folder }
            return nil
        }).first else { return }
        _ = onFolderCommand?(.setFolded(id, !folder.isFolded))
    }

    private func folderMenu(_ id: UUID) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let path = model.folderPaths.first { $0.id == id }
        let rename = NSMenuItem(title: "Rename Folder", action: #selector(renameFolderFromMenu(_:)), keyEquivalent: "")
        rename.target = self
        rename.representedObject = id
        rename.isEnabled = commandTarget?.canInteract?() != false
        menu.addItem(rename)
        menu.addItem(folderItem("New Folder Inside", .newFolder(holding: [], inside: id),
                                enabled: (path?.depth ?? TabOutline.maxDepth) < TabOutline.maxDepth && canMakeFolder))
        menu.addItem(.separator())
        menu.addItem(folderItem("Delete Folder", .delete(id, closingTabs: false)))
        if let count = path?.tabCount, count > 0 {
            menu.addItem(folderItem(count == 1 ? "Delete Folder and Close Its Tab" : "Delete Folder and Close \(count) Tabs",
                                    .delete(id, closingTabs: true)))
        }
        return menu
    }

    @objc private func renameFolderFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let row = folderRows[id] else { return }
        beginRename(id, row: row)
    }

    /// Whether one more folder fits (no private window, under the count).
    var canMakeFolder: Bool { !model.isPrivate && model.folderPaths.count < TabOutline.maxFolders }

    /// New Folder, empty at the end of the session's tabs, named in place.
    func newFolder() {
        guard canMakeFolder else { return }
        runFolderCommand(.newFolder(holding: [], inside: nil))
    }

    func menu(for item: SidebarModel.Item, section: TabSection) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let state = commandTarget?.onTabCommandState?(item.id)
        if section != .essential { add(menu, .reload, "Reload Tab", true, item.id) }
        if section != .essential { add(menu, .duplicate, "Duplicate Tab", true, item.id) }
        if section != .essential { add(menu, .copyLink, "Copy Link", true, item.id) }
        if section != .essential, let submenu = commandTarget?.onMoveToSpaceMenu?(item.id) {
            let move = NSMenuItem(title: "Move to Session", action: nil, keyEquivalent: "")
            move.submenu = submenu
            move.isEnabled = state != nil && commandTarget?.canInteract?() != false
            menu.addItem(move)
        }
        if section == .normal, !model.isPrivate, onFolderCommand != nil {
            // Folders hold tabs, never pinned rows: a pick across the line folds only its tabs.
            let ids = selectedTabIDs.contains(item.id) && selectedTabIDs.count > 1
                ? model.normal.map(\.id).filter { selectedTabIDs.contains($0) } : [item.id]
            let current = model.tabFolders[item.id]
            // A new folder takes the tab's place: not inside a folder already three deep.
            let currentDepth = current.flatMap { id in model.folderPaths.first { $0.id == id }?.depth } ?? 0
            menu.addItem(folderItem(ids.count > 1 ? "New Folder with \(ids.count) Tabs" : "New Folder with This Tab",
                                    .newFolder(holding: ids, inside: nil),
                                    enabled: currentDepth < TabOutline.maxDepth && canMakeFolder))
            let targets = model.folderPaths.filter { $0.id != current }
            if !targets.isEmpty {
                let into = NSMenuItem(title: "Move to Folder", action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                for target in targets { submenu.addItem(folderItem(target.path, .moveTabs(ids, into: target.id))) }
                into.submenu = submenu
                into.isEnabled = commandTarget?.canInteract?() != false
                menu.addItem(into)
            }
            let inFolders = ids.filter { model.tabFolders[$0] != nil }
            if !inFolders.isEmpty { menu.addItem(folderItem("Remove from Folder", .removeFromFolder(inFolders))) }
        }
        menu.addItem(.separator())
        switch section {
        case .normal:
            add(menu, .pin, TabCommandTitle.pin, item.canPin, item.id)
            add(menu, .addEssential, TabCommandTitle.addEssential, item.canAddEssential, item.id)
        case .pinned:
            add(menu, .unpin, TabCommandTitle.unpin, true, item.id)
            add(menu, .addEssential, TabCommandTitle.addEssential, item.canAddEssential, item.id)
            add(menu, .reset, TabCommandTitle.reset, item.offersPinReset, item.id)
            add(menu, .replace, TabCommandTitle.replace, item.canReplacePinned, item.id)
        case .essential:
            add(menu, .unpin, TabCommandTitle.unpin, true, item.id)
            add(menu, .reset, TabCommandTitle.reset, item.offersPinReset, item.id)
            add(menu, .replace, TabCommandTitle.replace, item.canReplacePinned, item.id)
        }
        if section == .essential {
            add(menu, .copyLink, "Copy Address", true, item.id)
            add(menu, .close, "Close", true, item.id)
        }
        if section == .normal {
            // Pinned rows stay out of splits (mac-session-pins D2).
            let ids = selectedTabIDs.contains(item.id) && selectedTabIDs.count > 1
                ? model.normal.map(\.id).filter { selectedTabIDs.contains($0) } : [item.id]
            let split = NSMenuItem(title: "Split", action: nil, keyEquivalent: "")
            split.submenu = splitMenu(for: item, selected: ids)
            split.isEnabled = !model.isPrivate && commandTarget?.canInteract?() != false
            menu.addItem(split)
        }
        addSleepItems(to: menu, for: item, section: section, state: state)
        if section != .essential {
            menu.addItem(.separator())
            let ids = selectedTabIDs.contains(item.id) && selectedTabIDs.count > 1
                ? (model.pinned + model.normal).map(\.id).filter { selectedTabIDs.contains($0) } : [item.id]
            add(menu, .close, ids.count > 1 ? "Close \(ids.count) Tabs" : "Close Tab", true, item.id)
            menu.items.last?.representedObject = ids
            add(menu, .closeOthers, "Close Other Tabs", true, item.id)
            add(menu, .closeBelow, "Close Tabs Below", true, item.id)
        }
        return menu
    }

    /// Sleep Tab, or Sleep N Tabs for picked ones, and Never Sleep This Site (mac-tab-sleep
    /// D2, D7). A tab on screen can't sleep.
    private func addSleepItems(to menu: NSMenu, for item: SidebarModel.Item, section: TabSection, state: TabCommandState?) {
        // A private tab doesn't sleep, and its site isn't written to the app's list.
        guard !model.isPrivate else { return }
        menu.addItem(.separator())
        let picked = section != .essential && selectedTabIDs.contains(item.id) && selectedTabIDs.count > 1
            ? (model.pinned + model.normal).map(\.id).filter { selectedTabIDs.contains($0) } : [item.id]
        let sleepers = picked.filter { commandTarget?.onTabCommandState?($0)?.canSleep == true }
        add(menu, .sleep, sleepers.count > 1 ? "Sleep \(sleepers.count) Tabs" : "Sleep Tab", !sleepers.isEmpty, sleepers.first ?? item.id)
        if picked.count > 1, let last = menu.items.last {
            last.representedObject = sleepers
            last.isEnabled = !sleepers.isEmpty && commandTarget?.canInteract?() != false
        }
        add(menu, .neverSleepSite, "Never Sleep This Site", true, item.id)
        menu.items.last?.state = state?.siteNeverSleeps == true ? .on : .off
    }

    private func splitMenu(for clicked: SidebarModel.Item, selected ids: [UUID]) -> NSMenu {
        let menu = NSMenu()
        // Pinned rows stay out of splits (mac-session-pins D2).
        let rows = model.normal
        let splits = commandTarget?.tabMenuSplits ?? []
        func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let child = NSMenu()
            item.submenu = child
            parent.addItem(item)
            return child
        }
        func action(_ title: String, _ command: SplitTabMenuCommand, in parent: NSMenu, key: String = "", image: NSImage? = nil, checked: Bool = false) {
            let item = NSMenuItem(title: title, action: #selector(BrowserWindowController.performSplitTabMenuCommand(_:)), keyEquivalent: key)
            item.target = commandTarget
            item.representedObject = command
            if !key.isEmpty { item.keyEquivalentModifierMask = [.control, .command] }
            item.image = image
            item.state = checked ? .on : .off
            item.isEnabled = commandTarget?.validateMenuItem(item) == true
            parent.addItem(item)
        }
        func layouts(in parent: NSMenu, count: Int, current: Session2Split? = nil) {
            let options: [(String, Session2Split.Layout, String)] = [("Side by Side", .sideBySide, "v"), ("Stacked", .stacked, "h"), ("Grid", .grid, "g")]
            for (title, layout, key) in options where layout != .grid || count >= 3 {
                let command: SplitTabMenuCommand = current.map { .layout($0.id, layout) } ?? .create(ids, layout)
                action(title, command, in: parent, key: key, checked: current?.layout == layout)
            }
        }
        if let split = splits.first(where: { $0.tabIDs.contains(clicked.id) }) {
            layouts(in: submenu("Layout", in: menu), count: split.tabIDs.count, current: split)
            let swaps = submenu("Swap With", in: menu)
            for id in split.tabIDs where id != clicked.id {
                guard let row = rows.first(where: { $0.id == id }) else { continue }
                action(row.title, .swap(clicked.id, id, split.id), in: swaps, image: siteImage(for: row))
            }
            action("Remove from Split", .remove(clicked.id, split.id), in: menu)
            action("Unsplit", .unsplit(split.id), in: menu, key: "u")
        } else {
            if ids.count > 4 {
                let limit = NSMenuItem(title: "A split holds up to four tabs", action: nil, keyEquivalent: "")
                limit.isEnabled = false
                menu.addItem(limit)
            } else if ids.count >= 2 {
                layouts(in: menu, count: ids.count)
            } else {
                let pairs = submenu("Split With", in: menu)
                for row in rows where row.id != clicked.id && !splits.contains(where: { $0.tabIDs.contains(row.id) }) {
                    action(row.title, .create([clicked.id, row.id], .sideBySide), in: pairs, image: siteImage(for: row))
                }
            }
            let available = splits.filter { $0.tabIDs.count < SessionSnapshot2.maximumSplitTabCount }
            if splits.count > 1, !available.isEmpty {
                let additions = submenu("Add to Split", in: menu)
                for split in available {
                    let title = split.tabIDs.compactMap { id in rows.first { $0.id == id }?.title }.joined(separator: " / ")
                    action(title, .add(clicked.id, split.id), in: additions)
                }
            } else if let split = available.first {
                action("Add to Split", .add(clicked.id, split.id), in: menu)
            }
        }
        return menu
    }

    private func add(_ menu: NSMenu, _ command: TabCommand, _ title: String, _ enabled: Bool, _ id: UUID) {
        let item = NSMenuItem(
            title: title,
            action: #selector(BrowserWindowController.performTabCommand(_:)),
            keyEquivalent: ""
        )
        item.identifier = NSUserInterfaceItemIdentifier(command.rawValue)
        item.setAccessibilityIdentifier(command.rawValue)
        item.setAccessibilityLabel(title)
        item.target = commandTarget
        item.representedObject = id
        item.isEnabled = enabled && commandTarget?.onTabCommandState?(id)?.allows(command) == true && commandTarget != nil && commandTarget?.canInteract?() != false
        menu.addItem(item)
    }
}

/// Transparent drop surface over the window's shared sidebar ground.
@MainActor
final class SidebarBackdrop: NSView {
    var favoriteBand: (() -> NSRect)?
    var onFavorite: ((URL) -> Void)?
    var onURL: ((URL) -> Void)?
    /// True while a favorite drag is over the sidebar. The contents show a drop well.
    var onFavoriteDrag: ((Bool) -> Void)?
    /// Private windows have no essentials grid, so a favorite drop is refused in every phase.
    var acceptsFavorites = true
    // Opening the well moves the header. Keep its entry target valid until this drag ends.
    private var favoriteEntryBandInWindow: NSRect?

    var tabOperation: ((UUID, NSPoint, Bool) -> Bool)?
    /// A folder dragged by its heading (mac-sidebar-folders F9).
    var folderOperation: ((UUID, NSPoint, Bool) -> Bool)?
    /// The drag left, ended or dropped: the list's mark goes.
    var onDragFinished: (() -> Void)?
    /// A drag entered (true) or left (false) the sidebar. The window settles a fold
    /// and holds the sidebar shown until the drag exits, drops or is cancelled.
    var onDropPresence: ((Bool) -> Void)?
    private var dropPresent = false

    private func setDropPresent(_ present: Bool) {
        guard dropPresent != present else { return }
        dropPresent = present
        onDropPresence?(present)
    }

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        // First, so the entry band below is measured in settled geometry.
        setDropPresent(true)
        favoriteEntryBandInWindow = favoriteBand.map { convert($0(), to: nil) }
        noteFavoriteDrag(sender, active: true)
        return operation(for: sender)
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        operation(for: sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        favoriteEntryBandInWindow = nil
        onFavoriteDrag?(false)
        onDragFinished?()
        setDropPresent(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        favoriteEntryBandInWindow = nil
        onFavoriteDrag?(false)
        onDragFinished?()
        setDropPresent(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer {
            favoriteEntryBandInWindow = nil
            onFavoriteDrag?(false)
            onDragFinished?()
            setDropPresent(false)
        }
        if let raw = sender.draggingPasteboard.string(forType: TabDrag.pasteboardType), let id = UUID(uuidString: raw) {
            return tabOperation?(id, convert(sender.draggingLocation, from: nil), true) == true
        }
        if let raw = sender.draggingPasteboard.string(forType: FolderDrag.pasteboardType), let id = UUID(uuidString: raw) {
            return folderOperation?(id, convert(sender.draggingLocation, from: nil), true) == true
        }
        if sender.draggingPasteboard.types?.contains(FavoriteDrag.pasteboardType) != true {
            return acceptURLDrop(from: sender.draggingPasteboard)
        }
        guard favoriteOperation(for: sender) == .copy,
              let url = FavoriteDrag.url(from: sender.draggingPasteboard) else { return false }
        onFavorite?(url)
        return true
    }

    private func noteFavoriteDrag(_ sender: any NSDraggingInfo, active: Bool) {
        let favorite = sender.draggingPasteboard.types?.contains(FavoriteDrag.pasteboardType) == true
        onFavoriteDrag?(favorite && active)
    }

    /// A point inside the drop band, in window coordinates. Nil when the band has no area.
    func favoriteDropLocationInWindow() -> NSPoint? {
        guard let band = favoriteBand?(), band.width > 1, band.height > 1 else { return nil }
        return convert(NSPoint(x: band.midX, y: band.midY), to: nil)
    }

    @discardableResult
    func acceptURLDrop(from pasteboard: NSPasteboard) -> Bool {
        guard let url = BrowserDrop.webURL(from: pasteboard), let onURL else { return false }
        onURL(url)
        return true
    }

    private func operation(for sender: any NSDraggingInfo) -> NSDragOperation {
        if let raw = sender.draggingPasteboard.string(forType: TabDrag.pasteboardType), let id = UUID(uuidString: raw) {
            return tabOperation?(id, convert(sender.draggingLocation, from: nil), false) == true ? .move : []
        }
        if let raw = sender.draggingPasteboard.string(forType: FolderDrag.pasteboardType), let id = UUID(uuidString: raw) {
            return folderOperation?(id, convert(sender.draggingLocation, from: nil), false) == true ? .move : []
        }
        if sender.draggingPasteboard.types?.contains(FavoriteDrag.pasteboardType) == true {
            return favoriteOperation(for: sender)
        }
        return onURL != nil && BrowserDrop.webURL(from: sender.draggingPasteboard) != nil ? .copy : []
    }

    private func favoriteOperation(for sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsFavorites, accepts(sender) else { return [] }
        return .copy
    }

    private func accepts(_ sender: any NSDraggingInfo) -> Bool {
        guard FavoriteDrag.url(from: sender.draggingPasteboard) != nil else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        return favoriteBand?().contains(point) == true ||
            favoriteEntryBandInWindow?.contains(sender.draggingLocation) == true
    }
}

/// The 2 pt capsule between rows where a drag would drop, in the session's colour
/// (mac-sidebar-folders F9, after Search's folder mark).
final class SidebarDropMark: NSView {
    var color: NSColor = .controlAccentColor { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        layer?.cornerRadius = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.cgColor
        }
    }
}

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }

    /// The pointer over the rows, in window coordinates, and nil when it leaves them; set
    /// only where something follows the pointer.
    var onPointer: ((NSPoint?) -> Void)? { didSet { updateTrackingAreas() } }
    private var tracking: NSTrackingArea?
    private var keyObserver: NSObjectProtocol?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        guard onPointer != nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        guard let window else {
            onPointer?(nil)
            return
        }
        // Its exit won't come while the window isn't key: the hover ends with key status.
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onPointer?(nil) }
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        onPointer?(nil)
    }

    override func mouseEntered(with event: NSEvent) { onPointer?(event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { onPointer?(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { onPointer?(nil) }
}

/// Full-width split members grouped by a continuous two-point space accent.
private final class SplitRowView: NSView {
    private var members: [TabRowView] = []
    var accent: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    private var heightLock: NSLayoutConstraint?
    private var presenceTicket = 0
    private var presenceTarget: Bool?
    private var presenceCompletions: [() -> Void] = []

    var memberRows: [TabRowView] { members }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(members.count) * ChromeTokens.Arc.rowHeight + CGFloat(max(0, members.count - 1)) * ChromeTokens.Arc.rowGap)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SplitRowView is created in code")
    }

    func shows(_ rows: [TabRowView]) -> Bool {
        members.count == rows.count && zip(members, rows).allSatisfy { $0 === $1 }
    }

    func install(_ rows: [TabRowView]) {
        for child in subviews {
            child.removeFromSuperview()
        }
        members = rows
        for row in rows {
            if let stack = row.superview as? NSStackView {
                stack.removeArrangedSubview(row)
            }
            row.removeFromSuperview()
            row.releaseStackHeight()
            row.alphaValue = 1
            addSubview(row)
        }
        invalidateIntrinsicContentSize()
        if let heightLock, heightLock.constant > 0 { installHeightLock(intrinsicContentSize.height) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        for (index, row) in members.enumerated() {
            let y = bounds.height - ChromeTokens.Arc.rowHeight - CGFloat(index) * (ChromeTokens.Arc.rowHeight + ChromeTokens.Arc.rowGap)
            Motion.setFrame(row, NSRect(x: 0, y: y, width: bounds.width, height: ChromeTokens.Arc.rowHeight))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: ChromeTokens.Arc.rowInset, y: 1, width: 2, height: max(0, bounds.height - 2)), xRadius: 1, yRadius: 1).fill()
    }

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

    func adoptStackHeight(_ constant: CGFloat) {
        guard heightLock != nil else { return }
        installHeightLock(constant)
    }

    /// Moves the stack's gap into (or, with a negative delta, out of) this group's height lock.
    func growStackHeight(by delta: CGFloat) {
        let height = heightLock?.isActive == true ? heightLock?.constant ?? intrinsicContentSize.height : intrinsicContentSize.height
        installHeightLock(max(0, height + delta))
    }

    func animateStackPresence(showing: Bool, completion: (() -> Void)? = nil) {
        let target: CGFloat = showing ? intrinsicContentSize.height : 0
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
        installHeightLock(heightLock?.constant ?? (showing ? 0 : intrinsicContentSize.height))
        let finish = Motion.completion(after: Motion.crossFades(self) ? Motion.reduced : Motion.chrome.appKitDuration, token: ticket,
            isCurrent: { [weak self] ticket in self?.presenceTicket == ticket }, run: { [weak self] in
            guard let self, self.presenceTicket == ticket else { return }
            if Motion.crossFades(self), let parent = self.superview?.superview { Motion.crossFadeContents(of: parent, duration: Motion.reduced) }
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
        if !Motion.animates(self) && !Motion.crossFades(self) {
            Motion.setConstant(heightLock, target)
            alphaValue = alpha
            finish()
            return
        }
        if Motion.crossFades(self) {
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

/// The line between a session's pinned rows and its other tabs: a hairline inset to the
/// rows' marks, as Arc draws it.
private final class PinnedDividerView: NSView {
    private let line = CALayer()
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 9) }

    private var clear: NSButton?
    /// Clear at the line's end: the line stops short of it while it shows.
    var clearShown = false {
        didSet { if clearShown != oldValue { layoutLine(animated: true) } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(line)
        identifier = NSUserInterfaceItemIdentifier("pins.line")
        setAccessibilityElement(false)
        setContentHuggingPriority(.required, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }

    func installClear(_ button: NSButton) {
        clear = button
        addSubview(button)
    }

    override func layout() {
        super.layout()
        if let clear {
            // Taller than the line's band: it reaches into the row gaps above and below.
            let size = clear.fittingSize
            let height = max(size.height, 16)
            Motion.setFrame(clear, NSRect(x: bounds.width - ChromeTokens.Arc.rowIconX - size.width, y: (bounds.height - height) / 2, width: size.width, height: height))
        }
        layoutLine(animated: false)
    }

    private func layoutLine(animated: Bool) {
        CATransaction.begin()
        if animated, Motion.animates(self) {
            CATransaction.setAnimationDuration(Motion.feedback)
        } else {
            CATransaction.setDisableActions(true)
        }
        let inset = ChromeTokens.Arc.rowIconX
        var end = bounds.width - inset
        if clearShown, let clear, clear.frame.width > 0 { end = min(end, clear.frame.minX - 6) }
        line.frame = NSRect(x: inset, y: (bounds.height - 1) / 2, width: max(0, end - inset), height: 1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            line.backgroundColor = ChromeTokens.Arc.hairline.color(dark: SidebarAppearance.isDark).cgColor
        }
        CATransaction.commit()
    }

    /// The band is 9 tall; Clear's own frame answers clicks in the gaps around it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let clear, !clear.isHidden, clear.alphaValue > 0 {
            let local = convert(point, from: superview)
            if clear.frame.contains(local) { return clear }
        }
        return super.hitTest(point)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }
}

// MARK: Reveal the current row (`mac-tab-selection` D2)

extension SidebarViewController {
    /// The current row changed, or the session did: bring it into view once the rows are laid
    /// out. A session switch or a first appearance jumps; a change within a session animates.
    private func noteCurrentForReveal() {
        let current = model.closableID
        guard current != revealedCurrent || model.spaceKey != revealedSpace else { return }
        let sameSpace = revealedSpace != nil && revealedSpace == model.spaceKey
        revealedCurrent = current
        revealedSpace = model.spaceKey
        requestReveal(animated: sameSpace)
    }

    /// Brings the current row (or pinned tile) into view now or, while the person scrolls, drags
    /// or renames, as soon as they stop.
    func requestReveal(animated: Bool) {
        revealPending = animated && (revealPending ?? true)
        revealRetries = 0
        scheduleReveal(after: 0)
    }

    private func scheduleReveal(after delay: TimeInterval) {
        guard !revealScheduled else { return }
        revealScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.revealScheduled = false
            self.runPendingReveal()
        }
    }

    /// The person's own scrolling, a drag, a fold or an edit holds a reveal until it ends.
    private var revealHeld: Bool {
        if tabDragActive || editorOpen || contentUpdatesSuspended || scroll.personIsScrolling { return true }
        guard let text = view.window?.firstResponder as? NSTextView else { return false }
        return text.isDescendant(of: view)
    }

    /// The sidebar shows again (from hidden or a peek): the current row comes into view at once.
    func revealOnShow() {
        revealPending = false
        revealRetries = 0
        scheduleReveal(after: 0)
    }

    private func runPendingReveal() {
        guard let animated = revealPending, !didShutdown else { return }
        // Off screen (a hidden sidebar): the request waits for `revealOnShow` or the next appearance.
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
        if revealHeld { scheduleReveal(after: 0.3); return }
        guard let id = model.closableID else { finishReveal(); return }
        if model.essentials.contains(where: { $0.id == id }) {
            finishReveal()
            revealTile(id)
            return
        }
        guard let row = rows[id], row.window != nil, !row.isHiddenOrHasHiddenAncestor else { finishReveal(); return }
        view.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        var target = row.convert(row.bounds, to: document)
        // A row still growing in reveals at its full height.
        if target.height < ChromeTokens.Arc.rowHeight - 0.5 {
            target.size.height = ChromeTokens.Arc.rowHeight
            if revealRetries < 3 { revealRetries += 1; scheduleReveal(after: 0.32); return }
        }
        let margin = revealMargin ?? SidebarReveal.margin
        guard let y = SidebarReveal.origin(row: target, visible: clip.bounds, content: document.frame.height, margin: margin) else {
            finishReveal()
            return
        }
        finishReveal()
        let far = abs(y - clip.bounds.minY) > clip.bounds.height * 2
        let destination = NSPoint(x: clip.bounds.minX, y: y)
        if animated, !far, Motion.animates(view) {
            glide(clip, to: destination)
        } else {
            if animated, Motion.crossFades(view), !view.isHiddenOrHasHiddenAncestor {
                Motion.crossFadeContents(of: scroll, duration: Motion.reduced)
            }
            clip.scroll(to: destination)
            scroll.reflectScrolledClipView(clip)
        }
    }

    /// Scrolls the list over 0.30 s on Rain's curve, a frame at a time, so the person's own
    /// scroll stops it where it is.
    private func glide(_ clip: NSClipView, to destination: NSPoint) {
        revealGlide?.invalidate()
        let start = clip.bounds.origin
        let began = CACurrentMediaTime()
        let duration = 0.30
        scroll.onPersonScrolled = { [weak self] in
            self?.revealGlide?.invalidate()
            self?.revealGlide = nil
            self?.scroll.onPersonScrolled = nil
        }
        let link = view.displayLink(target: RevealGlideStep { [weak self, weak clip] in
            guard let self, let clip else { return false }
            let t = min(1, (CACurrentMediaTime() - began) / duration)
            let eased = CGFloat(Motion.curve.value(at: Float(t)))
            clip.scroll(to: NSPoint(x: destination.x, y: start.y + (destination.y - start.y) * eased))
            self.scroll.reflectScrolledClipView(clip)
            if t >= 1 {
                self.revealGlide = nil
                self.scroll.onPersonScrolled = nil
                return false
            }
            return true
        }, selector: #selector(RevealGlideStep.step(_:)))
        link.add(to: .main, forMode: .common)
        revealGlide = link
        // A display that draws no frames (a covered window, a sleeping screen) never steps the
        // glide: it lands anyway once its time is up.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.12) { [weak self, weak clip, weak link] in
            guard let self, let link, self.revealGlide === link, let clip else { return }
            link.invalidate()
            self.revealGlide = nil
            self.scroll.onPersonScrolled = nil
            clip.scroll(to: destination)
            self.scroll.reflectScrolledClipView(clip)
        }
    }

    private func finishReveal() {
        revealPending = nil
        revealMargin = nil
        revealRetries = 0
    }

    /// A current pinned tile: the list stays; the tile grid scrolls the tile into view.
    private func revealTile(_ id: UUID) {
        func find(_ root: NSView) -> NSView? {
            if root.identifier?.rawValue == "essential.\(id.uuidString)" { return root }
            return root.subviews.lazy.compactMap { find($0) }.first
        }
        guard var tile = find(essentials) else { return }
        while let parent = tile.superview, parent !== essentials { tile = parent }
        guard tile.superview === essentials else { return }
        essentials.scrollToVisible(tile.frame)
    }

    #if DEBUG
    /// The list's visible rect in its document, and a row's rect there (tests).
    var tabListVisibleRect: NSRect { scroll.contentView.bounds }
    func tabRowRect(_ id: UUID) -> NSRect? { rows[id].map { $0.convert($0.bounds, to: document) } }
    var revealIsPending: Bool { revealPending != nil }
    var revealIsGliding: Bool { revealGlide != nil }
    var tabListScrollForTesting: NSScrollView { scroll }
    #endif
}

/// One frame of a reveal's glide: runs `advance` until it returns false, then stops its link.
private final class RevealGlideStep: NSObject {
    private let advance: @MainActor () -> Bool
    init(_ advance: @escaping @MainActor () -> Bool) { self.advance = advance }
    @MainActor @objc func step(_ link: CADisplayLink) {
        if !advance() { link.invalidate() }
    }
}

private extension CAMediaTimingFunction {
    /// The curve's progress at time `t` (0…1): solves the cubic Bézier for x = t.
    func value(at t: Float) -> Float {
        var p1: [Float] = [0, 0], p2: [Float] = [0, 0]
        getControlPoint(at: 1, values: &p1)
        getControlPoint(at: 2, values: &p2)
        func bezier(_ u: Float, _ a: Float, _ b: Float) -> Float {
            let v = 1 - u
            return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u
        }
        var low: Float = 0, high: Float = 1, u = t
        for _ in 0..<24 {
            u = (low + high) / 2
            if bezier(u, p1[0], p2[0]) < t { low = u } else { high = u }
        }
        return bezier(u, p1[1], p2[1])
    }
}
